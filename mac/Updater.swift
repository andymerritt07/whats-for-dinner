import AppKit

// Shared by every app Claude builds for this Mac (same file in each project; keep them in step).
//
// Two jobs:
//  1. An installed copy in /Applications checks for a newer build and offers "Update & Relaunch".
//     It looks in three places: the latest GitHub release of the repo in Info.plist's
//     UpdateGitHubRepo ("owner/name", tag "v<version>-b<build>", a .zip asset), the project's build
//     output on this Mac (UpdateSourcePath), and a newer copy dropped straight into /Applications.
//  2. A copy opened from anywhere else (a zip in Downloads, a USB stick) looks for an existing copy
//     in /Applications and offers to update it, or to install itself there if there's none.
//
// Builds are ordered by CFBundleVersion, which build.sh stamps with the build time (YYYYMMDDHHMMSS).

@MainActor
final class Updater: NSObject {
    static let shared = Updater()

    private var timer: Timer?
    private var lastCheck = Date.distantPast
    private var declinedVersion = 0
    private var showingAlert = false

    private var appName: String {
        Bundle.main.bundleURL.deletingPathExtension().lastPathComponent
    }
    private var displayName: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? appName
    }
    private var installedURL: URL {
        URL(fileURLWithPath: "/Applications").appendingPathComponent(Bundle.main.bundleURL.lastPathComponent)
    }
    private var sourceURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "UpdateSourcePath") as? String).map { URL(fileURLWithPath: $0) }
    }
    private var gitHubRepo: String? {
        (Bundle.main.object(forInfoDictionaryKey: "UpdateGitHubRepo") as? String).flatMap { $0.contains("/") ? $0 : nil }
    }
    private var runningBuild: Int { Self.build(of: Bundle.main.infoDictionary) }
    private var checking = false
    private var updating = false   // an update is downloading/installing: don't offer it again

    // MARK: Start

    /// Call from applicationDidFinishLaunching.
    func start() {
        Self.removeLeftoverDownloads()
        let here = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        let inApplications = here == installedURL.standardizedFileURL.path
        let isDevBuild = sourceURL.map { $0.resolvingSymlinksInPath().standardizedFileURL.path == here } ?? false

        if !inApplications && !isDevBuild {
            // Opened from a zip or another folder: deal with the copy in /Applications first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.offerInstallFromHere() }
            return
        }
        guard inApplications else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.check(userInitiated: false) }
        timer = Timer.scheduledTimer(withTimeInterval: 2 * 3600, repeats: true) { _ in
            MainActor.assumeIsolated { Updater.shared.check(userInitiated: false) }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func becameActive() {
        if Date().timeIntervalSince(lastCheck) > 15 * 60 { check(userInitiated: false) }
    }

    /// Target for a "Check for Updates…" menu item.
    @objc func checkForUpdates(_ sender: Any?) { check(userInitiated: true) }

    // MARK: Checking

    struct Candidate {
        let url: URL
        let build: Int
        let version: String
        var alreadyInstalled = false   // the copy in /Applications itself is newer than what's running
        var remote = false             // url is a zip to download from GitHub
        var notes = ""
    }

    func newestAvailable() -> Candidate? {
        var best: Candidate?
        func consider(_ url: URL, installed: Bool) {
            guard let info = Self.info(at: url) else { return }
            let b = Self.build(of: info)
            guard b > runningBuild, b > (best?.build ?? 0),
                  (info["CFBundleIdentifier"] as? String) == Bundle.main.bundleIdentifier else { return }
            best = Candidate(url: url, build: b, version: Self.versionText(info), alreadyInstalled: installed)
        }
        consider(installedURL, installed: true)
        if let s = sourceURL { consider(s, installed: false) }
        return best
    }

    func check(userInitiated: Bool) {
        lastCheck = Date()
        guard !showingAlert, !checking, !updating else { return }
        let local = newestAvailable()
        guard let repo = gitHubRepo else { return offer(local, userInitiated: userInitiated) }
        checking = true
        Task {
            let remote = await Self.latestRelease(repo: repo)
            checking = false
            if let r = remote, r.build > runningBuild, r.build > (local?.build ?? 0) {
                offer(r, userInitiated: userInitiated)
            } else {
                offer(local, userInitiated: userInitiated)
            }
        }
    }

    private func offer(_ candidate: Candidate?, userInitiated: Bool) {
        guard !showingAlert, !updating else { return }
        guard let c = candidate else {
            if userInitiated { inform("\(displayName) is up to date.", "You have version \(Self.versionText(Bundle.main.infoDictionary)).") }
            return
        }
        if !userInitiated && c.build == declinedVersion { return }

        let a = NSAlert()
        a.messageText = "A new version of \(displayName) is available"
        var notes = c.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if notes.count > 600 { notes = String(notes.prefix(600)) + "…" }
        a.informativeText = "New: \(c.version)\nYou have: \(Self.versionText(Bundle.main.infoDictionary))\n\n"
            + (notes.isEmpty ? "" : "What's new:\n\(notes)\n\n")
            + "\(displayName) will quit and reopen with the new version."
        a.addButton(withTitle: "Update & Relaunch")
        a.addButton(withTitle: "Later")
        if run(a) == .alertFirstButtonReturn {
            if c.alreadyInstalled { relaunch(installedURL) }
            else if c.remote { updating = true; Task { await downloadAndInstall(c) } }
            else { install(from: c.url) }
        } else {
            declinedVersion = c.build   // don't nag again until something newer appears
        }
    }

    // MARK: GitHub releases

    /// Reads the repo's latest release. Tags look like "v0.2.6-b20261207173946".
    static func latestRelease(repo: String) async -> Candidate? {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let assets = json["assets"] as? [[String: Any]],
              let zip = assets.first(where: { ($0["name"] as? String)?.lowercased().hasSuffix(".zip") == true }),
              let dl = (zip["browser_download_url"] as? String).flatMap(URL.init(string:)) else { return nil }
        guard let range = tag.range(of: #"-b(\d{12,14})$"#, options: .regularExpression),
              let build = Int(tag[range].dropFirst(2)) else { return nil }
        let short = String(tag[..<range.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "v"))
        let version = versionText(["CFBundleShortVersionString": short, "CFBundleVersion": String(build)])
        return Candidate(url: dl, build: build, version: version, remote: true, notes: (json["body"] as? String) ?? "")
    }

    private func downloadAndInstall(_ c: Candidate) async {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("\(Self.downloadPrefix)\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let (tmp, resp) = try await URLSession.shared.download(from: c.url)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Self.failure("The download failed.") }
            let zip = work.appendingPathComponent("update.zip")
            try FileManager.default.moveItem(at: tmp, to: zip)
            try Self.runTool("/usr/bin/ditto", ["-x", "-k", zip.path, work.appendingPathComponent("x").path])
            let found = (try? FileManager.default.contentsOfDirectory(at: work.appendingPathComponent("x"), includingPropertiesForKeys: nil)) ?? []
            guard let app = found.first(where: { $0.pathExtension == "app" }),
                  let info = Self.info(at: app),
                  (info["CFBundleIdentifier"] as? String) == Bundle.main.bundleIdentifier,
                  Self.build(of: info) > runningBuild else { throw Self.failure("The downloaded file isn't a newer \(displayName).") }
            // The app must be intact (its signature matches its contents).
            try Self.runTool("/usr/bin/codesign", ["--verify", "--deep", app.path])
            install(from: app)
        } catch {
            updating = false
            inform("Couldn't update \(displayName)", error.localizedDescription)
        }
    }

    private static let downloadPrefix = "app-update-"

    /// Downloads are unpacked in the temporary folder; relaunching can leave one behind.
    private static func removeLeftoverDownloads() {
        let tmp = FileManager.default.temporaryDirectory
        for u in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
        where u.lastPathComponent.hasPrefix(downloadPrefix) {
            try? FileManager.default.removeItem(at: u)
        }
    }

    private static func failure(_ text: String) -> NSError {
        NSError(domain: "Updater", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    // MARK: Running from outside /Applications

    private func offerInstallFromHere() {
        let me = Bundle.main.bundleURL
        let mine = Self.versionText(Bundle.main.infoDictionary)
        let a = NSAlert()
        if let info = Self.info(at: installedURL) {
            let theirs = Self.build(of: info)
            if runningBuild > theirs {
                a.messageText = "Update \(displayName) in Applications?"
                a.informativeText = "This copy is version \(mine). The one in your Applications folder is \(Self.versionText(info)). "
                    + "Replace it with this version and open it from there?"
                a.addButton(withTitle: "Update & Relaunch")
                a.addButton(withTitle: "Not Now")
                if run(a) == .alertFirstButtonReturn { install(from: me) }
            } else {
                a.messageText = "\(displayName) is already in Applications"
                a.informativeText = runningBuild == theirs
                    ? "The copy in your Applications folder is the same version (\(mine)). Open that one instead?"
                    : "The copy in your Applications folder is newer (\(Self.versionText(info))) than this one (\(mine)). Open that one instead?"
                a.addButton(withTitle: "Open Installed Copy")
                a.addButton(withTitle: "Keep Using This One")
                if run(a) == .alertFirstButtonReturn { relaunch(installedURL) }
            }
        } else {
            a.messageText = "Install \(displayName) in Applications?"
            a.informativeText = "Copies \(displayName) into your Applications folder so it's easy to find and can update itself, then opens it from there."
            a.addButton(withTitle: "Install & Relaunch")
            a.addButton(withTitle: "Not Now")
            if run(a) == .alertFirstButtonReturn { install(from: me) }
        }
    }

    // MARK: Installing

    func install(from source: URL) {
        let dest = installedURL
        let staging = dest.deletingLastPathComponent().appendingPathComponent(".\(dest.lastPathComponent).updating")
        do {
            try? FileManager.default.removeItem(at: staging)
            try Self.runTool("/usr/bin/ditto", [source.path, staging.path])
            // Downloaded zips are quarantined; this is the user's own build, so clear it.
            try? Self.runTool("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staging.path])
            if FileManager.default.fileExists(atPath: dest.path) {
                _ = try FileManager.default.replaceItemAt(dest, withItemAt: staging)
            } else {
                try FileManager.default.moveItem(at: staging, to: dest)
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            updating = false
            inform("Couldn't update \(displayName)", "\(error.localizedDescription)\n\nYou can drag the new \(dest.lastPathComponent) into Applications yourself.")
            return
        }
        relaunch(dest)
    }

    /// Quits, then opens `app` once this process has gone.
    func relaunch(_ app: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$1\"", "sh", app.path]
        try? p.run()
        NSApp.terminate(nil)
    }

    // MARK: Helpers

    private func run(_ a: NSAlert) -> NSApplication.ModalResponse {
        showingAlert = true
        defer { showingAlert = false }
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal()
    }

    private func inform(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        _ = run(a)
    }

    static func info(at app: URL) -> [String: Any]? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
    }

    static func build(of info: [String: Any]?) -> Int {
        Int((info?["CFBundleVersion"] as? String) ?? "") ?? 0
    }

    /// "0.2.5, built Dec 7, 5:38 PM"
    static func versionText(_ info: [String: Any]?) -> String {
        let short = (info?["CFBundleShortVersionString"] as? String) ?? "?"
        let b = (info?["CFBundleVersion"] as? String) ?? "?"
        let parse = DateFormatter()
        parse.locale = Locale(identifier: "en_US_POSIX")
        parse.dateFormat = b.count == 14 ? "yyyyMMddHHmmss" : "yyyyMMddHHmm"
        if b.count >= 12, let d = parse.date(from: b) {
            return "\(short), built \(d.formatted(.dateTime.month(.abbreviated).day().hour().minute()))"
        }
        return "\(short) (\(b))"
    }

    private static func runTool(_ path: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let err = Pipe()
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "Updater", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "\(path) failed" : msg])
        }
    }
}
