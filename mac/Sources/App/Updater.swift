import AppKit
import Security

/// Asks GitHub once a day for a newer version, and downloads it. It replaces the app when the person
/// quits, when the app is in the background with no database open, or when they choose it in the menu.
@MainActor
final class Updater {
    struct Release: Decodable {
        struct Asset: Decodable { let name: String, browser_download_url: URL }
        let tag_name: String
        let assets: [Asset]
    }

    nonisolated static let page = URL(string: "https://github.com/rilwis/dbfriend/releases/latest")!
    nonisolated static let feed = URL(string: "https://api.github.com/repos/rilwis/dbfriend/releases/latest")!

    private let network = URLSession(configuration: .ephemeral)
    private var lastCheck = Date.distantPast
    private(set) var available: Release?
    private(set) var downloading = false
    /// The checked new app, waiting to take the place of this one.
    private var ready: (tag: String, app: URL)?
    private var reopen = false

    nonisolated init() {}

    /// Tries every hour until GitHub answers, then rests for a day. A 24-hour timer would be late, as it stops while the Mac sleeps.
    func start() {
        let t = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.checkIfDue() } }
        t.tolerance = 600
        RunLoop.main.add(t, forMode: .common)
        checkIfDue()
    }

    private func checkIfDue() {
        guard Date().timeIntervalSince(lastCheck) > 86_400 else { return }
        Task {
            guard let (data, _) = try? await network.data(from: Self.feed), let r = try? JSONDecoder().decode(Release.self, from: data) else { return }
            lastCheck = Date()
            guard Self.isNewer(r.tag_name, than: Self.version(of: Bundle.main.bundleURL)) else { return }
            available = r
            try? await download() // If this fails, the menu item stays and shows why when it is chosen.
            installWhenIdle()
        }
    }

    nonisolated static func isNewer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }

    private nonisolated static func version(of app: URL) -> String {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String ?? ""
    }

    /// Downloads and checks the new version. Does nothing if that is already done.
    func download() async throws {
        guard let r = available, ready?.tag != r.tag_name, !downloading else { return }
        downloading = true
        defer { downloading = false }
        guard let asset = r.assets.first(where: { $0.name == "DBFriend.zip" }) else { throw CocoaError(.fileNoSuchFile) }
        let files = FileManager.default, app = Bundle.main.bundleURL
        guard files.isWritableFile(atPath: app.path), files.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
            throw DBError(message: "DBFriend can't change the folder it is in. Move it to Applications and open it from there.")
        }
        let temp = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        let new = temp.appendingPathComponent("DBFriend.app")
        do {
            let (zip, _) = try await network.download(from: asset.browser_download_url)
            defer { try? files.removeItem(at: zip) }
            try await Task.detached {
                try Self.run("/usr/bin/ditto", "-x", "-k", zip.path, temp.path)
                try Self.verify(new)
                // The signature doesn't tell which version is newer: refuse an old, really signed one.
                guard Self.version(of: new) == r.tag_name else { throw CocoaError(.fileReadCorruptFile) }
            }.value
        } catch { try? files.removeItem(at: temp); throw error }
        if let old = ready { try? files.removeItem(at: old.app.deletingLastPathComponent()) }
        ready = (r.tag_name, new)
    }

    private func installWhenIdle() {
        guard ready != nil else { return }
        Task {
            while NSApp.isActive || !MainWindow.all.isEmpty || NSApp.modalWindow != nil || NSApp.windows.contains(where: { $0.attachedSheet != nil }) {
                try await Task.sleep(for: .seconds(5))
            }
            install()
        }
    }

    /// Quits, which puts the new version in place, and opens it. Through the run loop: called straight from
    /// a Task, `terminate` waits for an answer that needs the main queue this Task is holding, and hangs.
    func install() {
        reopen = true
        RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
    }

    /// MySQL refused an edit, so the app stays open.
    func quitRefused() { reopen = false }

    /// The last thing before the app quits.
    func finish() {
        let app = Bundle.main.bundleURL
        if let ready {
            _ = try? FileManager.default.replaceItemAt(app, withItemAt: ready.app)
            try? FileManager.default.removeItem(at: ready.app.deletingLastPathComponent())
        }
        guard reopen else { return }
        // Waits until this copy is gone. Stays in the background if the person is in another app.
        let script = "while kill -0 $0 2>/dev/null; do sleep 0.1; done; exec open \(NSApp.isActive ? "" : "-g") \"$1\""
        _ = try? Process.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script, "\(getpid())", app.path])
    }

    /// The new version must be signed with the certificate of the running one.
    private nonisolated static func verify(_ app: URL) throws {
        func check(_ s: OSStatus) throws { if s != errSecSuccess { throw NSError(domain: NSOSStatusErrorDomain, code: Int(s)) } }
        var me: SecCode?, mine: SecStaticCode?, new: SecStaticCode?, requirement: SecRequirement?
        try check(SecCodeCopySelf([], &me))
        try check(SecCodeCopyStaticCode(me!, [], &mine))
        try check(SecCodeCopyDesignatedRequirement(mine!, [], &requirement))
        try check(SecStaticCodeCreateWithPath(app as CFURL, [], &new))
        try check(SecStaticCodeCheckValidity(new!, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode), requirement))
    }

    private nonisolated static func run(_ tool: String, _ arguments: String...) throws {
        let p = try Process.run(URL(fileURLWithPath: tool), arguments: arguments)
        p.waitUntilExit()
        if p.terminationStatus != 0 { throw CocoaError(.fileReadCorruptFile) }
    }
}
