**Download `ReCaVSR-1.3.3.dmg`**, open it and drag ReCaVSR to Applications.

**What's new in 1.3.3**
- The bundled engine is updated to ComfyUI-AppleSilicon-int8-Fast 2.0.8 (was 2.0.7), which fixes slow 3D convolutions in ReCaVSR.

**New in 1.3.2**
- Stop now really stops the running upscale. Before, the engine kept working in the background, and a new upscale waited behind the old one. If the engine doesn't respond within a few seconds, the app shuts it down.
- Copy Diagnostics, shown once an upscale has started, copies a report to paste into a bug report: app and macOS version, chip, memory, swap and GPU use, the video's size and length, and the engine's last output. File names and personal folder names are left out, and nothing is sent anywhere.
- The status now tells loading the models apart from processing the first frames.
- The bundled engine is updated to ComfyUI 0.50.0 (was 0.46.4) and ComfyUI-AppleSilicon-int8-Fast 2.0.7 (was 1.4.0).

**New in 1.3.1**
- The bundled engine is updated to ComfyUI 0.46.4 (was 0.45.0) and ComfyUI-AppleSilicon-int8-Fast 1.4.0 (was 1.2.0), with faster int8 linear and attention kernels and better memory handling on Apple Silicon.

**New in 1.3.0**
- Resize the result down with Apple's VideoToolbox, in a new Resize section under the upscale factor: to 1080p when the upscaled video is above 1080p (up to 2160p), or to 2160p when it is above 2160p. Hardware scaling and hardware HEVC at 85% quality (H.264 on Macs without an HEVC encoder). Only the resized file is kept. Each option stays grayed out until the upscaled size calls for it. In batch mode each video keeps its own choice.
- The result's name now includes the factor, and the resize when one is chosen: `<name> upscaled 2x.mp4`, `<name> upscaled 2x 1080p.mp4`.

**New in 1.2.0**
- Batch Upscale Mode, next to the Single Upscale Mode you know. In batch mode a queue opens beside the window: add videos with their own factor (×2, ×3 or ×4), drag to reorder, remove with ×, and press Go. Each finished video leaves the queue; Stop ends the batch and keeps what is left. Videos can be added while a batch runs.
- A video that fails stays in the queue with the reason, and the batch goes on with the next; Go tries it again.
- The queue is kept when you switch back to single mode, where Upscale always uses the video in the video box.

**New in 1.1.0**
- A ×3 upscale, between ×2 and ×4.
- Clearer advice when a video doesn't fit in memory: at ×3 or ×4 the app suggests a lower factor; when a video is too big even at ×2, it points to [RelayVSR Video Upscaler](https://github.com/Illuminus7/RelayVSR-Video-Upscaler), which upscales in parts that fit in memory. The message no longer suggests ×2 to a job that already ran at ×2.

**Features**
- Upscales MP4, MOV and M4V video ×2, ×3 or ×4 with ReCaVSR, one at a time or as a batch queue, a one-step streaming video super-resolution model. The result is saved next to the original as `<name> upscaled 2x.mp4` (or 3x, 4x), with the original audio, rotation and colours, and can be resized down to 1080p or 2160p with VideoToolbox.
- Streams the video a block at a time, so long videos cost time and disk, not memory.
- Downloads the ReCaVSR models (about 6.5 GB: the int8 transformer, the FlashDecoder and the prompt) to a folder you choose, in four parallel resumable parts, checked by SHA-256. An existing ComfyUI models folder with a `recavsr` folder works as-is.
- Shows progress in percent and time elapsed, plus an estimate of the time left.
- Everything runs inside the app; no ComfyUI installation is needed.

**Requirements:** Apple Silicon Mac, macOS 14 or later. 32 GB of memory or more is recommended for HD video.

**First launch:** the app is not notarized by Apple, so macOS blocks it the first time. Open it once, then go to System Settings ▸ Privacy & Security and click **Open Anyway**.

SHA-256 of the DMG: `926d3ecd5471d833b81f0653d2e278b08207c0e24b87385e0a29000bc0ef2cf5`
