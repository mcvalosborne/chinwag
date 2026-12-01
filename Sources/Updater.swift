import AppKit
import CryptoKit

/// Checks GitHub for a newer release of Chinwag and installs it.
///
/// The check is one GET of the public "latest release" page of the GitHub API, at most once a day
/// (or when asked). It sends no body, so the "Uploaded, ever" counter doesn't move. An update is only
/// installed after three checks pass: the file's SHA-256 matches the one GitHub lists for it, the app
/// inside is signed by the same Apple developer team as this copy, and macOS accepts it as notarised.
/// The swap happens after Chinwag quits, from a small shell script, and the new copy is then opened.
final class Updater: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = Updater()
    static let repo = "mcvalosborne/chinwag"
    static let releasesPage = URL(string: "https://github.com/\(repo)/releases/latest")!
    private static let api = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
    private static let lastCheckKey = "updateLastCheck"

    struct Release: Equatable {
        var version: String
        var notes: String
        var page: URL
        var dmg: URL
        var sha256: String?
        var size: Int64
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(Release)
        case downloading(Release, Double)
        case installing(Release)
        case failed(String)
    }

    @Published private(set) var state: State = .idle { didSet { delegate.buildMenu() } }   // menu bar item shows "Update to…"
    @Published private(set) var lastCheck: Date? = UserDefaults.standard.object(forKey: lastCheckKey) as? Date

    static var currentVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    /// The release on offer, if any (also while it downloads or installs).
    var release: Release? {
        switch state {
        case .available(let r), .downloading(let r, _), .installing(let r): return r
        default: return nil
        }
    }

    private var timer: Timer?
    private var downloadTask: URLSessionDownloadTask?
    private var userAsked = false

    /// Screenshot mode only: show a made-up state.
    func showForSnapshot(_ s: State) { if Settings.snapshotMode { state = s } }

    // MARK: Checking

    /// Called once at launch: checks shortly after, then every few hours if a day has passed.
    func startAutomaticChecks() {
        guard !Settings.snapshotMode else { return }
        if CommandLine.arguments.contains("--update-now") { check(userInitiated: false); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { self.checkIfDue() }
        timer = Timer.scheduledTimer(withTimeInterval: 3 * 3600, repeats: true) { [weak self] _ in self?.checkIfDue() }
    }

    private func checkIfDue() {
        guard Settings.shared.checkForUpdates else { return }
        if let last = lastCheck, Date().timeIntervalSince(last) < 23 * 3600 { return }
        check(userInitiated: false)
    }

    func check(userInitiated: Bool) {
        switch state {
        case .checking, .downloading, .installing: return
        default: break
        }
        userAsked = userInitiated
        state = .checking
        var req = URLRequest(url: Updater.api, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Chinwag/\(Updater.currentVersion)", forHTTPHeaderField: "User-Agent")
        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let parsed = data.flatMap { Updater.parse($0) }
            DispatchQueue.main.async {
                if let e = err { self.finishCheck(.failed("Couldn't reach GitHub: \(e.localizedDescription)")); return }
                guard status == 200, let r = parsed else { self.finishCheck(.failed("GitHub answered with an error (\(status)).")); return }
                let now = Date()
                self.lastCheck = now
                UserDefaults.standard.set(now, forKey: Updater.lastCheckKey)
                if Updater.isNewer(r.version, than: Updater.currentVersion) {
                    debugLog("update available: \(r.version)")
                    self.finishCheck(.available(r))
                    // Test hook: `--update-now` installs straight away.
                    if CommandLine.arguments.contains("--update-now") { self.install() }
                } else {
                    self.finishCheck(.upToDate)
                }
            }
        }
        task.resume()
    }

    private func finishCheck(_ s: State) {
        // An automatic check that failed stays quiet; the next one will try again.
        if case .failed(let why) = s, !userAsked { debugLog("update check failed: \(why)"); state = .idle; return }
        state = s
        // Asked from a menu: show the answer in Settings.
        if userAsked { UIState.shared.tab = .settings; delegate.openWindow() }
    }

    static func parse(_ data: Data) -> Release? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = j["tag_name"] as? String,
              let page = (j["html_url"] as? String).flatMap(URL.init(string:)),
              let assets = j["assets"] as? [[String: Any]],
              let dmg = assets.first(where: { ($0["name"] as? String)?.hasSuffix(".dmg") == true }),
              let url = (dmg["browser_download_url"] as? String).flatMap(URL.init(string:)) else { return nil }
        let digest = (dmg["digest"] as? String).flatMap { $0.hasPrefix("sha256:") ? String($0.dropFirst(7)) : nil }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return Release(version: version, notes: j["body"] as? String ?? "", page: page, dmg: url,
                       sha256: digest, size: (dmg["size"] as? NSNumber)?.int64Value ?? 0)
    }

    /// Compares dotted version numbers: 0.10 is newer than 0.9, and 0.7.1 is newer than 0.7.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    // MARK: Installing

    /// A copy built from source isn't signed by a developer team, so it can't vouch for the download.
    /// Those copies, and copies in a folder Chinwag can't write to, get the release page instead.
    var canInstallInPlace: Bool {
        Updater.teamID(of: Bundle.main.bundleURL) != nil
            && FileManager.default.isWritableFile(atPath: Bundle.main.bundleURL.deletingLastPathComponent().path)
    }

    func install() {
        guard case .available(let r) = state else { return }
        guard canInstallInPlace else { NSWorkspace.shared.open(r.page); return }
        if MeetingRecorder.shared.isRecording {
            let a = NSAlert()
            a.messageText = "Finish the call first"
            a.informativeText = "Chinwag restarts to update, which would stop the recording. Update after the call."
            a.runModal()
            return
        }
        state = .downloading(r, 0)
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        downloadTask = session.downloadTask(with: r.dmg)
        downloadTask?.resume()
        debugLog("update download start \(r.version)")
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten w: Int64, totalBytesExpectedToWrite t: Int64) {
        guard t > 0 else { return }
        let p = Double(w) / Double(t)
        DispatchQueue.main.async {
            if case .downloading(let r, let old) = self.state, p - old > 0.01 || p == 1 { self.state = .downloading(r, p) }
        }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file at `location` is deleted when this returns, so move it first.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chinwag-update-\(UUID().uuidString)")
        let dmg = dir.appendingPathComponent("Chinwag.dmg")
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: dmg)
        } catch { fail("Couldn't save the download: \(error.localizedDescription)"); return }
        guard status == 200 else { fail("The download failed (\(status))."); return }
        DispatchQueue.main.async {
            guard case .downloading(let r, _) = self.state else { return }
            self.state = .installing(r)
            DispatchQueue.global(qos: .userInitiated).async { self.verifyAndStage(r, dmg: dmg, dir: dir) }
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        Net.count(task)
        s.finishTasksAndInvalidate()
        if let e = error { fail("The download stopped: \(e.localizedDescription)") }
    }

    /// Background queue. Checks the download, copies the new app next to this one, then hands over to
    /// a script that swaps them once Chinwag has quit.
    private func verifyAndStage(_ r: Release, dmg: URL, dir: URL) {
        guard let want = r.sha256?.lowercased() else { fail("GitHub didn't list a checksum for this download."); return }
        guard let got = Updater.sha256(of: dmg), got == want else { fail("The download doesn't match its checksum, so it wasn't installed."); return }

        let mount = dir.appendingPathComponent("mnt")
        guard run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path]) == 0 else {
            fail("Couldn't open the downloaded disk image."); return
        }
        defer { _ = run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        let newApp = mount.appendingPathComponent("Chinwag.app")
        let here = Bundle.main.bundleURL
        guard run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path]) == 0,
              let team = Updater.teamID(of: newApp), team == Updater.teamID(of: here) else {
            fail("The new version isn't signed by the same developer, so it wasn't installed."); return
        }
        guard run("/usr/sbin/spctl", ["--assess", "--type", "execute", newApp.path]) == 0 else {
            fail("macOS didn't accept the new version as notarised, so it wasn't installed."); return
        }
        // Copy next to the current app so the final swap is a rename on the same disk.
        let staged = here.deletingLastPathComponent().appendingPathComponent(".Chinwag-\(r.version).app")
        try? FileManager.default.removeItem(at: staged)
        guard run("/usr/bin/ditto", [newApp.path, staged.path]) == 0 else { fail("Couldn't copy the new version into place."); return }

        let old = dir.appendingPathComponent("previous.app")
        let script = """
        while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done
        if mv \(q(here.path)) \(q(old.path)); then
          if mv \(q(staged.path)) \(q(here.path)); then rm -rf \(q(old.path)); else mv \(q(old.path)) \(q(here.path)); fi
        fi
        rm -rf \(q(staged.path))
        open \(q(here.path))
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        do { try p.run() } catch { fail("Couldn't start the installer: \(error.localizedDescription)"); return }
        debugLog("update \(r.version) staged; restarting")
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    private func fail(_ why: String) {
        debugLog("update failed: \(why)")
        DispatchQueue.main.async { self.state = .failed(why) }
    }

    private func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    @discardableResult
    private func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    static func sha256(of url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try? h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The Apple developer team that signed an app, or nil for unsigned and ad-hoc signed copies.
    static func teamID(of app: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let c = code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(c, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let d = info as? [String: Any] else { return nil }
        return d[kSecCodeInfoTeamIdentifier as String] as? String
    }
}

/// "Report a problem": a public GitHub issue or a private email to hello@chinwag.uk, both with the
/// versions filled in. Nothing is sent by Chinwag itself; the person reads and sends it themselves.
enum ProblemReport {
    static let email = "hello@chinwag.uk"

    static func open() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Report a problem"
        a.informativeText = """
        Both options start a report with your Chinwag and macOS versions filled in. Nothing is sent until you send it.

        GitHub: public, so others with the same problem can find it. Needs a GitHub account.
        Email: private, to \(email).

        The debug log can help, but it holds snippets of what you dictated. Read it before attaching it.
        """
        a.addButton(withTitle: "Open GitHub")
        a.addButton(withTitle: "Send an Email")
        a.addButton(withTitle: "Show Debug Log")
        a.addButton(withTitle: "Cancel")
        switch a.runModal() {
        case .alertFirstButtonReturn: NSWorkspace.shared.open(issueURL())
        case .alertSecondButtonReturn: NSWorkspace.shared.open(emailURL())
        case .alertThirdButtonReturn:
            let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Chinwag/debug.log")
            if FileManager.default.fileExists(atPath: log.path) { NSWorkspace.shared.activateFileViewerSelecting([log]) }
        default: break
        }
    }

    private static var versions: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "Chinwag \(Updater.currentVersion) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · \(chip())"
    }

    static func issueURL() -> URL {
        let body = """
        **What happened?**


        **What did you expect to happen?**


        **Steps to make it happen again**
        1.

        ---
        \(versions)
        """
        var c = URLComponents(string: "https://github.com/\(Updater.repo)/issues/new")!
        c.queryItems = [URLQueryItem(name: "body", value: body)]
        return c.url ?? URL(string: "https://github.com/\(Updater.repo)/issues")!
    }

    static func emailURL() -> URL {
        let body = """
        What happened?


        What did you expect to happen?


        Steps to make it happen again:
        1.

        --
        \(versions)
        """
        var c = URLComponents()
        c.scheme = "mailto"
        c.path = email
        c.queryItems = [URLQueryItem(name: "subject", value: "Chinwag problem"), URLQueryItem(name: "body", value: body)]
        return c.url ?? URL(string: "mailto:\(email)")!
    }

    private static func chip() -> String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        return String(cString: buf)
    }
}
