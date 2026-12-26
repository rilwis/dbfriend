import AppKit

/// What the user asked for: the search field, plus conditions below it.
struct RowQuery: Equatable {
    var search: Filter?
    var filters: [Filter] = []
    var any = false
    var isEmpty: Bool { search == nil && filters.isEmpty }
    /// Text to point out, by column; "" is every column.
    var marks: [String: String] {
        var m: [String: String] = [:]
        for f in filters + (search.map { [$0] } ?? []) { if let t = f.mark { m[f.column] = t } }
        return m
    }
}

/// Always above the rows: a search field that filters while typing, and any number of conditions.
final class FilterBar: NSView, NSSearchFieldDelegate {
    private let scope = FlatPopup()
    private let search = NSSearchField()
    private let hint = label("")
    private let stack = NSStackView()
    private lazy var addButton = icon("line.3.horizontal.decrease", "Add Condition (⌥⌘F)", self, #selector(addCondition))
    private let apply: (RowQuery) -> Void
    private let leave: () -> Void
    private var timer: Timer?
    private var applied = RowQuery()
    private(set) var any = false
    /// Reads values in use in a column, to choose from.
    var sample: ((String, @escaping ([String]) -> Void) -> Void)?
    /// False for a big table: then only Return starts a search.
    var isLive = true
    var columns: [ColumnInfo] = [] { didSet { if columns.map(\.name) != oldValue.map(\.name) { columnsChanged() } } }
    /// Conditions not used by this column list keep their text, so nothing typed is lost.
    fileprivate var rows: [FilterRow] { stack.arrangedSubviews.compactMap { $0 as? FilterRow } }

    init(recents: String, apply: @escaping (RowQuery) -> Void, leave: @escaping () -> Void) {
        self.apply = apply
        self.leave = leave
        super.init(frame: .zero)
        search.placeholderString = "Search"
        search.controlSize = .regular
        search.font = .systemFont(ofSize: 12)
        search.sendsWholeSearchString = true
        search.delegate = self
        search.target = self
        search.action = #selector(searched)
        search.recentsAutosaveName = recents
        search.maximumRecents = 15
        search.setAccessibilityLabel("Search Rows")
        search.setContentHuggingPriority(.init(1), for: .horizontal)
        let m = NSMenu()
        for (t, tag) in [("Recent Searches", NSSearchField.recentsTitleMenuItemTag), ("", NSSearchField.recentsMenuItemTag), ("No Recent Searches", NSSearchField.noRecentsMenuItemTag), ("Clear Recent Searches", NSSearchField.clearRecentsMenuItemTag)] {
            let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            i.tag = tag
            m.addItem(i)
        }
        search.searchMenuTemplate = m
        scope.toolTip = "Where to search"
        scope.setAccessibilityLabel("Search In")
        scope.target = self
        scope.action = #selector(scopeChanged)
        scope.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
        hint.setContentHuggingPriority(.required, for: .horizontal)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 8, right: 10)
        stack.isHidden = true
        let head = bar([scope, search, hint, addButton], height: 36)
        head.spacing = 6
        head.edgeInsets.left = 10
        fill(vstack([head, stack, line()] as [NSView]))
        setContentHuggingPriority(.required, for: .vertical)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func columnsChanged() {
        let old = scopeColumn
        let m = NSMenu()
        for (i, n) in ([""] + columns.map(\.name)).enumerated() {
            if i == 1 { m.addItem(.separator()) }
            let item = NSMenuItem(title: n.isEmpty ? "All columns" : n, action: nil, keyEquivalent: "")
            item.representedObject = n
            m.addItem(item)
        }
        scope.menu = m
        setScope(old)
        rows.forEach { $0.columnsChanged() }
    }
    private var scopeColumn: String { scope.selectedItem?.representedObject as? String ?? "" }
    private func setScope(_ n: String) {
        scope.selectItem(at: max(0, scope.menu?.items.firstIndex { $0.representedObject as? String == n } ?? 0))
        search.placeholderString = n.isEmpty ? "Search all columns, or type a condition like \(columns.first?.name ?? "id") = 5" : "Search in \(n)"
    }

    // MARK: From outside

    func focusLast() { rows.last?.focus() }
    func focus() { window?.makeFirstResponder(search) }
    func searchIn(_ column: String) { setScope(column); changed(now: true); focus() }

    @objc func addCondition() { add(Filter(column: rows.last?.filter.column ?? scopeColumn, op: "")); rows.last?.focus() }

    /// Adds a condition. An empty operator picks the usual one for the column.
    func add(_ f: Filter, now: Bool = false) {
        var f = f
        if f.column.isEmpty, f.op != Filter.custom { f.column = columns.first?.name ?? "" }
        if f.op.isEmpty { f.op = usual(f.column) }
        let r = FilterRow(f, self)
        stack.addArrangedSubview(r)
        r.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
        rowsChanged()
        if now { changed(now: true) }
    }
    func usual(_ column: String) -> String {
        let t = columns.first { $0.name == column }?.type.lowercased() ?? ""
        return ["char", "text", "json", "blob"].contains(where: t.contains) ? "contains" : "="
    }

    func clear() {
        search.stringValue = ""
        rows.forEach { $0.removeFromSuperview() }
        rowsChanged()
        changed(now: true)
    }

    /// Shows an error from MySQL about what was typed.
    func show(_ error: String?) {
        guard let error else { return showHint() }
        hint.stringValue = error.count > 60 ? "MySQL can't use this filter" : error
        hint.toolTip = error
        hint.textColor = .systemRed
    }

    // MARK: Changes

    private var query: RowQuery {
        var q = RowQuery(filters: rows.filter(\.isOn).map(\.filter).filter { $0.isComplete && !($0.op == Filter.custom && $0.value.isEmpty) }, any: any)
        let t = search.stringValue
        if t.trimmingCharacters(in: .whitespaces).isEmpty { return q }
        if !scopeColumn.isEmpty { q.search = Filter(column: scopeColumn, op: "contains", value: t); return q }
        switch Filter.typed(t, columns) {
        case .text: q.search = Filter(op: "contains", value: t)
        case .condition(let f): q.search = f
        case .unfinished: q.search = applied.search
        }
        return q
    }

    /// Runs the query, right away or once the user stops typing.
    fileprivate func changed(now: Bool, again: Bool = false) {
        timer?.invalidate()
        let q = query
        showHint()
        guard q != applied || again else { return }
        // Going back to all rows is always cheap.
        if !now && !isLive && !q.isEmpty { return }
        let go = { [weak self] in self?.applied = q; self?.showHint(); self?.apply(q) }
        if now { go() } else { timer = .scheduledTimer(withTimeInterval: 0.25, repeats: false) { _ in go() } }
    }

    private func showHint() {
        hint.textColor = .secondaryLabelColor
        hint.toolTip = nil
        let q = query
        if !isLive, q != applied, !q.isEmpty { hint.stringValue = "Press Return to search" }
        else if scopeColumn.isEmpty, case .condition(let f) = Filter.typed(search.stringValue, columns) { hint.stringValue = "\(f.column) \(f.op) \(f.takesValue ? "“\(f.value.prefix(30))”" : "")" }
        else { hint.stringValue = "" }
        addButton.contentTintColor = rows.isEmpty ? .secondaryLabelColor : .controlAccentColor
    }

    fileprivate func rowsChanged() {
        stack.isHidden = rows.isEmpty
        for (i, r) in rows.enumerated() { r.showJoin(first: i == 0, any: any) }
        showHint()
    }
    fileprivate func setAny(_ on: Bool) { any = on; rowsChanged(); changed(now: true) }
    fileprivate func remove(_ r: FilterRow) {
        r.removeFromSuperview()
        rowsChanged()
        changed(now: true)
        if let last = rows.last { last.focus() } else { focus() }
    }

    @objc private func scopeChanged() { setScope(scopeColumn); changed(now: true); focus() }
    @objc private func searched() { remember(); changed(now: true, again: !search.stringValue.isEmpty) }
    private func remember() {
        let t = search.stringValue.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { search.recentSearches = [t] + search.recentSearches.filter { $0 != t } }
    }

    func controlTextDidChange(_ n: Notification) { changed(now: false) }
    func controlTextDidEndEditing(_ n: Notification) { remember() }
    func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
        switch s {
        case #selector(moveDown(_:)): remember(); changed(now: true); leave()
        case #selector(cancelOperation(_:)): if search.stringValue.isEmpty { leave() } else { search.stringValue = ""; changed(now: true) }
        default: return false
        }
        return true
    }
}

/// A popup on a soft background, without the heavy button look.
final class FlatPopup: NSPopUpButton {
    init(size: CGFloat = 11.5, weight: NSFont.Weight = .regular) {
        super.init(frame: .zero, pullsDown: false)
        isBordered = false
        controlSize = .small
        font = .systemFont(ofSize: size, weight: weight)
        (cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        heightAnchor.constraint(equalToConstant: 22).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ r: NSRect) {
        NSColor.labelColor.withAlphaComponent(isEnabled ? 0.07 : 0.03).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        super.draw(r)
    }
}

/// A combo box on the same soft background.
final class FlatField: NSView {
    init(_ v: NSComboBox) {
        super.init(frame: .zero)
        v.isBordered = false
        v.isBezeled = false
        v.drawsBackground = false
        v.focusRingType = .none
        v.translatesAutoresizingMaskIntoConstraints = false
        addSubview(v)
        NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4), v.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2), v.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 22)])
        setContentHuggingPriority(.init(1), for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ r: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.07).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}

/// One condition: on or off, column, operator, value.
final class FilterRow: NSStackView, NSComboBoxDelegate {
    private let on = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let join = FlatPopup()
    private let column = FlatPopup()
    private let op = FlatPopup()
    let value = NSComboBox()
    private lazy var box = FlatField(value)
    private unowned let owner: FilterBar
    private var sampled: String?

    init(_ f: Filter, _ owner: FilterBar) {
        self.owner = owner
        super.init(frame: .zero)
        spacing = 6
        for p in [join, column, op] { p.target = self }
        on.state = .on
        on.controlSize = .small
        on.target = self
        on.action = #selector(changed)
        on.toolTip = "Use this condition"
        on.setAccessibilityLabel("Use Condition")
        for t in ["and", "or", "where"] { join.addItem(withTitle: t) }
        join.action = #selector(joinChanged)
        join.setAccessibilityLabel("Match")
        column.action = #selector(columnChanged)
        column.setAccessibilityLabel("Column")
        op.action = #selector(opChanged)
        op.setAccessibilityLabel("Operator")
        value.controlSize = .small
        value.font = .systemFont(ofSize: 12)
        value.stringValue = f.value
        value.isButtonBordered = false
        value.numberOfVisibleItems = 14
        value.delegate = self
        value.setAccessibilityLabel("Value")
        value.setContentHuggingPriority(.init(1), for: .horizontal)
        value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [on, join.width(62), column.width(150), op.width(124), box, icon("plus", "Add Condition", self, #selector(more)), icon("minus", "Remove Condition", self, #selector(less))] as [NSView] { addArrangedSubview(v) }
        showColumns(f.op == Filter.custom ? Filter.custom : f.column)
        showOperators(f.op)
        show()
    }
    required init?(coder: NSCoder) { fatalError() }

    private var isCustom: Bool { column.indexOfSelectedItem == column.numberOfItems - 1 }
    var isOn: Bool { on.state == .on }
    var filter: Filter { isCustom ? Filter(op: Filter.custom, value: value.stringValue) : Filter(column: column.titleOfSelectedItem ?? "", op: op.titleOfSelectedItem ?? "=", value: value.stringValue) }

    func focus() { window?.makeFirstResponder(value) }
    func showJoin(first: Bool, any: Bool) { join.isEnabled = !first; join.item(at: 2)?.isHidden = !first; join.selectItem(at: first ? 2 : any ? 1 : 0) }
    func columnsChanged() { showColumns(isCustom ? Filter.custom : column.titleOfSelectedItem ?? "") }

    private func showColumns(_ selected: String) {
        let m = NSMenu()
        for c in owner.columns { m.addItem(NSMenuItem(title: c.name, action: nil, keyEquivalent: "")) }
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Custom SQL", action: nil, keyEquivalent: ""))
        column.menu = m
        column.selectItem(at: selected == Filter.custom ? m.items.count - 1 : max(0, owner.columns.firstIndex { $0.name == selected } ?? 0))
    }
    private func showOperators(_ selected: String) {
        let m = NSMenu()
        for o in Filter.operators { m.addItem(NSMenuItem(title: o, action: nil, keyEquivalent: "")) }
        op.menu = m
        op.selectItem(at: Filter.operators.firstIndex(of: selected) ?? 0)
    }

    private func show() {
        let f = filter
        op.isHidden = isCustom
        value.isEnabled = f.takesValue
        box.alphaValue = f.takesValue ? 1 : 0
        value.placeholderString = isCustom ? "For example: post_date > NOW() - INTERVAL 7 DAY" : f.op == "in list" ? "Values separated by commas" : f.op == "between" ? "1 and 10" : "Value"
        value.completes = f.op == "=" || f.op == "≠"
        if sampled != f.column { loadValues(f.column) }
    }

    private func loadValues(_ c: String) {
        sampled = c
        value.removeAllItems()
        guard !c.isEmpty, let info = owner.columns.first(where: { $0.name == c }) else { return }
        if let choices = info.choices { return value.addItems(withObjectValues: choices) }
        if SQL.isLong(type: info.type) { return }
        owner.sample?(c) { [weak self] v in
            guard let self, self.sampled == c else { return }
            self.value.removeAllItems()
            self.value.addItems(withObjectValues: v)
        }
    }

    @objc private func columnChanged() {
        if !isCustom, value.stringValue.isEmpty { showOperators(owner.usual(column.titleOfSelectedItem ?? "")) }
        show()
        changed()
        focus()
    }
    @objc private func opChanged() { show(); changed(); if filter.takesValue { focus() } }
    @objc private func joinChanged() { owner.setAny(join.indexOfSelectedItem == 1) }
    @objc private func changed() {
        // A condition without a value waits for one.
        if !(value.stringValue.isEmpty && filter.takesValue && isOn && value.isEnabled) || !isOn { owner.changed(now: true) }
    }
    @objc private func more() { owner.addCondition() }
    @objc private func less() { owner.remove(self) }

    /// "contains" can follow the typing. The others would show nothing until the value is complete.
    func controlTextDidChange(_ n: Notification) {
        if value.stringValue.isEmpty || ["contains", "starts with", "ends with", "doesn't contain"].contains(filter.op) { owner.changed(now: false) }
    }
    func controlTextDidEndEditing(_ n: Notification) { changed() }
    func comboBoxSelectionDidChange(_ n: Notification) {
        // The text follows the selection a moment later.
        DispatchQueue.main.async { [weak self] in self.map { $0.owner.changed(now: true) } }
    }
    func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
        switch s {
        case #selector(insertNewline(_:)): value.validateEditing(); owner.changed(now: true, again: true)
        case #selector(cancelOperation(_:)): owner.remove(self)
        default: return false
        }
        return true
    }
}
