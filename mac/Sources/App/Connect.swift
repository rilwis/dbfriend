import AppKit
import Security

struct Profile: Codable, Equatable {
    var id = UUID().uuidString
    var name = ""
    var host = "127.0.0.1"
    var port = 3306
    var user = "root"
    var title: String { name.isEmpty ? host : name }
}

/// Saved connections. Passwords are kept in the Keychain, everything else in the app's preferences.
enum Profiles {
    static var all: [Profile] {
        get { UserDefaults.standard.data(forKey: "connections").flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "connections") }
    }

    private static func query(_ id: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Bundle.main.bundleIdentifier ?? "dbfriend", kSecAttrAccount: id]
    }
    static func password(_ p: Profile) throws -> String {
        var q = query(p.id), out: CFTypeRef?
        q[kSecReturnData] = true
        let rc = SecItemCopyMatching(q as CFDictionary, &out)
        if rc == errSecItemNotFound { return "" }
        guard rc == errSecSuccess, let d = out as? Data else { throw keychain(rc) }
        return String(decoding: d, as: UTF8.self)
    }
    static func setPassword(_ s: String, _ p: Profile) throws {
        let q = query(p.id)
        if s.isEmpty { SecItemDelete(q as CFDictionary); return }
        var rc = SecItemUpdate(q as CFDictionary, [kSecValueData: Data(s.utf8)] as CFDictionary)
        if rc == errSecItemNotFound {
            var add = q
            add[kSecValueData] = Data(s.utf8)
            add[kSecAttrLabel] = "dbfriend: \(p.title)"
            rc = SecItemAdd(add as CFDictionary, nil)
        }
        if rc != errSecSuccess { throw keychain(rc) }
    }
    static func delete(_ p: Profile) {
        SecItemDelete(query(p.id) as CFDictionary)
        all.removeAll { $0.id == p.id }
        for k in ["database", "drafts"] { UserDefaults.standard.removeObject(forKey: "\(k).\(p.id)") }
    }
    private static func keychain(_ rc: OSStatus) -> DBError {
        DBError(message: "Keychain: \(SecCopyErrorMessageString(rc, nil) as String? ?? "error \(rc)")")
    }
}

/// The first window: the list of saved connections.
final class ConnectWindow: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSUserInterfaceValidations {
    static let shared = ConnectWindow()
    private let table = NSTableView()
    private let spinner = NSProgressIndicator()
    private let empty = label("No connections yet", size: 13, color: .tertiaryLabelColor)
    private lazy var connectButton = NSButton(title: "Connect", target: self, action: #selector(connectSelected))
    private var profiles = Profiles.all

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 400), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        super.init(window: w)
        w.title = "Connections"
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 380, height: 280)
        w.tabbingMode = .disallowed
        let c = NSTableColumn(identifier: .init("c"))
        table.addTableColumn(c)
        table.headerView = nil
        table.rowHeight = 46
        table.style = .inset
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(connectSelected)
        table.setAccessibilityLabel("Connections")
        let m = NSMenu()
        m.delegate = self
        table.menu = m
        let s = NSScrollView()
        s.documentView = table
        s.hasVerticalScroller = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        connectButton.keyEquivalent = "\r"
        connectButton.bezelStyle = .rounded
        let v = NSView()
        v.fill(vstack([s, line(), bar([icon("plus", "New Connection", self, #selector(add)), icon("minus", "Delete Connection", self, #selector(removeSelected)), icon("pencil", "Edit Connection", self, #selector(editSelected)), spacer(), spinner, connectButton], height: 46)]))
        empty.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(empty)
        NSLayoutConstraint.activate([empty.centerXAnchor.constraint(equalTo: v.centerXAnchor), empty.centerYAnchor.constraint(equalTo: v.centerYAnchor, constant: -20)])
        // Without this, layout shrinks the window to its narrowest.
        v.widthAnchor.constraint(greaterThanOrEqualToConstant: 440).isActive = true
        w.contentView = v
        w.setContentSize(NSSize(width: 460, height: 400))
        w.center()
        w.setFrameAutosaveName("connections")
        reload()
        if !profiles.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func reload() {
        profiles = Profiles.all
        table.reloadData()
        empty.isHidden = !profiles.isEmpty
        update()
    }
    private var selected: Profile? { table.selectedRow >= 0 && table.selectedRow < profiles.count ? profiles[table.selectedRow] : nil }
    private func update() { connectButton.isEnabled = selected != nil && !busy }
    private var busy = false { didSet { busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil); update() } }

    func numberOfRows(in t: NSTableView) -> Int { profiles.count }
    func tableViewSelectionDidChange(_ n: Notification) { update() }
    func tableView(_ t: NSTableView, viewFor c: NSTableColumn?, row: Int) -> NSView? {
        let p = profiles[row], v = NSTableCellView()
        let im = NSImageView(image: symbol("cylinder.split.1x2", 17, .light))
        im.symbolConfiguration = .init(pointSize: 20, weight: .light)
        im.contentTintColor = .controlAccentColor
        let name = label(p.title, size: 13, color: .labelColor, bold: true)
        let text = NSStackView(views: [name, label("\(p.user)@\(p.host):\(p.port)")])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        let s = NSStackView(views: [im.width(30), text])
        s.spacing = 10
        v.fill(s, left: 4)
        v.textField = name
        return v
    }
    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        guard table.clickedRow >= 0 else { return }
        table.selectRowIndexes([table.clickedRow], byExtendingSelection: false)
        m.addItem(Action("Connect") { [weak self] in self?.connectSelected() })
        m.addItem(Action("Edit…") { [weak self] in self?.editSelected() })
        m.addItem(Action("Delete…") { [weak self] in self?.removeSelected() })
    }

    @objc func connectSelected() {
        guard let p = selected, !busy else { return }
        do {
            var l = Login(host: p.host, port: p.port, user: p.user, password: try Profiles.password(p))
            busy = true
            let s = Session(l), last = UserDefaults.standard.string(forKey: "database.\(p.id)") ?? ""
            s.run({ try $0.databases() }) { [weak self] r in
                guard let self else { return }
                self.busy = false
                switch r {
                case .success(let all):
                    l.database = all.contains(last) ? last : all.filter { !Connection.systemDatabases.contains($0) }.first ?? ""
                    MainWindow(p, s, login: l, databases: all).showWindow(nil)
                    self.close()
                case .failure(let e): alert(e, self.window, title: "Can't connect to \(p.title)")
                }
            }
        } catch { alert(error, window) }
    }

    @objc func add() { form(nil) }
    @objc private func editSelected() { if let selected { form(selected) } }
    @objc private func removeSelected() {
        guard let p = selected else { return }
        confirm(window, "Delete the connection \(p.title)?", "Its saved password and unsaved queries are removed too. Your databases are not affected.", "Delete") { [weak self] in
            Profiles.delete(p)
            self?.reload()
        }
    }

    private func form(_ old: Profile?) {
        guard let window else { return }
        let p = old ?? Profile()
        let name = field(p.name, placeholder: "Local"), host = field(p.host), port = field(String(p.port)), user = field(p.user)
        let password = NSSecureTextField(string: "")
        if old != nil { password.placeholderString = "Unchanged" }
        func read() throws -> (Profile, String?) {
            var n = p
            n.name = name.stringValue
            n.host = host.stringValue.trimmingCharacters(in: .whitespaces)
            // On a Mac, "localhost" may try IPv6 first, where MySQL often doesn't listen.
            if n.host.isEmpty { n.host = "127.0.0.1" }
            guard let x = Int(port.stringValue), (1...65535).contains(x) else { throw DBError(message: "The port must be a number from 1 to 65535.") }
            n.port = x
            n.user = user.stringValue
            return (n, old != nil && password.stringValue.isEmpty ? nil : password.stringValue)
        }
        let test = NSButton(title: "Test", target: nil, action: nil)
        let f = Form(old == nil ? "New Connection" : "Edit Connection", ok: "Save", rows: [("Name", name), ("Host", host), ("Port", port), ("User", user), ("Password", password)], buttons: [test]) { [weak self] f in
            do {
                let (n, pw) = try read()
                if let pw { try Profiles.setPassword(pw, n) }
                var all = Profiles.all
                if let i = all.firstIndex(where: { $0.id == n.id }) { all[i] = n } else { all.append(n) }
                Profiles.all = all
                f.close()
                self?.reload()
                if let i = all.firstIndex(of: n) { self?.table.selectRowIndexes([i], byExtendingSelection: false) }
            } catch { f.fail(error) }
        }
        let tester = Action("Test") { [weak f] in
            guard let f else { return }
            do {
                let (n, pw) = try read()
                let s = Session(Login(host: n.host, port: n.port, user: n.user, password: try pw ?? Profiles.password(n)))
                f.note("Connecting…", good: true)
                s.run({ $0.version }) { r in
                    switch r {
                    case .success(let v): f.note("Connected to MySQL \(v)", good: true)
                    case .failure(let e): f.note(e.localizedDescription)
                    }
                    s.close()
                }
            } catch { f.note(error.localizedDescription) }
        }
        test.target = tester
        test.action = tester.action
        f.onClose = { _ = tester }
        f.begin(window)
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool { true }
}
