import AppKit

/// What the grid shows and where edits go. All indexes are data columns, without the row number column.
protocol GridSource: AnyObject {
    func gridMenu(_ row: Int, _ col: Int) -> NSMenu?
    func gridEdit(_ row: Int, _ col: Int)
    func gridSort(_ col: Int)
    func gridFocusChanged()
    func gridDelete()
    /// Escape was pressed while not editing.
    func gridEscape()
    /// Return was pressed; true if it was used up, for example to save a new row.
    func gridReturn() -> Bool
    /// Copies the whole value of one cell.
    func gridCopy(_ row: Int, _ col: Int)
    /// Shows the whole value in the viewer.
    func gridView(_ row: Int, _ col: Int)
    func gridHeaderMenu(_ col: Int) -> NSMenu?
    func gridHeaderTip(_ col: Int) -> String?
}

enum EditMove { case none, next, previous }

/// The table of rows. It draws text directly, which keeps scrolling smooth with many columns.
final class Grid: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let table = GridTable()
    let scroll = NSScrollView()
    weak var source: GridSource?
    private(set) var result: ResultSet?
    var firstRowNumber = 1
    /// The row being added, shown after the last one.
    var draft: [Int: NewValue]? { didSet { if (draft == nil) != (oldValue == nil) { table.noteNumberOfRowsChanged() } } }
    private(set) var focusedColumn = 0
    private var editor: CellEditor?
    /// Text to point out, by column name; "" is every column.
    var marks: [String: String] = [:]
    static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

    init() {
        super.init(frame: .zero)
        table.grid = self
        table.dataSource = self
        table.delegate = self
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.gridStyleMask = [.solidVerticalGridLineMask]
        table.gridColor = NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.07) : NSColor(white: 0, alpha: 0.07) }
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 1, height: 0)
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.target = self
        table.doubleAction = #selector(double)
        table.setAccessibilityLabel("Rows")
        let head = GridHeader()
        head.grid = self
        head.frame.size.height = 26
        table.headerView = head
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        fill(scroll)
    }
    required init?(coder: NSCoder) { fatalError() }

    var rowCount: Int { (result?.count ?? 0) + (draft == nil ? 0 : 1) }
    var draftRow: Int? { draft == nil ? nil : result?.count ?? 0 }
    var focusedRow: Int? { table.selectedRow >= 0 && table.selectedRow < rowCount ? table.selectedRow : nil }
    var selectedRows: [Int] { table.selectedRowIndexes.filter { $0 < (result?.count ?? 0) } }
    var isEditing: Bool { editor != nil }

    func show(_ r: ResultSet?, firstRowNumber: Int = 1, keepColumns: Bool = false) {
        endEditing()
        result = r
        self.firstRowNumber = firstRowNumber
        draft = nil
        if !keepColumns || table.tableColumns.dropFirst().map(\.title) != r?.columns.map(\.name) ?? [] { makeColumns() }
        table.reloadData()
    }

    private func makeColumns() {
        while let c = table.tableColumns.last { table.removeTableColumn(c) }
        guard let r = result, !r.columns.isEmpty else { return }
        func add(_ id: Int, _ title: String, _ width: CGFloat) {
            let c = NSTableColumn(identifier: .init(String(id)))
            c.headerCell = GridHeaderCell(textCell: title)
            c.title = title
            c.headerToolTip = id < 0 ? nil : source?.gridHeaderTip(id)
            c.width = width
            c.minWidth = 30
            c.maxWidth = 4000
            table.addTableColumn(c)
        }
        add(-1, "#", CGFloat(max(3, String(firstRowNumber + r.count).count)) * 7.5 + 12)
        let attrs = [NSAttributedString.Key.font: Self.font], bold = [NSAttributedString.Key.font: NSFont.systemFont(ofSize: 11, weight: .medium)]
        for (i, c) in r.columns.enumerated() {
            var w = (c.name as NSString).size(withAttributes: bold).width + 34
            for row in 0..<min(r.count, 40) {
                if let t = r.preview(row, i)?.prefix(60) { w = max(w, (String(t) as NSString).size(withAttributes: attrs).width + 18) }
            }
            add(i, c.name, min(max(w, 50), 320))
        }
        if focusedColumn >= r.columns.count { focusedColumn = 0 }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY))
    }

    func showSort(_ name: String?, ascending: Bool) {
        for c in table.tableColumns {
            let on = c.title == name && c.identifier.rawValue != "-1"
            table.setIndicatorImage(on ? NSImage(named: ascending ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator") : nil, in: c)
        }
    }

    // MARK: Cells

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ t: NSTableView, viewFor c: NSTableColumn?, row: Int) -> NSView? {
        guard let c, let i = Int(c.identifier.rawValue) else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = t.makeView(withIdentifier: id, owner: nil) as? GridCell ?? { let v = GridCell(); v.identifier = id; return v }()
        set(cell, row, i)
        return cell
    }

    private func set(_ cell: GridCell, _ row: Int, _ col: Int) {
        var text = "", dim = false, data = false, mark: String?
        if col < 0 {
            text = row == draftRow ? "+" : String(firstRowNumber + row)
            dim = true
        } else if row == draftRow {
            switch draft?[col] {
            case .text(let s): text = s.replacingOccurrences(of: "\n", with: " ")
            case .null: text = "NULL"; dim = true
            default: text = "default"; dim = true
            }
        } else if let r = result, row < r.count {
            if let s = r.preview(row, col) { text = s; data = Decoded.looksLike(s); if !marks.isEmpty { mark = marks[r.columns[col].name] ?? marks[""] } } else { text = "NULL"; dim = true }
        }
        cell.set(text, dim: dim, data: data, mark: mark, focused: col >= 0 && row == table.selectedRow && col == focusedColumn && table.selectedRowIndexes.count == 1)
    }

    func refresh(row: Int) {
        guard row >= 0, row < table.numberOfRows else { return }
        table.enumerateAvailableRowViews { v, r in
            guard r == row else { return }
            for (n, c) in self.table.tableColumns.enumerated() {
                if let cell = v.view(atColumn: n) as? GridCell, let i = Int(c.identifier.rawValue) { self.set(cell, r, i) }
            }
        }
    }

    private func refreshFocus() {
        table.enumerateAvailableRowViews { _, r in self.refresh(row: r) }
    }

    func focus(_ row: Int, _ col: Int) {
        guard let n = result?.columns.count, n > 0, row >= 0, row < rowCount else { return }
        focusedColumn = min(max(col, 0), n - 1)
        if table.selectedRowIndexes != [row] { table.selectRowIndexes([row], byExtendingSelection: false) } else { refreshFocus(); source?.gridFocusChanged() }
        table.scrollRowToVisible(row)
        table.scrollColumnToVisible(focusedColumn + 1)
    }

    func tableViewSelectionDidChange(_ n: Notification) {
        refreshFocus()
        source?.gridFocusChanged()
    }

    func tableView(_ t: NSTableView, didClick c: NSTableColumn) {
        if let i = Int(c.identifier.rawValue), i >= 0 { source?.gridSort(i) }
    }

    fileprivate func clicked(_ event: NSEvent) {
        let p = table.convert(event.locationInWindow, from: nil)
        let c = table.column(at: p)
        if c > 0 { focusedColumn = c - 1 }
    }

    /// The cell whose JSON/PHP sign is at this point.
    fileprivate func badge(at p: NSPoint) -> (Int, Int)? {
        let r = table.row(at: p), c = table.column(at: p)
        guard r >= 0, c > 0, let cell = table.view(atColumn: c, row: r, makeIfNecessary: false) as? GridCell, cell.data, p.x > table.frameOfCell(atColumn: c, row: r).maxX - GridCell.badgeWidth else { return nil }
        return (r, c - 1)
    }

    @objc private func double() {
        guard table.clickedRow >= 0, table.clickedColumn > 0 else { return }
        if let e = NSApp.currentEvent, badge(at: table.convert(e.locationInWindow, from: nil)) != nil { return }
        source?.gridEdit(table.clickedRow, table.clickedColumn - 1)
    }

    // MARK: Editing

    /// Opens the editor over a cell. `done` gets nil if the user pressed Escape.
    func edit(_ row: Int, _ col: Int, text: String, error: String? = nil, selectAll: Bool = true, done: @escaping (String?, EditMove) -> Void) {
        endEditing()
        guard row < rowCount, col + 1 < table.numberOfColumns else { return }
        focus(row, col)
        var f = table.frameOfCell(atColumn: col + 1, row: row)
        let lines = text.contains("\n") || text.count > 120
        f.size.width = max(f.width, lines ? 380 : 140)
        if lines { f.size.height = 132 }
        // Keep a tall editor inside the visible part near the bottom.
        let bottom = max(table.bounds.maxY, table.visibleRect.maxY)
        if f.maxY > bottom { f.origin.y = max(0, bottom - f.height) }
        let e = CellEditor(frame: f, text: text) { [weak self] text, move in
            guard let self else { return }
            let hadFocus = self.editor?.hasFocus ?? false
            let old = self.editor
            self.editor = nil
            old?.removeFromSuperview()
            if hadFocus { self.window?.makeFirstResponder(self.table) }
            done(text, move)
        }
        editor = e
        table.addSubview(e)
        window?.makeFirstResponder(e.text)
        if selectAll { e.text.selectAll(nil) } else { e.text.setSelectedRange(NSRange(location: (text as NSString).length, length: 0)) }
        if let error { e.show(error) }
    }

    /// Saves what is being typed, as if the user had clicked elsewhere.
    func endEditing() { editor?.end(.none) }

    /// The cell after or before this one, for Tab.
    func neighbour(_ row: Int, _ col: Int, _ move: EditMove) -> (Int, Int)? {
        guard let n = result?.columns.count, n > 0 else { return nil }
        let i = row * n + col + (move == .next ? 1 : -1)
        return move == .none || i < 0 || i >= rowCount * n ? nil : (i / n, i % n)
    }

    // MARK: Copy

    func tsv(header: Bool) -> String {
        guard let r = result else { return "" }
        func clean(_ s: String) -> String { s.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
        var lines = header ? [r.columns.map { clean($0.name) }.joined(separator: "\t")] : []
        for row in selectedRows { lines.append(r.columns.indices.map { clean(r.text(row, $0) ?? "NULL") }.joined(separator: "\t")) }
        return lines.joined(separator: "\n")
    }
}

final class GridTable: NSTableView {
    weak var grid: Grid?

    override func mouseDown(with event: NSEvent) {
        grid?.clicked(event)
        super.mouseDown(with: event)
        if event.clickCount == 1, let (r, c) = grid?.badge(at: convert(event.locationInWindow, from: nil)) { grid?.source?.gridView(r, c) }
        grid.map { if $0.focusedRow != nil, !$0.isEditing { $0.table.enumerateAvailableRowViews { _, r in self.grid?.refresh(row: r) }; $0.source?.gridFocusChanged() } }
    }

    override func keyDown(with event: NSEvent) {
        guard let grid, let row = grid.focusedRow, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 123: grid.focus(row, grid.focusedColumn - 1)
        case 124: grid.focus(row, grid.focusedColumn + 1)
        case 36, 76: if grid.source?.gridReturn() != true { grid.source?.gridEdit(row, grid.focusedColumn) }
        case 120: grid.source?.gridEdit(row, grid.focusedColumn)
        case 48: if let n = grid.neighbour(row, grid.focusedColumn, event.modifierFlags.contains(.shift) ? .previous : .next) { grid.focus(n.0, n.1) }
        case 51, 117: grid.source?.gridDelete()
        case 49: grid.source?.gridView(row, grid.focusedColumn)
        case 53: grid.source?.gridEscape()
        default: super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let p = convert(event.locationInWindow, from: nil), r = row(at: p), c = column(at: p)
        guard let grid, r >= 0, c > 0 else { return nil }
        grid.endEditing()
        if !selectedRowIndexes.contains(r) { grid.focus(r, c - 1) } else { grid.clicked(event); grid.refresh(row: r) }
        return grid.source?.gridMenu(r, c - 1)
    }

    @objc func copy(_ sender: Any?) {
        guard let grid, let row = grid.focusedRow else { return NSSound.beep() }
        if selectedRowIndexes.count > 1 { put(grid.tsv(header: false)) } else if row != grid.draftRow { grid.source?.gridCopy(row, grid.focusedColumn) }
    }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(copy(_:)) ? selectedRow >= 0 : super.validateUserInterfaceItem(item)
    }
}

final class GridCell: NSView {
    static let badgeWidth: CGFloat = 24
    private var text = "", dim = false, focused = false, mark: String?
    /// JSON or PHP serialized; shown as a small sign that opens the viewer.
    private(set) var data = false
    override var isFlipped: Bool { true }

    func set(_ text: String, dim: Bool, data: Bool, mark: String?, focused: Bool) {
        if text == self.text && dim == self.dim && data == self.data && mark == self.mark && focused == self.focused { return }
        self.text = text; self.dim = dim; self.data = data; self.mark = mark; self.focused = focused
        toolTip = data ? "Press Space to view this value" : nil
        needsDisplay = true
    }

    private var emphasized: Bool { (superview as? NSTableRowView).map { $0.isSelected && $0.isEmphasized } ?? false }

    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor = emphasized ? (dim ? .alternateSelectedControlTextColor.withAlphaComponent(0.65) : .alternateSelectedControlTextColor) : (dim ? .tertiaryLabelColor : .labelColor)
        let area = NSRect(x: 8, y: 4, width: bounds.width - 14 - (data ? Self.badgeWidth - 6 : 0), height: 17)
        let attributes: [NSAttributedString.Key: Any] = [.font: Grid.font, .foregroundColor: color, .paragraphStyle: Self.style]
        if let mark, case let found = matches(text as NSString, mark, limit: 20), let first = found.first {
            let s = NSMutableAttributedString(string: text, attributes: attributes)
            for r in found { s.addAttribute(.backgroundColor, value: markColor, range: r) }
            // Skip the start if the match would be out of sight.
            let end = NSRange(location: 0, length: first.location + first.length)
            if first.location > 12, s.attributedSubstring(from: end).size().width > area.width - 12 {
                let cut = (text as NSString).rangeOfComposedCharacterSequence(at: first.location - 8).location
                s.replaceCharacters(in: NSRange(location: 0, length: cut), with: "…")
            }
            s.draw(with: area, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        } else {
            (text as NSString).draw(with: area, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
        }
        if data {
            ("{ }" as NSString).draw(at: NSPoint(x: bounds.width - Self.badgeWidth + 3, y: 5), withAttributes: [.font: Self.badgeFont, .foregroundColor: emphasized ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.8) : .controlAccentColor])
        }
        if focused {
            let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 3, yRadius: 3)
            p.lineWidth = 1
            (emphasized ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.8) : .controlAccentColor).setStroke()
            p.stroke()
        }
    }
    private static let badgeFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .medium)
    private static let style: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { text }
}

final class GridHeader: NSTableHeaderView {
    weak var grid: Grid?
    override func menu(for e: NSEvent) -> NSMenu? {
        let c = column(at: convert(e.locationInWindow, from: nil))
        return c > 0 ? grid?.source?.gridHeaderMenu(c - 1) : nil
    }
}

/// A quiet title, lined up with the text of the cells.
final class GridHeaderCell: NSTableHeaderCell {
    override func drawInterior(withFrame f: NSRect, in v: NSView) {
        let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: { let p = NSMutableParagraphStyle(); p.lineBreakMode = .byTruncatingTail; return p }()]
        let h = (stringValue as NSString).size(withAttributes: a).height
        (stringValue as NSString).draw(with: NSRect(x: f.minX + 8, y: f.midY - h / 2, width: max(0, f.width - 24), height: h), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: a)
    }
}

/// The text box over a cell. It reports once: on Return, Tab, Escape, or when it loses focus.
final class CellEditor: NSScrollView, NSTextViewDelegate {
    let text = NSTextView()
    private var done: ((String?, EditMove) -> Void)?
    private var popover: NSPopover?

    init(frame: NSRect, text value: String, done: @escaping (String?, EditMove) -> Void) {
        self.done = done
        super.init(frame: frame)
        borderType = .noBorder
        wantsLayer = true
        layer?.borderWidth = 1.5
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        layer?.cornerRadius = 3
        hasVerticalScroller = frame.height > 40
        plain(text)
        text.font = Grid.font
        text.string = value
        text.delegate = self
        text.textContainerInset = NSSize(width: 3, height: 4)
        text.minSize = NSSize(width: 0, height: frame.height)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.frame = NSRect(origin: .zero, size: frame.size)
        if frame.height < 40 {
            // One line that scrolls sideways.
            text.isHorizontallyResizable = true
            text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            text.textContainer?.widthTracksTextView = false
            text.textContainer?.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        text.setAccessibilityLabel("Cell editor")
        documentView = text
    }
    required init?(coder: NSCoder) { fatalError() }

    var hasFocus: Bool { window?.firstResponder === text }

    func end(_ move: EditMove, cancel: Bool = false) {
        guard let d = done else { return }
        done = nil
        popover?.close()
        d(cancel ? nil : text.string, move)
    }

    func show(_ error: String) {
        layer?.borderColor = NSColor.systemRed.cgColor
        let l = NSTextField(wrappingLabelWithString: error)
        l.preferredMaxLayoutWidth = 320
        l.isSelectable = false
        let v = NSView()
        v.fill(l, top: 10, left: 12, bottom: 10, right: 12)
        let c = NSViewController()
        c.view = v
        let p = NSPopover()
        p.contentViewController = c
        p.behavior = .applicationDefined
        p.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        popover = p
    }

    func textDidEndEditing(_ n: Notification) { end(.none) }
    func textDidChange(_ n: Notification) { popover?.close() }
    func textView(_ v: NSTextView, doCommandBy s: Selector) -> Bool {
        switch s {
        case #selector(insertNewline(_:)): end(.none)
        case #selector(insertTab(_:)): end(.next)
        case #selector(insertBacktab(_:)): end(.previous)
        case #selector(cancelOperation(_:)): end(.none, cancel: true)
        default: return false // Option-Return adds a line
        }
        return true
    }
}

/// Turns off everything that changes what the user types.
func plain(_ t: NSTextView) {
    t.isRichText = false
    t.allowsUndo = true
    t.importsGraphics = false
    t.isAutomaticQuoteSubstitutionEnabled = false
    t.isAutomaticDashSubstitutionEnabled = false
    t.isAutomaticTextReplacementEnabled = false
    t.isAutomaticSpellingCorrectionEnabled = false
    t.isContinuousSpellCheckingEnabled = false
    t.isGrammarCheckingEnabled = false
    t.isAutomaticLinkDetectionEnabled = false
    t.isAutomaticDataDetectionEnabled = false
    t.smartInsertDeleteEnabled = false
    if #available(macOS 15, *) { t.writingToolsBehavior = .none }
}
