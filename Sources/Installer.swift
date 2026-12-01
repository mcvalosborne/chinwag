import AppKit

/// For the copy of Chinwag that comes in a disk image (Chinwag.dmg): moves it into Applications if
/// it was opened straight from the disk image, ejects the disk image once Chinwag runs from
/// Applications, and downloads the speech model on first launch.
enum Installer {
    /// Opened from the disk image: offer to copy into /Applications, open that copy, and quit.
    /// Returns true if this copy is quitting.
    static func moveIfOnDiskImage() -> Bool {
        let here = Bundle.main.bundleURL
        guard here.path.hasPrefix("/Volumes/"), !CommandLine.arguments.contains("--background") else { return false }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Move Chinwag to Applications?"
        a.informativeText = "Chinwag is running from the installer disk. Move it to the Applications folder so it keeps working after the disk is ejected."
        a.addButton(withTitle: "Move to Applications"); a.addButton(withTitle: "Not Now")
        guard a.runModal() == .alertFirstButtonReturn else { return false }
        let dest = URL(fileURLWithPath: "/Applications/Chinwag.app")
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: dest.path) {
                // An older copy: quit it, then replace it.
                for app in NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                    where app.bundleURL?.path == dest.path { app.terminate() }
                try fm.trashItem(at: dest, resultingItemURL: nil)
            }
            try fm.copyItem(at: here, to: dest)
        } catch {
            let e = NSAlert()
            e.messageText = "Couldn't move Chinwag"
            e.informativeText = "Drag Chinwag onto the Applications folder in the installer window instead.\n\n\(error.localizedDescription)"
            e.runModal()
            return false
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: dest, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        return true
    }

    /// Running from Applications: eject any Chinwag installer disk that's still mounted.
    static func ejectInstallerDisk() {
        guard !Bundle.main.bundleURL.path.hasPrefix("/Volumes/") else { return }
        DispatchQueue.global(qos: .utility).async {
            // The copy that was just quit may still be closing; give it a moment.
            Thread.sleep(forTimeInterval: 2)
            let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsReadOnlyKey], options: [.skipHiddenVolumes]) ?? []
            for v in vols where v.path.hasPrefix("/Volumes/") {
                let app = v.appendingPathComponent("Chinwag.app")
                guard (try? v.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true,
                      Bundle(url: app)?.bundleIdentifier == Bundle.main.bundleIdentifier else { continue }
                do { try NSWorkspace.shared.unmountAndEjectDevice(at: v); debugLog("ejected installer disk \(v.lastPathComponent)") }
                catch { debugLog("couldn't eject \(v.lastPathComponent): \(error.localizedDescription)") }
            }
        }
    }
}

/// Downloads the speech model the first time Chinwag runs without it (574 MB), with progress shown
/// in the window's sidebar. The file is written next to where install.sh would put it.
final class ModelDownload: NSObject, URLSessionDownloadDelegate {
    static let shared = ModelDownload()
    static let source = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!
    /// The real file is 574,041,195 bytes; anything much smaller is an error page.
    static let minimumBytes: Int64 = 500_000_000
    private var task: URLSessionDownloadTask?
    private var done: (() -> Void)?

    func start(then: @escaping () -> Void) {
        guard task == nil else { return }
        done = then
        DispatchQueue.main.async { UIState.shared.modelProgress = 0; UIState.shared.modelFailed = false }
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        task = session.downloadTask(with: ModelDownload.source)
        task?.resume()
        debugLog("model download start")
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite t: Int64) {
        guard t > 0 else { return }
        let p = Double(w) / Double(t)
        DispatchQueue.main.async { if abs((UIState.shared.modelProgress ?? 0) - p) > 0.005 { UIState.shared.modelProgress = p } }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let dest = URL(fileURLWithPath: modelPath)
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? 0
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, size >= ModelDownload.minimumBytes else { fail("status=\(status) size=\(size)"); return }
        try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dest)
        do { try FileManager.default.moveItem(at: location, to: dest) } catch { fail("move: \(error.localizedDescription)"); return }
        debugLog("model download done")
        task = nil
        DispatchQueue.main.async { UIState.shared.modelProgress = nil; self.done?() }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Net.count(task)
        if let e = error { fail(e.localizedDescription) }
    }

    private func fail(_ why: String) {
        debugLog("model download failed: \(why)")
        task = nil
        DispatchQueue.main.async { UIState.shared.modelProgress = nil; UIState.shared.modelFailed = true }
    }
}

/// Bytes Chinwag has sent to anything outside this Mac, kept across launches and shown in the sidebar.
/// Requests to the speech engine on 127.0.0.1 don't count. The model download and the update check
/// and download are the only requests that leave the Mac, and they only receive.
enum Net {
    static var uploaded: Int64 { Int64(UserDefaults.standard.integer(forKey: "bytesUploaded")) }
    static func count(_ task: URLSessionTask) {
        guard let host = task.originalRequest?.url?.host, host != "127.0.0.1", host != "localhost" else { return }
        let sent = max(0, task.countOfBytesSent)
        guard sent > 0 else { return }
        DispatchQueue.main.async { UserDefaults.standard.set(Int(uploaded + sent), forKey: "bytesUploaded") }
    }
    static var uploadedText: String {
        uploaded == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: uploaded, countStyle: .file)
    }
}
