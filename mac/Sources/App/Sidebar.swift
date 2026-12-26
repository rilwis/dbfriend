import AppKit

/// The list of tables and views, with a filter at the bottom.
final class Sidebar: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSSearchFieldDelegate {
    private unowned let main: MainWindow
    private let outline = SidebarOutline()
    private let search = NSSearchField()

    final class Group { let title: String; var items: [Item] = []; init(_ t: String) { title = t } }
    final class Item { let info: TableInfo; init(_ i: TableInfo) { info = i } }
    private let groups = [Group("Tables"), Group("Views")]
    private var visible: [Group] { groups.filter { !$0.items.isEmpty } }

    init(_ main: MainWindow) { self.main = main; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let c = NSTableColumn(identifier: .init("name"))
        outline.addTableColumn(c)
        outline.outlineTableColumn = c
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .custom
        outline.rowHeight = 24
        outline.floatsGroupRows = false
        outline.indentationPerLevel = 0
        outline.allowsMultipleSelection = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(click)
        outline.doubleAction = #selector(double)
        outline.onReturn = { [weak self] in self?.double() }
        outline.setAccessibilityLabel("Tables")
        let m = NSMenu()
        m.delegate = self
        outline.menu = m
        let s = NSScrollView()
        s.documentView = outline
        s.hasVerticalScroller = true
        s.drawsBackground = false
        search.placeholderString = "Filter Tables"
        search.controlSize = .small
        search.font = .systemFont(ofSize: 11)
        search.delegate = self
        view = NSView()
        view.fill(vstack([s, line(), bar([icon("plus", "New Table", self, #selector(newTable)), search], height: 30)]))
    }

    func reload() {
        guard isViewLoaded else { return }
        let q = search.stringValue
        let list = main.tables.filter { q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) }
        groups[0].items = list.filter { !$0.isView }.map(Item.init)
        groups[1].items = list.filter(\.isView).map(Item.init)
        outline.reloadData()
        for g in visible { outline.expandItem(g) }
        select(main.currentTable)
    }

    func select(_ ref: TableRef?) {
        guard let ref, ref.db == main.database, let item = groups.flatMap(\.items).first(where: { $0.info.name == ref.name }) else { return outline.deselectAll(nil) }
        let r = outline.row(forItem: item)
        if r >= 0, outline.selectedRowIndexes != [r] { outline.selectRowIndexes([r], byExtendingSelection: false); outline.scrollRowToVisible(r) }
    }

    func controlTextDidChange(_ n: Notification) { reload() }

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem i: Any?) -> Int { i == nil ? visible.count : (i as? Group)?.items.count ?? 0 }
    func outlineView(_ o: NSOutlineView, child n: Int, ofItem i: Any?) -> Any { (i as? Group)?.items[n] ?? visible[n] }
    func outlineView(_ o: NSOutlineView, isItemExpandable i: Any) -> Bool { i is Group }
    func outlineView(_ o: NSOutlineView, isGroupItem i: Any) -> Bool { i is Group }
    func outlineView(_ o: NSOutlineView, shouldSelectItem i: Any) -> Bool { i is Item }
    func outlineView(_ o: NSOutlineView, viewFor c: NSTableColumn?, item: Any) -> NSView? {
        if let g = item as? Group {
            let v = NSTableCellView(), l = label(g.title, bold: true)
            v.fill(l, top: 2)
            v.textField = l
            return v
        }
        guard let i = item as? Item else { return nil }
        let id = NSUserInterfaceItemIdentifier("table")
        let v = outline.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let v = SidebarCell(), l = label("", size: 12.5, color: .labelColor), im = NSImageView()
            let s = NSStackView(views: [im.width(16), l])
            s.spacing = 6
            v.fill(s)
            v.textField = l
            v.imageView = im
            v.identifier = id
            return v
        }()
        v.textField?.stringValue = i.info.name
        (v as? SidebarCell)?.symbolName = i.info.isView ? "eye" : "tablecells"
        let size = ByteCountFormatter.string(fromByteCount: Int64(i.info.bytes), countStyle: .file)
        v.toolTip = i.info.isView ? i.info.name : "\(i.info.name)\nabout \(number(i.info.rows ?? 0)) rows, \(size), \(i.info.engine)"
        return v
    }

    /// The keys held at the click itself, not those held now, which may be meant for another app.
    @objc private func click() {
        guard NSApp.currentEvent?.modifierFlags.isDisjoint(with: [.command, .shift]) != false, outline.clickedRow >= 0, let i = outline.item(atRow: outline.clickedRow) as? Item else { return }
        main.open(i.info, preview: true)
    }
    @objc private func double() {
        let r = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        if r >= 0, let i = outline.item(atRow: r) as? Item { main.open(i.info, preview: false) }
    }
    @objc private func newTable() { main.newTable() }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        let main = main
        let clicked = outline.clickedRow >= 0 ? outline.item(atRow: outline.clickedRow) as? Item : nil
        guard let t = clicked?.info else {
            m.addItem(Action("New Table…") { main.newTable() })
            m.addItem(Action("Import…") { main.importSQL(nil) })
            m.addItem(Action("Export Database…") { main.export(main.tables) })
            return
        }
        let all = outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? Item)?.info }
        let some = all.contains(t) ? all : [t], n = some.count
        m.addItem(Action("Open in New Tab") { main.open(t, preview: false) })
        m.addItem(Action("Show Structure") { main.open(t, preview: false); (main.current as? TableTab)?.showStructure() })
        m.addItem(Action("Copy Name") { put(t.name) })
        m.addItem(.separator())
        m.addItem(Action("New Table…") { main.newTable() })
        m.addItem(Action(n > 1 ? "Export \(n) Tables…" : "Export…") { main.export(some) })
        m.addItem(.separator())
        m.addItem(Action("Rename…") { main.rename(t) })
        if !t.isView { m.addItem(Action("Empty Table…") { main.truncate(t) }) }
        m.addItem(Action(n > 1 ? "Drop \(n) Tables…" : t.isView ? "Drop View…" : "Drop Table…") { main.drop(some) })
    }
}

/// Keeps its symbol in the accent color, and white on a selected row.
final class SidebarCell: NSTableCellView {
    var symbolName = "" { didSet { if symbolName != oldValue { paint() } } }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { paint() } } }
    private func paint() {
        imageView?.image = symbol(symbolName, 10.5).withSymbolConfiguration(.init(pointSize: 10.5, weight: .regular).applying(.init(paletteColors: [backgroundStyle == .emphasized ? .white : .controlAccentColor])))
    }
}

final class SidebarOutline: NSOutlineView {
    var onReturn: (() -> Void)?
    override func keyDown(with e: NSEvent) { if e.keyCode == 36 || e.keyCode == 76 { onReturn?() } else { super.keyDown(with: e) } }
}
