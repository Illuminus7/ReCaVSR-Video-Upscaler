import Darwin
import Foundation
import IOKit

/// The text "Copy diagnostics" puts on the clipboard, for a bug report. It is built only when
/// the button is pressed and never written to disk or sent anywhere. It leaves out the video's
/// name, and the home and models folders are replaced with placeholders.
enum Diagnostics {
    /// The upscale it describes. The file is only used to take its name out of messages.
    struct Job: Sendable {
        let file: URL
        let info: VideoInfo
        let scale: Scale
        let resize: TargetResolution?

        var summary: String {
            String(format: "%d×%d, %d frames, %.1f s, %.2f fps, ×%d", info.width, info.height, info.frameCount,
                   info.duration, info.fps, scale.rawValue) + (resize.map { ", resized to \($0.rawValue)" } ?? "")
        }
    }

    static func report(status: String, elapsed: TimeInterval?, job: Job?, modelsFolder: URL?,
                       engine: ComfyEngine) -> String {
        let bundle = Bundle.main.infoDictionary
        let version = bundle?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle?["CFBundleVersion"] as? String ?? "?"
        var lines = [
            "ReCaVSR \(version) (\(build))",
            "Mac: \(sysctlString("machdep.cpu.brand_string") ?? "?"), \(sysctlString("hw.model") ?? "?")",
            "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Status: \(status)" + (elapsed.map { " (\(Int($0)) s elapsed)" } ?? ""),
            "Video: \(job?.summary ?? "none")",
            "Memory: \(gigabytes(ProcessInfo.processInfo.physicalMemory)), pressure \(memoryPressure)",
            "Swap used: \(swapUsed.map(gigabytes) ?? "?")",
            "GPU in use: \(gpuUtilization.map { "\($0)%" } ?? "?")",
            "Thermal state: \(thermalState)",
            "Models: \(modelsLocation(modelsFolder))",
        ]
        if let pid = engine.processID {
            lines.append("Engine: running, using \(footprint(pid).map(gigabytes) ?? "?") of memory")
        } else {
            lines.append("Engine: not running")
        }
        lines += ["", "Engine output:", engine.output(lines: 60)]
        return redact(lines.joined(separator: "\n"), modelsFolder: modelsFolder, video: job?.file)
    }

    /// Takes out the video's name, folder names that can identify the user, and terminal colour codes.
    static func redact(_ text: String, modelsFolder: URL?, video: URL?) -> String {
        var result = text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        if let path = modelsFolder?.path, path.count > 1 {
            result = result.replacingOccurrences(of: path, with: "<models folder>")
        }
        result = result.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        // Also covers the result's name, which starts with the video's. macOS puts file names
        // in its error messages. A very short name would match inside ordinary words.
        if let name = video?.deletingPathExtension().lastPathComponent, name.count > 2 {
            result = result.replacingOccurrences(of: name, with: "<video>")
        }
        // Any other home folder or drive name, e.g. where the app itself was put.
        result = result.replacingOccurrences(of: "/Users/[^/\\n]+", with: "/Users/<user>", options: .regularExpression)
        return result.replacingOccurrences(of: "/Volumes/[^/\\n]+", with: "/Volumes/<drive>", options: .regularExpression)
    }

    // MARK: System readings

    private static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_073_741_824)
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static var swapUsed: UInt64? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        return sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 ? usage.xsu_used : nil
    }

    private static var memoryPressure: String {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return "?" }
        switch level {
        case 1: return "normal"
        case 2: return "warning"
        case 4: return "critical"
        default: return "\(level)"
        }
    }

    private static var thermalState: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "?"
        }
    }

    /// Whole-system GPU use, as Activity Monitor shows it.
    private static var gpuUtilization: Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let property = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)
        let statistics = property?.takeRetainedValue() as? [String: Any]
        return (statistics?["Device Utilization %"] as? NSNumber)?.intValue
    }

    /// The process's memory as Activity Monitor counts it, GPU memory included.
    private static func footprint(_ pid: pid_t) -> UInt64? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return status == 0 ? usage.ri_phys_footprint : nil
    }

    private static func modelsLocation(_ folder: URL?) -> String {
        guard let folder else { return "no folder chosen" }
        let missing = ReCaVSRModels.all.filter { !$0.isPresent(in: folder) }.count
        let values = try? folder.resourceValues(forKeys: [.volumeIsInternalKey, .volumeLocalizedFormatDescriptionKey])
        let drive = values?.volumeIsInternal.map { $0 ? "internal drive" : "external drive" } ?? "unknown drive"
        return "\(drive), \(values?.volumeLocalizedFormatDescription ?? "unknown format"), "
            + (missing == 0 ? "all files present" : "\(missing) files missing")
    }
}
