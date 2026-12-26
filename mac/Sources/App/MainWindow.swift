import AppKit
import UniformTypeIdentifiers

/// The window of one connection.
final class MainWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuDelegate, NSUserInterfaceValidations {
    static var all: [MainWindow] = []

    let profile: Profile
    /// New tabs connect with this, so its database follows the chosen one.
    private(set) var login: Login
    private let session: Session
    private(set) var databases: [String]
    private(set) var tables: [TableInfo] = []
    private(set) var tabs: [Tab] = []
    private(set) var current: Tab?
    var database: String { login.database }
    var currentTable: TableRef? { (current as? TableTab)?.ref }

    private lazy var sidebar = Sidebar(self)
    private lazy var tabBar = TabBar(self)
    private let details = DetailsPane()
    private let area = NSView()
    private let hint = label("Click a table to see its rows, or press ⌘T to write a query", size: 13, color: .tertiaryLabelColor)
    private let split = NSSplitViewController()
    private var detailsItem: NSSplitViewItem!
    private let picker = FlatPopup(size: 12, weight: .medium)
    private var closing = false
    private var queryCount = 0

    init(_ profile: Profile, _ session: Session, login: Login, databases: [String]) {
        self.profile = profile
        self.session = session
        self.login = login
        self.databases = databases
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 740), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        super.init(window: w)
        w.title = profile.title
        w.subtitle = "\(login.user)@\(login.host):\(login.port)"
        w.toolbarStyle = .unifiedCompact
        w.minSize = NSSize(width: 760, height: 420)
        w.isReleasedWhenClosed = false
        w.tabbingMode = .disallowed
        w.delegate = self

        let center = NSViewController()
        center.view = NSView()
        let content = vstack([tabBar, line(), area])
        content.translatesAutoresizingMaskIntoConstraints = false
        center.view.addSubview(content)
        NSLayoutConstraint.activate([content.topAnchor.constraint(equalTo: center.view.safeAreaLayoutGuide.topAnchor), content.leadingAnchor.constraint(equalTo: center.view.leadingAnchor),
                                     content.trailingAnchor.constraint(equalTo: center.view.trailingAnchor), content.bottomAnchor.constraint(equalTo: center.view.bottomAnchor)])
        hint.translatesAutoresizingMaskIntoConstraints = false
        center.view.addSubview(hint)
        NSLayoutConstraint.activate([hint.centerXAnchor.constraint(equalTo: area.centerXAnchor), hint.centerYAnchor.constraint(equalTo: area.centerYAnchor)])

        let side = NSSplitViewItem(sidebarWithViewController: sidebar)
        side.minimumThickness = 170
        side.maximumThickness = 420
        let middle = NSSplitViewItem(viewController: center)
        middle.minimumThickness = 400
        detailsItem = NSSplitViewItem(inspectorWithViewController: details)
        detailsItem.minimumThickness = 240
        detailsItem.maximumThickness = 520
        detailsItem.isCollapsed = true
        for i in [side, middle, detailsItem!] { split.addSplitViewItem(i) }
        w.contentViewController = split
        w.setContentSize(NSSize(width: 1180, height: 740))
        split.splitView.setPosition(220, ofDividerAt: 0)

        let bar = NSToolbar(identifier: "main")
        bar.delegate = self
        bar.displayMode = .iconOnly
        bar.allowsUserCustomization = false
        w.toolbar = bar
        w.center()
        w.setFrameAutosaveName("main")
        Self.all.append(self)
        tabsChanged()
        showDatabases()
        restoreDrafts()
        reload()
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .init("database"), .flexibleSpace, .init("query"), .init("refresh"), .init("details")]
    }
    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(t) }
    func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar f: Bool) -> NSToolbarItem? {
        let i = NSToolbarItem(itemIdentifier: id)
        func set(_ name: String, _ title: String, _ action: Selector) {
            i.image = symbol(name, 12.5)
            i.label = title
            i.toolTip = title
            i.isBordered = true
            i.target = self
            i.action = action
        }
        switch id.rawValue {
        case "database":
            picker.target = self
            picker.action = #selector(pickDatabase)
            picker.setAccessibilityLabel("Database")
            picker.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
            i.view = picker
            i.label = "Database"
            i.toolTip = "Database"
        case "query": set("square.and.pencil", "New Query", #selector(newQuery(_:)))
        case "refresh": set("arrow.clockwise", "Refresh", #selector(refresh(_:)))
        case "details": set("sidebar.trailing", "Details", #selector(toggleDetails(_:)))
        default: return nil
        }
        return i
    }

    private func showDatabases() {
        let m = NSMenu()
        if database.isEmpty { m.addItem(NSMenuItem(title: "Choose a database", action: nil, keyEquivalent: "")) }
        for d in databases {
            let i = NSMenuItem(title: d, action: nil, keyEquivalent: "")
            i.image = symbol("cylinder", 10.5)
            i.representedObject = d
            m.addItem(i)
            if d == database { picker.select(nil) }
        }
        m.addItem(.separator())
        m.addItem(Action("New Database…") { [weak self] in self?.showDatabases(); self?.newDatabase() })
        if !database.isEmpty, !Connection.systemDatabases.contains(database) { m.addItem(Action("Drop \(database)…") { [weak self] in self?.showDatabases(); self?.dropDatabase() }) }
        picker.menu = m
        picker.selectItem(at: max(0, m.items.firstIndex { $0.representedObject as? String == database } ?? 0))
    }

    @objc private func pickDatabase() {
        guard let d = picker.selectedItem?.representedObject as? String, d != database else { return }
        use(d)
    }

    func use(_ d: String) {
        login.database = d
        UserDefaults.standard.set(d, forKey: "database.\(profile.id)")
        tables = []
        sidebar.reload()
        showDatabases()
        reload()
    }

    // MARK: Tables

    /// Reads the databases and tables again.
    func reload() {
        let db = database
        session.run({ c -> ([String], [TableInfo]) in
            let all = try c.databases()
            return (all, all.contains(db) ? try c.tables(db) : [])
        }) { [weak self] r in
            guard let self, self.database == db else { return }
            switch r {
            case .success(let (all, tables)):
                self.databases = all
                if !all.contains(db) { self.login.database = "" }
                self.tables = tables
                self.showDatabases()
                self.sidebar.reload()
            case .failure(let e): alert(e, self.window, title: "Can't read the list of tables")
            }
        }
    }

    func tableInfo(_ r: TableRef) -> TableInfo? { r.db == database ? tables.first { $0.name == r.name } : nil }

    func open(_ t: TableInfo, preview: Bool) {
        let ref = TableRef(db: database, name: t.name)
        if let open = tabs.first(where: { ($0 as? TableTab)?.ref == ref }) {
            if !preview { open.isPreview = false }
            return select(open)
        }
        let tab = TableTab(self, ref, isView: t.isView)
        tab.isPreview = preview
        if preview, let i = tabs.firstIndex(where: \.isPreview) {
            let old = tabs[i]
            tabs[i] = tab
            if current === old { old.view.removeFromSuperview(); current = nil }
            old.close()
        } else {
            tabs.append(tab)
        }
        select(tab)
    }

    private func run(_ sql: [String], _ title: String, form: Form? = nil, then: @escaping () -> Void = {}) {
        session.run(write: true, { c in for s in sql { try c.query(s) } }) { [weak self] r in
            guard let self else { return }
            if let form { form.finish(r) { _ in then() } } else if case .failure(let e) = r { alert(e, self.window, title: title) } else { then() }
            self.reload()
        }
    }

    private func forget(_ names: [String], in db: String) {
        for t in tabs { if let r = (t as? TableTab)?.ref, r.db == db, names.contains(r.name) { remove(t) } }
    }

    func newTable() {
        guard !database.isEmpty, let window else { return NSSound.beep() }
        let name = field(), db = database
        Form("New Table", ok: "Create", rows: [("Name", name), ("", label("It starts with an auto-increment id. Add columns in Structure."))]) { [weak self] f in
            let n = name.stringValue
            guard !n.isEmpty else { return f.fail(DBError(message: "Enter a name.")) }
            self?.run(["CREATE TABLE \(SQL.ident(db)).\(SQL.ident(n)) (id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY)"], "", form: f) {
                guard let self, self.database == db else { return }
                self.open(TableInfo(name: n), preview: false)
                (self.current as? TableTab)?.showStructure()
            }
        }.begin(window)
    }

    func rename(_ t: TableInfo) {
        guard let window else { return }
        let name = field(t.name), db = database
        Form("Rename \(t.name)", ok: "Rename", rows: [("New name", name)]) { [weak self] f in
            let n = name.stringValue
            guard !n.isEmpty else { return f.fail(DBError(message: "Enter a name.")) }
            if n == t.name { return f.close() }
            self?.run(["RENAME TABLE \(SQL.ident(db)).\(SQL.ident(t.name)) TO \(SQL.ident(db)).\(SQL.ident(n))"], "", form: f) { self?.forget([t.name], in: db) }
        }.begin(window)
    }

    func truncate(_ t: TableInfo) {
        let db = database
        confirm(window, "Empty \(t.name)?", "Every row in the table is deleted. You can't undo this.", "Empty Table") { [weak self] in
            self?.run(["TRUNCATE TABLE \(SQL.ident(db)).\(SQL.ident(t.name))"], "Can't empty \(t.name)") {
                self?.tabs.first { ($0 as? TableTab)?.ref == TableRef(db: db, name: t.name) }?.refresh()
            }
        }
    }

    func drop(_ list: [TableInfo]) {
        let db = database, names = list.map(\.name)
        confirm(window, list.count == 1 ? "Drop \(names[0])?" : "Drop \(list.count) tables?",
                (list.count > 1 ? names.prefix(12).joined(separator: ", ") + (names.count > 12 ? " and \(names.count - 12) more" : "") + "\n\n" : "") + "Their structure and all their rows are deleted. You can't undo this.", "Drop") { [weak self] in
            let sql = list.map { "DROP \($0.isView ? "VIEW" : "TABLE") \(SQL.ident(db)).\(SQL.ident($0.name))" }
            self?.run(sql, "Can't drop \(list.count == 1 ? names[0] : "all of them")") { self?.forget(names, in: db) }
        }
    }

    private func newDatabase() {
        guard let window else { return }
        let name = field()
        Form("New Database", ok: "Create", rows: [("Name", name), ("", label("Uses utf8mb4 text."))]) { [weak self] f in
            let n = name.stringValue
            guard !n.isEmpty else { return f.fail(DBError(message: "Enter a name.")) }
            self?.run(["CREATE DATABASE \(SQL.ident(n)) CHARACTER SET utf8mb4"], "", form: f) { self?.use(n) }
        }.begin(window)
    }

    private func dropDatabase() {
        guard let window else { return }
        let name = field(), db = database
        Form("Drop the database \(db)?", ok: "Drop", rows: [("", label("All \(tables.count) tables and their rows are deleted. You can't undo this.")), ("Type its name", name)]) { [weak self] f in
            guard name.stringValue == db else { return f.fail(DBError(message: "The name doesn't match.")) }
            self?.run(["DROP DATABASE \(SQL.ident(db))"], "", form: f) {
                guard let self else { return }
                for t in self.tabs where (t as? TableTab)?.ref.db == db { self.remove(t) }
                self.use("")
            }
        }.begin(window)
    }

    // MARK: Tabs

    func tabsChanged() {
        guard isWindowLoaded, tabs.isEmpty || current != nil else { return }
        tabBar.reload()
        hint.isHidden = !tabs.isEmpty
    }

    func select(_ t: Tab) {
        if current === t { t.focusContent(); return }
        current?.commit()
        details.commit()
        current?.view.removeFromSuperview()
        current = t
        area.fill(t.view)
        tabsChanged()
        t.focusContent()
        sidebar.select(currentTable)
        details.tab = t
        detailsChanged()
    }

    /// Saves, asks if needed, then closes.
    func close(_ t: Tab) {
        t.commit()
        Session.settle { [weak self] ok in
            guard ok, let self, self.tabs.contains(where: { $0 === t }) else { return }
            if let w = t.closeWarning { confirm(self.window, "Close this query?", w, "Close") { self.remove(t) } } else { self.remove(t) }
        }
    }

    private func remove(_ t: Tab) {
        guard let i = tabs.firstIndex(where: { $0 === t }) else { return }
        tabs.remove(at: i)
        if current === t {
            t.view.removeFromSuperview()
            current = nil
            details.tab = nil
            if !tabs.isEmpty { select(tabs[min(i, tabs.count - 1)]) } else { sidebar.select(nil); detailsChanged() }
        }
        t.close()
        tabsChanged()
        keepDrafts()
    }

    func addQuery(_ text: String = "", name: String? = nil) {
        queryCount += 1
        let t = QueryTab(self, name: name ?? "Query \(queryCount)", text: text)
        tabs.append(t)
        select(t)
    }

    @objc func newQuery(_ sender: Any?) { addQuery() }
    @objc func closeTab(_ sender: Any?) { if let current { close(current) } else { window?.performClose(nil) } }
    @objc func nextTab(_ sender: Any?) { step(1) }
    @objc func previousTab(_ sender: Any?) { step(-1) }
    private func step(_ n: Int) {
        guard let i = tabs.firstIndex(where: { $0 === current }) else { return }
        select(tabs[(i + n + tabs.count) % tabs.count])
    }
    @objc func selectTab(_ sender: NSMenuItem) { if sender.tag <= tabs.count { select(tabs[sender.tag - 1]) } }
    /// Finds text in the SQL editor, or goes to the search field of a table.
    @objc func find(_ sender: Any?) {
        if let q = current as? QueryTab { q.focusContent(); q.code.text.performTextFinderAction(sender) } else { (current as? TableTab)?.find(sender) }
    }
    @objc func refresh(_ sender: Any?) { reload(); current?.refresh() }

    // MARK: Unsaved queries survive closing the window

    private var draftTimer: Timer?
    func keepDrafts() {
        draftTimer?.invalidate()
        draftTimer = .scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in self?.writeDrafts() }
    }
    private func writeDrafts() {
        draftTimer?.invalidate()
        let list = tabs.compactMap { $0 as? QueryTab }.filter { $0.closeWarning != nil && $0.code.string.utf8.count < 1 << 20 }
        UserDefaults.standard.set(list.map { ["name": $0.name, "text": $0.code.string] }, forKey: "drafts.\(profile.id)")
    }
    private func restoreDrafts() {
        for d in UserDefaults.standard.array(forKey: "drafts.\(profile.id)") as? [[String: String]] ?? [] { addQuery(d["text"] ?? "", name: d["name"]) }
    }

    // MARK: Details

    @objc func toggleDetails(_ sender: Any?) {
        details.commit()
        detailsItem.animator().isCollapsed.toggle()
        DispatchQueue.main.async { self.detailsChanged() }
    }
    func showDetails() { if detailsItem.isCollapsed { toggleDetails(nil) } }
    func detailsChanged() {
        if isWindowLoaded, detailsItem != nil, !detailsItem.isCollapsed { details.reload() }
        if viewer?.panel.isVisible == true { showViewer() }
    }

    private(set) var viewer: ValueViewer?
    /// Space opens and closes the viewer, as in Finder.
    @objc func toggleViewer(_ sender: Any? = nil) {
        if viewer?.panel.isVisible == true { viewer?.panel.close() } else { viewer = viewer ?? ValueViewer(); showViewer(open: true) }
    }
    func view(_ v: CellValue) { viewer = viewer ?? ValueViewer(); viewer?.show(v); viewer?.panel.orderFront(nil) }
    private func showViewer(open: Bool = false) {
        let tab = current
        tab?.loadValue { [weak self, weak tab] v in
            guard let self, self.current === tab, let viewer = self.viewer, open || viewer.panel.isVisible else { return }
            guard let v else { if open { NSSound.beep() }; return }
            viewer.show(v)
            if open { viewer.panel.orderFront(nil) }
        }
    }

    // MARK: Export

    @objc func exportCurrent(_ sender: Any?) {
        if let r = currentTable, let t = tableInfo(r) { export([t]) } else { export(tables) }
    }

    func export(_ list: [TableInfo]) {
        guard let window, !list.isEmpty else { return NSSound.beep() }
        let db = database, one = list.count == 1 ? list[0] : nil
        let format = popup(one == nil ? ["SQL"] : ["SQL", "CSV"])
        let content = popup(["Structure and data", "Structure only", "Data only"])
        let drop = NSButton(checkboxWithTitle: "Drop existing tables first (SQL)", target: nil, action: nil)
        drop.state = .on
        let flag = CancelFlag(), work = Session(login)
        let form = Form(one.map { "Export \($0.name)" } ?? "Export \(list.count) tables", ok: "Export…", rows: [("Format", format), ("Content", content), ("", drop)]) { f in
            let isCSV = format.titleOfSelectedItem == "CSV", c = content.indexOfSelectedItem
            let o = DumpOptions(structure: c != 2, data: c != 1, drop: drop.state == .on)
            let p = NSSavePanel()
            p.nameFieldStringValue = (one?.name ?? db).replacingOccurrences(of: "/", with: "-") + (isCSV ? ".csv" : ".sql")
            p.beginSheetModal(for: f.sheet) { r in
                guard r == .OK, let url = p.url else { f.busy = false; return }
                f.note("Exporting…", good: true)
                let tell: (Int) -> Void = { n in DispatchQueue.main.async { if !flag.isSet { f.note("\(number(n)) rows…", good: true) } } }
                work.run({ conn in
                    if isCSV, let one {
                        let t = TableRef(db: db, name: one.name)
                        let names = try conn.shape(db, one.name).columns.map(\.name)
                        try Export.csv(conn, "SELECT \(names.map(SQL.ident).joined(separator: ", ")) FROM \(t.sql)", names: names, to: url, cancel: flag, progress: tell)
                    } else {
                        try Export.dump(conn, db, tables: list, o, to: url, cancel: flag, progress: tell)
                    }
                }) { r in
                    if flag.isSet { return }
                    f.finish(r) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
        }
        form.onClose = { flag.set(); work.close() }
        form.begin(window)
    }

    // MARK: Import

    @objc func importSQL(_ sender: Any?) {
        guard let window else { return }
        let p = NSOpenPanel()
        p.allowedContentTypes = [UTType(filenameExtension: "sql") ?? .plainText, .plainText]
        p.prompt = "Choose"
        p.beginSheetModal(for: window) { [weak self] in
            if $0 == .OK, let u = p.url { self?.importFile(u) }
        }
    }

    /// Runs a file straight from disk, without showing its text.
    func importFile(_ url: URL) {
        guard let window else { return }
        let targets = databases.filter { !Connection.systemDatabases.contains($0) }
        guard !targets.isEmpty else { return alert(DBError(message: "Create a database first, then import into it."), window, title: "Can't import \(url.lastPathComponent)") }
        let into = popup(targets, selected: database), bar = NSProgressIndicator()
        bar.isIndeterminate = false
        bar.maxValue = 1
        bar.widthAnchor.constraint(equalToConstant: 300).isActive = true
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
        let flag = CancelFlag()
        var work: Session?, ran = false
        let form = Form("Import SQL File", ok: "Import", rows: [
            ("File", label("\(url.lastPathComponent)  \(size)", size: 13, color: .labelColor)), ("Into", into),
            ("", label("The file can replace or drop tables that already exist.", size: 11, color: .secondaryLabelColor)), ("", bar),
        ]) { [weak self] f in
            guard let self, let db = into.titleOfSelectedItem else { return }
            var l = self.login
            l.database = db
            // A new session each time: a failed file can leave its settings behind.
            work?.close()
            let s = Session(l, purpose: .script), start = Date()
            work = s
            ran = true
            into.isEnabled = false
            f.note("Importing…", good: true)
            s.run({ c in
                try Import.run(url, on: c, cancel: flag) { p in
                    DispatchQueue.main.async {
                        if flag.isSet || !f.busy { return }
                        bar.doubleValue = Double(p.done) / Double(max(p.size, 1))
                        f.note("\(Int(bar.doubleValue * 100))% · \(number(p.statements)) statements", good: true)
                    }
                }
            }) { [weak self] r in
                if flag.isSet { self?.refresh(nil); return }
                into.isEnabled = true
                if case .failure(let e) = r { return f.fail(e) }
                f.finish(r) { p in
                    guard let self, let window = self.window else { return }
                    if self.database != db { self.use(db) }
                    let a = NSAlert()
                    a.messageText = "Imported \(url.lastPathComponent)"
                    a.informativeText = "\(number(p.statements)) statements in \(String(format: "%.1f", -start.timeIntervalSinceNow)) s, into \(db)."
                    a.beginSheetModal(for: window)
                }
            }
        }
        form.onClose = { [weak self] in
            flag.set()
            work?.cancel()
            work?.close()
            if ran { self?.refresh(nil) }
        }
        form.begin(window)
    }

    // MARK: Closing

    func commit() { details.commit(); current?.commit() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closing { return true }
        commit()
        writeDrafts()
        Session.settle { [weak self] ok in
            guard ok, let self else { return }
            self.closing = true
            self.window?.close()
        }
        return false
    }
    func windowWillClose(_ n: Notification) {
        viewer?.panel.close()
        writeDrafts()
        for t in tabs { t.close() }
        session.close()
        Self.all.removeAll { $0 === self }
        if Self.all.isEmpty && !App.quitting { ConnectWindow.shared.showWindow(nil) }
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(exportCurrent(_:)): return !tables.isEmpty
        case #selector(selectTab(_:)): return item.tag <= tabs.count
        case #selector(toggleViewer(_:)): return current != nil
        case #selector(nextTab(_:)), #selector(previousTab(_:)): return tabs.count > 1
        default: return true
        }
    }
}
