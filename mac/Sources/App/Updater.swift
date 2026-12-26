import AppKit
import Security

/// Asks GitHub once a day for a newer version, and downloads it. It replaces the app when the person
/// quits, after 30 minutes without use, or when they choose it in the menu.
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
    private enum Reopen { case no, front, background }
    private var reopen = Reopen.no
    /// Tells the new version to open behind the other windows.
    nonisolated static let backgroundFlag = "--background"
    private static let unusedTime: TimeInterval = 30 * 60
    private var lastUsed = Date()
    /// The new version, chosen in the menu, could not be put in place.
    var onError: (Error) -> Void = { _ in }

    nonisolated init() {}

    /// Tries every hour until it works, then rests for a day. A 24-hour timer would be late, as it stops while the Mac sleeps.
    func start() {
        every(3600) { $0.checkIfDue() }
        every(60) { $0.installIfUnused() }
        checkIfDue()
    }

    private func every(_ seconds: TimeInterval, _ go: @escaping @MainActor (Updater) -> Void) {
        let t = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in MainActor.assumeIsolated { if let self { go(self) } } }
        t.tolerance = seconds / 6
        RunLoop.main.add(t, forMode: .common)
    }

    private func checkIfDue() {
        guard Date().timeIntervalSince(lastCheck) > 86_400 else { return }
        Task {
            guard let (data, _) = try? await network.data(from: Self.feed), let r = try? JSONDecoder().decode(Release.self, from: data) else { return }
            if Self.isNewer(r.tag_name, than: Self.version(of: Bundle.main.bundleURL)) {
                available = r
                // If this fails, the menu item stays and shows why when it is chosen.
                do { try await download() } catch { return }
            }
            lastCheck = Date()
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
        guard let asset = r.assets.first(where: { $0.name == "DBFriend.dmg" }) else { throw CocoaError(.fileNoSuchFile) }
        let files = FileManager.default, app = Bundle.main.bundleURL
        guard files.isWritableFile(atPath: app.path), files.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
            throw DBError(message: "DBFriend can't change the folder it is in. Move it to Applications and open it from there.")
        }
        let temp = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        let new = temp.appendingPathComponent("DBFriend.app")
        do {
            let (dmg, _) = try await network.download(from: asset.browser_download_url)
            defer { try? files.removeItem(at: dmg) }
            try await Task.detached {
                try Self.copyApp(from: dmg, to: new, mount: temp.appendingPathComponent("disk").path)
                try Self.verify(new)
                // The signature doesn't tell which version is newer: refuse an old, really signed one.
                guard Self.version(of: new) == r.tag_name else { throw CocoaError(.fileReadCorruptFile) }
            }.value
        } catch { try? files.removeItem(at: temp); throw error }
        if let old = ready { try? files.removeItem(at: old.app.deletingLastPathComponent()) }
        ready = (r.tag_name, new)
    }

    /// Open databases count as use, as reopening would lose the SQL in the tabs.
    private func installIfUnused() {
        if NSApp.isActive || !MainWindow.all.isEmpty || NSApp.modalWindow != nil || NSApp.windows.contains(where: { $0.attachedSheet != nil }) { lastUsed = Date() }
        if ready != nil, Date().timeIntervalSince(lastUsed) > Self.unusedTime { quit(.background) }
    }

    /// Quits, which puts the new version in place, and opens it.
    func install() { quit(.front) }

    /// Through the run loop: called straight from a Task, `terminate` waits for an answer that needs the
    /// main queue this Task is holding, and hangs.
    private func quit(_ r: Reopen) {
        reopen = r
        RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
    }

    /// MySQL refused an edit, so the app stays open.
    func quitRefused() { reopen = .no }

    /// The last thing before the app quits. False if it was to reopen as the new version but that can't be
    /// put in place: the app then stays open, instead of restarting over and over.
    func finish() -> Bool {
        let app = Bundle.main.bundleURL, how = reopen
        reopen = .no
        if let new = ready?.app {
            ready = nil
            defer { try? FileManager.default.removeItem(at: new.deletingLastPathComponent()) }
            do { _ = try FileManager.default.replaceItemAt(app, withItemAt: new) } catch {
                if how == .front { let report = onError; RunLoop.main.perform { report(error) } }
                if how != .no { return false }
            }
        }
        guard how != .no else { return true }
        // Waits until this copy is gone.
        let script = "while kill -0 $0 2>/dev/null; do sleep 0.1; done; exec open \"$@\""
        _ = try? Process.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script, "\(getpid())"] + (how == .front ? [app.path] : ["-g", app.path, "--args", Self.backgroundFlag]))
        return true
    }

    /// Opens the disk image without showing it.
    private nonisolated static func copyApp(from dmg: URL, to new: URL, mount: String) throws {
        try run("/usr/bin/hdiutil", "attach", "-quiet", "-nobrowse", "-readonly", "-mountpoint", mount, dmg.path)
        defer { try? run("/usr/bin/hdiutil", "detach", "-quiet", "-force", mount) }
        try run("/usr/bin/ditto", mount + "/DBFriend.app", new.path)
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
