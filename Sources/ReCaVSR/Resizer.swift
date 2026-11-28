import AVFoundation
import CoreMedia
import VideoToolbox

// Downscaling of the finished upscale with Apple's VideoToolbox, taken from Video Resizer.
// Frames are scaled by the hardware pixel-transfer session and encoded by the hardware
// encoder at a constant quality of 85%.

// MARK: - Options

/// A size the upscaled video can be resized down to.
enum TargetResolution: String, CaseIterable, Identifiable, Sendable {
    case fhd1080 = "1080p"
    case uhd2160 = "2160p"

    var id: Self { self }

    var label: String {
        switch self {
        case .fhd1080: return "Resize the upscaled video down to 1080p with Apple VideoToolbox"
        case .uhd2160: return "Resize the upscaled video down to 2160p with Apple VideoToolbox"
        }
    }

    /// Bounding box for a landscape frame (long side × short side).
    var box: (long: CGFloat, short: CGFloat) {
        switch self {
        case .uhd2160: return (3840, 2160)
        case .fhd1080: return (1920, 1080)
        }
    }

    /// Size that fits the display size inside this resolution's box, keeping the
    /// aspect ratio. Returns nil when the source is already this size or smaller.
    func outputSize(for display: CGSize) -> CGSize? {
        guard display.width > 0, display.height > 0 else { return nil }
        let landscape = display.width >= display.height
        let boxW = landscape ? box.long : box.short
        let boxH = landscape ? box.short : box.long
        let scale = min(boxW / display.width, boxH / display.height)
        guard scale < 1 else { return nil }
        func even(_ v: CGFloat) -> CGFloat { max(2, (v / 2).rounded() * 2) }
        return CGSize(width: even(display.width * scale), height: even(display.height * scale))
    }

    /// Whether this option applies to an upscaled video of `size` (as shown, rotation applied):
    /// 1080p for a result above 1080p up to 2160p, 2160p for a result above 2160p.
    func isAvailable(for size: CGSize) -> Bool {
        let above1080 = TargetResolution.fhd1080.outputSize(for: size) != nil
        let above2160 = TargetResolution.uhd2160.outputSize(for: size) != nil
        switch self {
        case .fhd1080: return above1080 && !above2160
        case .uhd2160: return above2160
        }
    }

    /// The size of `info` upscaled by `scale`, as it is shown.
    static func upscaledSize(of info: VideoInfo, scale: Scale) -> CGSize {
        let size = info.displaySize
        return CGSize(width: size.width * CGFloat(scale.rawValue), height: size.height * CGFloat(scale.rawValue))
    }
}

enum VideoCodec: String, CaseIterable, Identifiable, Sendable {
    case hevc = "HEVC (H.265)"
    case h264 = "H.264"

    var id: Self { self }

    var avCodec: AVVideoCodecType {
        switch self {
        case .hevc: return .hevc
        case .h264: return .h264
        }
    }

    var cmCodec: CMVideoCodecType {
        switch self {
        case .hevc: return kCMVideoCodecType_HEVC
        case .h264: return kCMVideoCodecType_H264
        }
    }
}

// MARK: - Hardware capabilities

struct EncoderCapabilities: Sendable {
    /// Codecs with a hardware (VideoToolbox) encoder on this Mac.
    var hardwareCodecs: Set<VideoCodec>
    /// Codecs whose hardware encoder supports the constant-quality setting.
    var qualityCodecs: Set<VideoCodec>

    static let current = detect()

    static func detect() -> EncoderCapabilities {
        var hw = Set<VideoCodec>()
        var quality = Set<VideoCodec>()
        for codec in VideoCodec.allCases {
            let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue] as CFDictionary
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: 1920, height: 1080, codecType: codec.cmCodec,
                encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
            guard status == noErr, let session else { continue }
            hw.insert(codec)
            var props: CFDictionary?
            if VTSessionCopySupportedPropertyDictionary(session, supportedPropertyDictionaryOut: &props) == noErr,
               let dict = props as? [String: Any],
               dict[kVTCompressionPropertyKey_Quality as String] != nil {
                quality.insert(codec)
            }
            VTCompressionSessionInvalidate(session)
        }
        return EncoderCapabilities(hardwareCodecs: hw, qualityCodecs: quality)
    }
}

private func isHDR(_ format: CMFormatDescription) -> Bool {
    guard let tf = CMFormatDescriptionGetExtension(
        format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String else { return false }
    return tf == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
        || tf == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
}

enum ResizeError: LocalizedError {
    case noVideoTrack
    case alreadySmall
    case noHardwareEncoder
    case cannotConfigure(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "The upscaled file doesn't contain a video track that macOS can read."
        case .alreadySmall: return "The upscaled video is already this resolution or smaller."
        case .noHardwareEncoder: return "This Mac has no hardware video encoder for resizing."
        case .cannotConfigure(let what): return "Couldn't set up the \(what) for resizing."
        case .failed(let why): return "Resizing failed. \(why)"
        }
    }
}

// MARK: - Resize job

struct ResizeSettings: Sendable {
    var resolution: TargetResolution
    var codec: VideoCodec
    /// 0...1 VideoToolbox quality, or nil to let the encoder choose.
    var quality: Double?

    /// Quality used for every resize in this app.
    static let quality = 0.85

    /// HEVC where the Mac has a hardware HEVC encoder, otherwise H.264; quality 85% where
    /// the encoder supports constant quality.
    static func standard(_ resolution: TargetResolution) throws -> ResizeSettings {
        let caps = EncoderCapabilities.current
        guard let codec = [VideoCodec.hevc, .h264].first(where: { caps.hardwareCodecs.contains($0) }) else {
            throw ResizeError.noHardwareEncoder
        }
        return ResizeSettings(resolution: resolution, codec: codec,
                              quality: caps.qualityCodecs.contains(codec) ? quality : nil)
    }
}

/// Reads the source with AVAssetReader, scales frames with VideoToolbox's pixel transfer and
/// encodes them with the hardware VideoToolbox encoder through AVAssetWriter.
/// Output is written straight to its final location; nothing else touches disk.
final class ResizeJob: @unchecked Sendable {
    let source: URL
    let destination: URL
    let settings: ResizeSettings

    private let lock = NSLock()
    private var cancelled = false
    private var reader: AVAssetReader?
    private var writer: AVAssetWriter?

    init(source: URL, destination: URL, settings: ResizeSettings) {
        self.source = source
        self.destination = destination
        self.settings = settings
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        lock.withLock {
            cancelled = true
            reader?.cancelReading()
        }
    }

    /// Runs the job; cancelling the calling task cancels it.
    func run(progress: @escaping @Sendable (Double) -> Void) async throws {
        try await withTaskCancellationHandler {
            do {
                try await perform(progress: progress)
                if isCancelled { throw CancellationError() }
            } catch {
                writer?.cancelWriting()
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
        } onCancel: {
            cancel()
        }
    }

    private func perform(progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ResizeError.noVideoTrack
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let (natural, transform, nominalFPS, formats, segments) = try await videoTrack.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions, .segments)
        // Files often begin with an empty edit (a short gap before the picture starts, used to
        // line video up with audio). The reader fills that gap with a black frame; skip it.
        let contentStart = segments.first(where: { !$0.isEmpty })?.timeMapping.target.start ?? .zero
        let skipBefore = contentStart.isValid && contentStart > .zero
            ? contentStart - CMTime(value: 1, timescale: 1000) : .negativeInfinity
        let duration = try await asset.load(.duration)
        let metadata = (try? await asset.load(.metadata)) ?? []

        // Geometry. Frames are scaled in their stored orientation and the rotation is kept
        // as the track's display matrix, exactly like the original file.
        let rotated = CGRect(origin: .zero, size: natural).applying(transform)
        let display = CGSize(width: abs(rotated.width), height: abs(rotated.height))
        guard let displayOut = settings.resolution.outputSize(for: display) else { throw ResizeError.alreadySmall }
        let sideways = abs(transform.a) < 0.5 && abs(transform.d) < 0.5
        let out = sideways ? CGSize(width: displayOut.height, height: displayOut.width) : displayOut
        var outTransform = CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0)
        let outRect = CGRect(origin: .zero, size: out).applying(outTransform)
        outTransform.tx = -outRect.minX
        outTransform.ty = -outRect.minY

        // Color: keep HDR when encoding HEVC (10-bit Main10), otherwise produce Rec.709 SDR.
        let format = formats.first
        let sourceHDR = format.map(isHDR(_:)) == true
        let keepHDR = settings.codec == .hevc && sourceHDR
        let convertToSDR = sourceHDR && !keepHDR
        let primaries: String
        let transfer: String
        let matrix: String
        if keepHDR, let format {
            primaries = (CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String)
                ?? AVVideoColorPrimaries_ITU_R_2020
            transfer = (CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String)
                ?? AVVideoTransferFunction_ITU_R_2100_HLG
            matrix = (CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String)
                ?? AVVideoYCbCrMatrix_ITU_R_2020
        } else {
            primaries = AVVideoColorPrimaries_ITU_R_709_2
            transfer = AVVideoTransferFunction_ITU_R_709_2
            matrix = AVVideoYCbCrMatrix_ITU_R_709_2
        }

        // Hardware scaler (VideoToolbox pixel transfer).
        var scalerOut: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &scalerOut) == noErr,
              let scaler = scalerOut else { throw ResizeError.cannotConfigure("hardware scaler") }
        VTSessionSetProperty(scaler, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        VTSessionSetProperty(scaler, key: kVTPixelTransferPropertyKey_DownsamplingMode, value: kVTDownsamplingMode_Average)
        if convertToSDR {
            VTSessionSetProperty(scaler, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: primaries as CFString)
            VTSessionSetProperty(scaler, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: transfer as CFString)
            VTSessionSetProperty(scaler, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: matrix as CFString)
        }

        // Reader: decoded frames with their original timestamps (no re-timing, no padding).
        let reader = try AVAssetReader(asset: asset)
        let sourceFormat = sourceHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                     : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let outputFormat = keepHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                   : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: sourceFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw ResizeError.cannotConfigure("video reader") }
        reader.add(videoOutput)

        // Writer
        let ext = destination.pathExtension.lowercased()
        let fileType: AVFileType = (ext == "mp4" || ext == "m4v") ? .mp4 : .mov
        let writer = try AVAssetWriter(outputURL: destination, fileType: fileType)
        writer.shouldOptimizeForNetworkUse = false // avoids a second pass through a scratch file
        writer.metadata = metadata

        var compression: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: nominalFPS > 0 ? Int(nominalFPS.rounded()) : 30,
            AVVideoAllowFrameReorderingKey: true,
        ]
        switch settings.codec {
        case .hevc:
            compression[AVVideoProfileLevelKey] = keepHDR
                ? kVTProfileLevel_HEVC_Main10_AutoLevel as String
                : kVTProfileLevel_HEVC_Main_AutoLevel as String
        case .h264:
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            compression[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC
        }
        if let q = settings.quality {
            compression[AVVideoQualityKey] = q
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: settings.codec.avCodec,
            AVVideoWidthKey: Int(out.width),
            AVVideoHeightKey: Int(out.height),
            AVVideoEncoderSpecificationKey: [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true,
            ],
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: primaries,
                AVVideoTransferFunctionKey: transfer,
                AVVideoYCbCrMatrixKey: matrix,
            ],
        ]
        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
            throw ResizeError.cannotConfigure("hardware \(settings.codec.rawValue) encoder")
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = outTransform
        guard writer.canAdd(videoInput) else { throw ResizeError.cannotConfigure("video encoder") }
        writer.add(videoInput)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: outputFormat,
            kCVPixelBufferWidthKey as String: Int(out.width),
            kCVPixelBufferHeightKey as String: Int(out.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])

        // Audio: copy as-is when the container allows it, otherwise re-encode to AAC.
        var audioPairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []
        for track in audioTracks {
            let audioFormats = try await track.load(.formatDescriptions)
            guard let audioFormat = audioFormats.first else { continue }
            let formatID = CMFormatDescriptionGetMediaSubType(audioFormat)
            let mp4Friendly: Set<AudioFormatID> = [
                kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2,
                kAudioFormatAppleLossless, kAudioFormatAC3, kAudioFormatEnhancedAC3,
            ]
            let passthrough = fileType == .mov || mp4Friendly.contains(formatID)
            let output: AVAssetReaderTrackOutput
            let input: AVAssetWriterInput
            if passthrough {
                output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormat)
            } else {
                let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)?.pointee
                let rate = asbd?.mSampleRate == 44_100 ? 44_100.0 : 48_000.0
                output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: rate,
                    AVNumberOfChannelsKey: 2,
                ])
                input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: rate,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 256_000,
                ])
            }
            output.alwaysCopiesSampleData = false
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(output), writer.canAdd(input) else { continue }
            reader.add(output)
            writer.add(input)
            audioPairs.append((output, input))
        }

        lock.withLock {
            self.reader = reader
            self.writer = writer
        }
        if isCancelled { throw CancellationError() }

        guard writer.startWriting() else {
            throw ResizeError.failed(writer.error?.localizedDescription ?? "Couldn't create the output file.")
        }
        guard reader.startReading() else {
            throw ResizeError.failed(reader.error?.localizedDescription ?? "Couldn't read the video.")
        }

        // Start the output exactly at the first real picture, so it never opens on an empty frame.
        var firstFrame: CMSampleBuffer?
        while firstFrame == nil, let sample = videoOutput.copyNextSampleBuffer() {
            if CMSampleBufferGetImageBuffer(sample) != nil,
               CMSampleBufferGetPresentationTimeStamp(sample) >= skipBefore {
                firstFrame = sample
            }
        }
        guard let firstFrame else {
            if isCancelled { throw CancellationError() }
            throw ResizeError.failed(reader.error?.localizedDescription ?? "The video has no frames.")
        }
        let startTime = CMSampleBufferGetPresentationTimeStamp(firstFrame)
        writer.startSession(atSourceTime: startTime)

        let failure = FailureBox()
        let appendFrame: (CMSampleBuffer) -> Bool = { sample in
            guard let src = CMSampleBufferGetImageBuffer(sample) else { return true } // not a picture
            guard let pool = adaptor.pixelBufferPool else {
                failure.set("The encoder couldn't allocate frames.")
                return false
            }
            var dstOut: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dstOut) == kCVReturnSuccess, let dst = dstOut else {
                failure.set("The encoder couldn't allocate frames.")
                return false
            }
            if !convertToSDR, let attachments = CVBufferCopyAttachments(src, .shouldPropagate) {
                CVBufferSetAttachments(dst, attachments, .shouldPropagate)
            }
            guard VTPixelTransferSessionTransferImage(scaler, from: src, to: dst) == noErr else {
                failure.set("Scaling a frame failed.")
                return false
            }
            return adaptor.append(dst, withPresentationTime: CMSampleBufferGetPresentationTimeStamp(sample))
        }

        let span = max((duration - startTime).seconds, 0.001)
        let reporter = ProgressThrottle(report: progress)
        await withTaskGroup(of: Void.self) { group in
            let videoPump = Pump(output: videoOutput, input: videoInput, job: self,
                                 pending: firstFrame, append: appendFrame) { time in
                reporter.update((time - startTime).seconds / span)
            }
            group.addTask { await videoPump.run() }
            for (output, input) in audioPairs {
                let pump = Pump(output: output, input: input, job: self, pending: nil,
                                append: { input.append($0) }, onSample: nil)
                group.addTask { await pump.run() }
            }
        }
        VTPixelTransferSessionInvalidate(scaler)

        if isCancelled { throw CancellationError() }
        if let message = failure.value { throw ResizeError.failed(message) }
        if reader.status == .failed {
            throw ResizeError.failed(reader.error?.localizedDescription ?? "Reading the video failed.")
        }
        if writer.status == .failed {
            throw ResizeError.failed(writer.error?.localizedDescription ?? "Encoding failed.")
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw ResizeError.failed(writer.error?.localizedDescription ?? "Couldn't finish writing the file.")
        }
        progress(1)
    }
}

/// Moves samples from one reader output to one writer input on its own queue.
private final class Pump: @unchecked Sendable {
    let output: AVAssetReaderOutput
    let input: AVAssetWriterInput
    unowned let job: ResizeJob
    let append: (CMSampleBuffer) -> Bool
    let onSample: (@Sendable (CMTime) -> Void)?
    private var pending: CMSampleBuffer?
    private let queue = DispatchQueue(label: "ReCaVSR.resize.pump", qos: .userInitiated)
    private var done = false

    init(output: AVAssetReaderOutput, input: AVAssetWriterInput, job: ResizeJob, pending: CMSampleBuffer?,
         append: @escaping (CMSampleBuffer) -> Bool, onSample: (@Sendable (CMTime) -> Void)?) {
        self.output = output
        self.input = input
        self.job = job
        self.pending = pending
        self.append = append
        self.onSample = onSample
    }

    func run() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) { [self] in
                guard !done else { return }
                while input.isReadyForMoreMediaData {
                    let next: CMSampleBuffer?
                    if let pending {
                        next = pending
                        self.pending = nil
                    } else {
                        next = job.isCancelled ? nil : output.copyNextSampleBuffer()
                    }
                    guard let sample = next else {
                        input.markAsFinished()
                        finish(continuation)
                        return
                    }
                    guard append(sample) else {
                        finish(continuation)
                        return
                    }
                    onSample?(CMSampleBufferGetPresentationTimeStamp(sample))
                }
            }
        }
    }

    private func finish(_ continuation: CheckedContinuation<Void, Never>) {
        guard !done else { return }
        done = true
        continuation.resume()
    }
}

/// First error message raised while processing frames.
private final class FailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var message: String?
    var value: String? { lock.withLock { message } }
    func set(_ text: String) { lock.withLock { if message == nil { message = text } } }
}

/// Limits progress callbacks to meaningful changes.
private final class ProgressThrottle: @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var last = -1.0

    init(report: @escaping @Sendable (Double) -> Void) { self.report = report }

    func update(_ value: Double) {
        let v = min(max(value, 0), 1)
        let send: Bool = lock.withLock {
            guard v - last >= 0.002 else { return false }
            last = v
            return true
        }
        if send { report(v) }
    }
}
