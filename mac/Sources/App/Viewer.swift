import AppKit

/// The value of one cell, for the viewer.
struct CellValue {
    var column: String
    var table: String
    var text: String?
    /// A search term to point out.
    var mark: String?
}

/// Colors JSON text and points out a search term.
func paint(_ t: NSTextView, json: Bool, mark: String?) {
    guard let s = t.textStorage else { return }
    let all = NSRange(location: 0, length: s.length), text = s.string as NSString
    s.beginEditing()
    s.setAttributes([.font: t.font ?? codeFont, .foregroundColor: NSColor.labelColor], range: all)
    if json, s.length < 400_000 {
        var i = 0, depthStart = 0
        let n = text.length
        var u = [unichar](repeating: 0, count: n)
        text.getCharacters(&u)
        while i < n {
            depthStart = i
            switch u[i] {
            case 34:
                i += 1
                while i < n, u[i] != 34 { i += u[i] == 92 ? 2 : 1 }
                i = min(n, i + 1)
                if !(i < n && u[i] == 58) { s.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(location: depthStart, length: i - depthStart)) }
            case 45, 48...57:
                while i < n, u[i] == 45 || u[i] == 43 || u[i] == 46 || u[i] == 69 || u[i] == 101 || (48...57).contains(u[i]) { i += 1 }
                s.addAttribute(.foregroundColor, value: NSColor.systemBlue, range: NSRange(location: depthStart, length: i - depthStart))
            case 97...122:
                while i < n, (97...122).contains(u[i]) { i += 1 }
                s.addAttribute(.foregroundColor, value: NSColor.systemPurple, range: NSRange(location: depthStart, length: i - depthStart))
            case 91, 93, 123, 125, 44, 58:
                i += 1
                s.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: depthStart, length: 1))
            default: i += 1
            }
        }
    }
    if let mark, !mark.isEmpty {
        for r in matches(text, mark, limit: 500) { s.addAttribute(.backgroundColor, value: markColor, range: r) }
    }
    s.endEditing()
}

let markColor = NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor.systemYellow.withAlphaComponent(0.35) : NSColor.systemYellow.withAlphaComponent(0.45) }

func matches(_ s: NSString, _ mark: String, limit: Int) -> [NSRange] {
    var out: [NSRange] = [], from = 0
    while out.count < limit {
        let r = s.range(of: mark, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: from, length: s.length - from))
        if r.location == NSNotFound || r.length == 0 { break }
        out.append(r)
        from = r.location + r.length
    }
    return out
}

/// A floating window with the whole value of the focused cell, like Quick Look. It follows the selection.
final class ValueViewer: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate, NSWindowDelegate, NSMenuDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { close() }
        @objc func closeTab(_ sender: Any?) { close() }
        override func keyDown(with e: NSEvent) { if e.keyCode == 49 { close() } else { super.keyDown(with: e) } }
    }
    private final class Tree: NSOutlineView {
        var onCopy: (() -> Void)?
        @objc func copy(_ sender: Any?) { onCopy?() }
        override func keyDown(with e: NSEvent) { if e.keyCode == 49 { window?.close() } else { super.keyDown(with: e) } }
        override func validateUserInterfaceItem(_ i: NSValidatedUserInterfaceItem) -> Bool { i.action == #selector(copy(_:)) ? selectedRow >= 0 : super.validateUserInterfaceItem(i) }
    }

    let panel: NSPanel
    private let mode = NSSegmentedControl(labels: ["Tree", "JSON", "Raw"], trackingMode: .selectOne, target: nil, action: nil)
    private let search = NSSearchField()
    private let info = label("")
    private let tree = Tree()
    private let treeScroll = NSScrollView()
    private let text = NSTextView()
    private let textScroll = NSScrollView()
    private var value = CellValue(column: "", table: "", text: nil)
    private var decoded: Decoded?
    /// The nodes to show while a filter is on.
    private var kept: Set<ObjectIdentifier>?

    override init() {
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 480), styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = true
        panel.minSize = NSSize(width: 340, height: 220)
        panel.delegate = self

        mode.controlSize = .small
        mode.target = self
        mode.action = #selector(modeChanged)
        search.placeholderString = "Filter"
        search.controlSize = .small
        search.font = .systemFont(ofSize: 11)
        search.delegate = self
        search.setAccessibilityLabel("Filter Value")
        for (id, title, w) in [("key", "Key", 190), ("value", "Value", 330)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = CGFloat(w)
            tree.addTableColumn(c)
        }
        tree.outlineTableColumn = tree.tableColumns[0]
        tree.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tree.headerView = nil
        tree.style = .fullWidth
        tree.rowHeight = 20
        tree.indentationPerLevel = 13
        tree.dataSource = self
        tree.delegate = self
        tree.setAccessibilityLabel("Value Tree")
        tree.onCopy = { [weak self] in self.map { s in s.tree.item(atRow: s.tree.selectedRow).flatMap { $0 as? Node }.map { put($0.isContainer ? $0.json : $0.text) } } }
        let m = NSMenu()
        m.delegate = self
        tree.menu = m
        treeScroll.documentView = tree
        text.isEditable = false
        text.isRichText = false
        text.font = codeFont
        text.textContainerInset = NSSize(width: 6, height: 8)
        text.autoresizingMask = [.width]
        text.usesFindBar = true
        text.setAccessibilityLabel("Value Text")
        textScroll.documentView = text
        for s in [treeScroll, textScroll] { s.hasVerticalScroller = true; s.autohidesScrollers = true }
        let area = NSView()
        area.fill(treeScroll)
        area.fill(textScroll)
        let copy = icon("doc.on.doc", "Copy", self, #selector(copyAll))
        let content = NSView()
        content.fill(vstack([bar([mode, search, spacer(), copy], height: 34), line(), area, line(), bar([info, spacer()], height: 24)]))
        search.widthAnchor.constraint(equalToConstant: 170).isActive = true
        panel.contentView = content
        panel.setContentSize(NSSize(width: 560, height: 480))
        panel.center()
        panel.setFrameAutosaveName("viewer")
    }

    func show(_ v: CellValue) {
        let same = v.column == value.column && v.table == value.table && v.text == value.text
        value = v
        panel.title = v.table.isEmpty ? v.column : "\(v.column) – \(v.table)"
        if same, panel.isVisible { return }
        decoded = v.text.flatMap { Decoded($0) }
        kept = nil
        search.stringValue = ""
        for i in 0..<2 { mode.setEnabled(decoded != nil, forSegment: i) }
        let wanted = UserDefaults.standard.integer(forKey: "viewerMode")
        mode.selectedSegment = decoded == nil ? 2 : wanted
        var parts: [String] = []
        if let d = decoded {
            parts.append(d.format == .php ? "PHP serialized" : "JSON")
            if d.root.isContainer { parts.append("\(number(d.root.children.count)) \(d.root.children.count == 1 ? "item" : "items")") }
        }
        if let t = v.text { parts.append(ByteCountFormatter.string(fromByteCount: Int64(t.utf8.count), countStyle: .file)) } else { parts.append("NULL") }
        if decoded?.broken == true { parts.append("A length in this data is wrong, so PHP can't read it") }
        info.stringValue = parts.joined(separator: " · ")
        info.toolTip = info.stringValue
        info.textColor = decoded?.broken == true ? .systemOrange : .secondaryLabelColor
        tree.reloadData()
        expand()
        display()
    }

    /// Opens everything in a small value, only the first level in a big one.
    private func expand() {
        guard let r = decoded?.root else { return }
        if kept != nil || size(r, 200) < 200 { tree.expandItem(nil, expandChildren: true) }
    }
    private func size(_ n: Node, _ limit: Int) -> Int {
        var c = 0
        for x in n.items { c += 1 + (c < limit ? size(x, limit - c) : 0); if c >= limit { break } }
        return c
    }

    @objc private func modeChanged() { UserDefaults.standard.set(mode.selectedSegment, forKey: "viewerMode"); display() }

    private func display() {
        let m = mode.selectedSegment
        treeScroll.isHidden = m != 0
        textScroll.isHidden = m == 0
        guard m != 0 else { return }
        let raw = value.text ?? "NULL"
        text.string = m == 1 ? Decoded.pretty(raw)?.0 ?? raw : raw
        let term = search.stringValue.isEmpty ? value.mark : search.stringValue
        paint(text, json: m == 1, mark: term)
        let first = term.flatMap { $0.isEmpty ? nil : matches(text.string as NSString, $0, limit: 1).first }
        text.scrollRangeToVisible(first ?? NSRange(location: 0, length: 0))
    }

    @objc private func copyAll() { put(mode.selectedSegment == 0 ? decoded?.root.json ?? "" : text.string) }

    func controlTextDidChange(_ n: Notification) {
        let q = search.stringValue
        if q.isEmpty { kept = nil } else {
            var keep: Set<ObjectIdentifier> = []
            func has(_ s: String) -> Bool { s.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            func all(_ n: Node) { keep.insert(ObjectIdentifier(n)); n.items.forEach(all) }
            // A matching key shows all that is under it.
            func visit(_ n: Node) -> Bool {
                if has(n.key) { all(n); return true }
                var found = !n.isContainer && n.nested == nil && has(n.text)
                for c in n.items where visit(c) { found = true }
                if found { keep.insert(ObjectIdentifier(n)) }
                return found
            }
            decoded?.root.items.forEach { _ = visit($0) }
            kept = keep
        }
        tree.reloadData()
        expand()
        display()
    }

    // MARK: Tree

    private func children(_ i: Any?) -> [Node] {
        guard let r = decoded?.root else { return [] }
        let n = (i as? Node)?.items ?? (r.isContainer ? r.items : [r])
        return kept.map { k in n.filter { k.contains(ObjectIdentifier($0)) } } ?? n
    }
    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem i: Any?) -> Int { children(i).count }
    func outlineView(_ o: NSOutlineView, child n: Int, ofItem i: Any?) -> Any { children(i)[n] }
    func outlineView(_ o: NSOutlineView, isItemExpandable i: Any) -> Bool { !((i as? Node)?.items.isEmpty ?? true) }
    func outlineView(_ o: NSOutlineView, viewFor c: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? Node, let c else { return nil }
        let l = o.makeView(withIdentifier: c.identifier, owner: nil) as? NSTableCellView ?? {
            let v = NSTableCellView(), l = label("", size: 12)
            l.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(l)
            NSLayoutConstraint.activate([l.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 2), l.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -4), l.centerYAnchor.constraint(equalTo: v.centerYAnchor)])
            v.textField = l
            v.identifier = c.identifier
            return v
        }()
        guard let f = l.textField else { return l }
        if c.identifier.rawValue == "key" { f.stringValue = n.key; f.textColor = .labelColor; f.toolTip = n.key; return l }
        let count = "\(number(n.items.count)) \(n.items.count == 1 ? "item" : "items")"
        switch n.kind {
        case .list, .map: f.stringValue = count; f.textColor = .tertiaryLabelColor
        case .object: f.stringValue = "\(n.text) · \(count)"; f.textColor = .tertiaryLabelColor
        case .string:
            if let x = n.nested { f.stringValue = "\(x.format.rawValue) in text · \(count)"; f.textColor = .tertiaryLabelColor }
            else { f.stringValue = n.text.isEmpty ? "(empty)" : String(n.text.prefix(500)).replacingOccurrences(of: "\n", with: " "); f.textColor = n.text.isEmpty ? .tertiaryLabelColor : .systemRed }
        case .number: f.stringValue = n.text; f.textColor = .systemBlue
        case .bool: f.stringValue = n.text; f.textColor = .systemPurple
        case .null: f.stringValue = "null"; f.textColor = .systemPurple
        case .reference: f.stringValue = n.text; f.textColor = .tertiaryLabelColor
        }
        f.toolTip = n.isContainer ? nil : String(n.text.prefix(2000))
        return l
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        guard tree.clickedRow >= 0, let n = tree.item(atRow: tree.clickedRow) as? Node else { return }
        if !n.isContainer { m.addItem(Action("Copy Value") { put(n.kind == .null ? "null" : n.text) }) }
        m.addItem(Action("Copy as JSON") { put((n.nested?.root ?? n).json) })
        m.addItem(Action("Copy Key") { put(n.key) })
        m.addItem(Action("Copy Path") { [weak self] in
            var parts: [String] = [], x: Any? = n
            while let k = x as? Node { parts.insert(Int(k.key) != nil ? "[\(k.key)]" : "['\(k.key.replacingOccurrences(of: "'", with: "\\'"))']", at: 0); x = self?.tree.parent(forItem: k) }
            put(parts.joined())
        })
    }
}
