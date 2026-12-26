import AppKit

/// Rows, structure and SQL of one table or view.
final class TableTab: Tab, GridSource {
    let ref: TableRef
    let isView: Bool
    override var symbol: String { isView ? "eye" : "tablecells" }

    private(set) lazy var session = Session(main.login)
    private(set) var shape: TableShape?
    private var query = RowQuery()
    private var sort: (column: String, ascending: Bool)?
    private var page = 0
    private var hasMore = false
    private var total: String?
    private var generation = 0
    private var reshape = false
    private var running = false
    private var stopped = false
    private var savingDraft = false
    /// Keys changed by edits that are still being saved.
    private var pendingKeys: [Int: RowKey] = [:]

    private struct Change { var key: RowKey; var column: ColumnInfo; var value: Bytes?; var meta: Column }
    private var undos: [Change] = []
    private var redos: [Change] = []

    private let grid = Grid()
    private let mode = NSSegmentedControl(labels: ["Data", "Structure", "SQL"], trackingMode: .selectOne, target: nil, action: nil)
    private let status = label("")
    private let pageLabel = label("")
    private let spinner = NSProgressIndicator()
    private lazy var filterBar = FilterBar(recents: "search.\(ref.db).\(ref.name)", apply: { [weak self] in self?.apply($0) }, leave: { [weak self] in self?.enterRows() })
    private lazy var clearButton = NSButton(title: "Clear Filter", target: self, action: #selector(clearFilter(_:)))
    private lazy var nothing: NSStackView = { let s = NSStackView(views: [label("No rows match", size: 13, color: .secondaryLabelColor), clearButton]); s.orientation = .vertical; s.spacing = 10; return s }()
    private lazy var structure = StructurePane(self)
    private let ddl = CodeView(editable: false)
    private var pager: [NSView] = []
    private var dataButtons: [NSButton] = []
    private lazy var previous = icon("chevron.left", "Previous Page", self, #selector(previousPage))
    private lazy var next = icon("chevron.right", "Next Page", self, #selector(nextPage))
    private lazy var stopButton = icon("stop.fill", "Stop", self, #selector(stop(_:)))

    init(_ main: MainWindow, _ ref: TableRef, isView: Bool) {
        self.ref = ref
        self.isView = isView
        super.init(main, name: ref.name)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        grid.source = self
        mode.selectedSegment = 0
        mode.target = self
        mode.action = #selector(modeChanged)
        mode.controlSize = .small
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        stopButton.isHidden = true
        dataButtons = [icon("plus", "Add Row", self, #selector(addRow(_:))), icon("minus", "Delete Rows", self, #selector(deleteRows(_:)))]
        pager = [previous, pageLabel, next]
        pageLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let area = NSView()
        for v: NSView in [grid, structure, ddl] as [NSView] { area.fill(v) }
        nothing.translatesAutoresizingMaskIntoConstraints = false
        nothing.isHidden = true
        clearButton.controlSize = .small
        area.addSubview(nothing)
        NSLayoutConstraint.activate([nothing.centerXAnchor.constraint(equalTo: area.centerXAnchor), nothing.centerYAnchor.constraint(equalTo: area.centerYAnchor)])
        filterBar.sample = { [weak self] c, done in
            guard let self else { return }
            let ref = self.ref
            self.session.run({ try $0.sample(ref, c) }) { if case .success(let v) = $0 { done(v) } }
        }
        var items: [NSView] = [mode]
        items += dataButtons as [NSView]
        items += [spacer(), spinner, stopButton, status] as [NSView]
        items += pager
        let footer = bar(items, height: 28)
        view = NSView()
        view.fill(vstack([filterBar, area, line(), footer] as [NSView]))
        structure.isHidden = true
        ddl.isHidden = true
        load()
    }

    override func focusContent() { view.window?.makeFirstResponder(mode.selectedSegment == 0 ? grid.table : nil) }
    override func close() {
        commit()
        if running { session.cancel() }
        session.close()
    }

    @objc private func modeChanged() {
        commit()
        let m = mode.selectedSegment
        grid.isHidden = m != 0
        structure.isHidden = m != 1
        ddl.isHidden = m != 2
        for v in dataButtons as [NSView] + pager { v.isHidden = m != 0 }
        filterBar.isHidden = m != 0
        if m != 0 { nothing.isHidden = true } else { showNothing() }
        if m != 0 { isPreview = false }
        if m == 2 { loadDDL() }
        showStatus()
        main.detailsChanged()
    }

    func showStructure() { loadViewIfNeeded(); mode.selectedSegment = 1; modeChanged() }

    private func loadDDL() {
        let ref = ref, isView = isView
        session.run({ try $0.createStatement(ref.db, ref.name, view: isView) }) { [weak self] r in
            switch r {
            case .success(let s): self?.ddl.string = s + ";"
            case .failure(let e): self?.ddl.string = "-- " + e.localizedDescription
            }
        }
    }

    // MARK: Loading

    override func refresh() {
        reshape = true
        load(keepPosition: true)
        if mode.selectedSegment == 2 { loadDDL() }
    }

    func load(keepPosition: Bool = false) {
        grid.endEditing()
        if let d = grid.draft, !d.isEmpty { return saveDraft { [weak self] in self?.load(keepPosition: keepPosition) } }
        if running { session.cancel() }
        generation += 1
        let g = generation, ref = ref, known = reshape ? nil : shape, query = query, sort = sort, page = page
        running = true
        stopped = false
        total = nil
        spinner.startAnimation(nil)
        // Only offer Stop when there is something to wait for.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if let self, self.running, self.generation == g { self.stopButton.isHidden = false }
        }
        let started = Date()
        session.run({ c -> (TableShape, ResultSet) in
            let shape = try known ?? c.shape(ref.db, ref.name)
            let q = PageRequest(table: ref, shape: shape, filters: query.filters, any: query.any, search: query.search, sort: sort, page: page)
            // A Stop aimed at the page before this one can land here, so try again once.
            do { return (shape, try c.rows(q.sql)) } catch let e as DBError where e.code == 1317 {
                let again = DispatchQueue.main.sync { [weak self] in self.map { !$0.stopped && $0.generation == g } ?? false }
                guard again else { throw e }
                return (shape, try c.rows(q.sql))
            }
        }) { [weak self] r in
            guard let self, self.generation == g else { return }
            self.running = false
            self.spinner.stopAnimation(nil)
            self.stopButton.isHidden = true
            switch r {
            case .failure(let e):
                self.status.stringValue = self.stopped ? "Stopped" : e.localizedDescription
                self.status.toolTip = e.localizedDescription
                // MySQL refused what is in the filter: say so next to it, where the user is typing.
                if !self.stopped, !query.isEmpty, (e as? DBError)?.code ?? 0 > 0 { self.status.stringValue = ""; self.filterBar.show(e.localizedDescription); break }
                if !self.stopped { alert(e, self.view.window, title: "Can't load \(ref.name)") }
            case .success(let (shape, set)):
                self.shape = shape
                self.reshape = false
                self.hasMore = set.count > PageRequest.size
                set.removeLast(from: PageRequest.size)
                let row = self.grid.focusedRow, col = self.grid.focusedColumn
                self.pendingKeys = [:]
                self.grid.marks = query.marks
                let loaded = self.grid.result != nil
                self.grid.show(set, firstRowNumber: page * PageRequest.size + 1, keepColumns: loaded)
                self.grid.showSort(sort?.column, ascending: sort?.ascending ?? true)
                if keepPosition, let row, set.count > 0 { self.grid.focus(min(row, set.count - 1), col) }
                else if !keepPosition, set.count > 0 { self.grid.table.scrollRowToVisible(0) }
                self.filterBar.isLive = (self.main.tableInfo(ref)?.rows ?? 0) < 300_000
                self.filterBar.columns = shape.columns
                self.showNothing()
                self.structure.show(shape)
                self.elapsed = Int(Date().timeIntervalSince(started) * 1000)
                self.count(g)
                self.main.detailsChanged()
            }
            self.showStatus()
        }
    }
    private var elapsed = 0

    private func count(_ g: Int) {
        guard let shape, hasMore || page > 0 else { return }
        let sql = PageRequest(table: ref, shape: shape, filters: query.filters, any: query.any, search: query.search).countSQL
        let guess = query.isEmpty ? main.tableInfo(ref)?.rows : nil
        session.run({ try $0.rows(sql).text(0, 0).flatMap { Int($0) } }) { [weak self] r in
            guard let self, self.generation == g else { return }
            if case .success(let n?) = r { self.total = number(n) } else if let guess { self.total = "about " + number(guess) }
            self.showStatus()
        }
    }

    private func showStatus() {
        let n = grid.result?.count ?? 0
        previous.isEnabled = page > 0
        next.isEnabled = hasMore
        pageLabel.stringValue = "Page \(page + 1)"
        let multi = page > 0 || hasMore
        for v in pager { v.isHidden = !multi || mode.selectedSegment != 0 }
        guard mode.selectedSegment == 0 else { status.stringValue = ""; return }
        guard grid.result != nil, !running else { return }
        if grid.draft != nil { status.stringValue = "New row: Return saves it, Esc discards it"; return }
        var s = multi && n > 0 ? "\(number(page * PageRequest.size + 1))–\(number(page * PageRequest.size + n)) of \(total ?? "many") rows" : "\(number(n)) \(n == 1 ? "row" : "rows")"
        s += " · \(elapsed) ms"
        if !isView, shape?.key.isEmpty == true { s += " · Read-only: no primary or unique key" }
        status.stringValue = s
        status.toolTip = nil
    }

    @objc private func previousPage() { if page > 0 { page -= 1; load() } }
    @objc private func nextPage() { if hasMore { page += 1; isPreview = false; load() } }
    @objc func stop(_ sender: Any?) { if running { stopped = true; session.cancel() } }

    func gridSort(_ col: Int) {
        guard let c = grid.result?.columns[col].name else { return }
        if sort?.column != c { sort = (c, true) } else if sort?.ascending == true { sort = (c, false) } else { sort = nil }
        page = 0
        isPreview = false
        load()
    }

    // MARK: Filter

    private func apply(_ q: RowQuery) {
        query = q
        page = 0
        if !q.isEmpty { isPreview = false }
        load()
    }
    private func showNothing() { nothing.isHidden = query.isEmpty || grid.rowCount > 0 }
    private func enterRows() {
        view.window?.makeFirstResponder(grid.table)
        if grid.focusedRow == nil, grid.rowCount > 0 { grid.focus(0, grid.focusedColumn) }
    }

    @objc func find(_ sender: Any?) {
        if mode.selectedSegment != 0 { mode.selectedSegment = 0; modeChanged() }
        filterBar.focus()
    }
    @objc func addCondition(_ sender: Any?) {
        guard mode.selectedSegment == 0, let c = column(grid.focusedColumn) else { return }
        filterBar.add(Filter(column: c.name, op: ""))
        filterBar.focusLast()
    }
    @objc func clearFilter(_ sender: Any?) { filterBar.clear(); focusContent() }
    @objc func filterByValue(_ sender: Any?) {
        guard mode.selectedSegment == 0, let row = grid.focusedRow, row != grid.draftRow else { return NSSound.beep() }
        filter(row, grid.focusedColumn, "=")
    }
    private func filter(_ row: Int, _ col: Int, _ op: String) {
        guard let c = column(col), !isCut(row, col) else { return NSSound.beep() }
        let v = grid.result?.text(row, col)
        filterBar.add(Filter(column: c.name, op: v == nil ? (op == "≠" ? "is not NULL" : "is NULL") : op, value: v ?? ""), now: true)
    }

    override func mark(_ column: String) -> String? { query.marks[column] ?? query.marks[""] }

    func gridHeaderTip(_ col: Int) -> String? { shape.flatMap { col < $0.columns.count ? $0.columns[col].type + ($0.columns[col].comment.isEmpty ? "" : "\n" + $0.columns[col].comment) : nil } }
    func gridHeaderMenu(_ col: Int) -> NSMenu? {
        guard let c = column(col) else { return nil }
        let m = NSMenu()
        func order(_ up: Bool?) { sort = up.map { (c.name, $0) }; page = 0; isPreview = false; load() }
        m.addItem(Action("Search in \(c.name)") { [weak self] in self?.filterBar.searchIn(c.name) })
        m.addItem(Action("Add Condition on \(c.name)") { [weak self] in self?.filterBar.add(Filter(column: c.name, op: "")); self?.filterBar.focusLast() })
        m.addItem(.separator())
        m.addItem(Action("Sort Ascending") { order(true) })
        m.addItem(Action("Sort Descending") { order(false) })
        if sort != nil { m.addItem(Action("Remove Sorting") { order(nil) }) }
        m.addItem(.separator())
        m.addItem(Action("Copy Column Name") { put(c.name) })
        return m
    }

    // MARK: Editing

    private func column(_ i: Int) -> ColumnInfo? { shape.flatMap { i < $0.columns.count ? $0.columns[i] : nil } }

    private func canEdit(_ row: Int, _ col: Int) -> Bool {
        guard let c = column(col), !c.isGenerated, !isView else { return false }
        return row == grid.draftRow || shape?.key.isEmpty == false
    }

    private func key(_ row: Int) -> RowKey? {
        if let k = pendingKeys[row] { return k }
        guard let shape, !shape.key.isEmpty, let r = grid.result, row < r.count else { return nil }
        return RowKey(columns: shape.key, literals: shape.key.map { k in
            let i = shape.columns.firstIndex { $0.name == k } ?? 0
            return SQL.literal(r.bytes(row, i), r.columns[i])
        })
    }

    /// True if the page holds only the start of this value.
    private func isCut(_ row: Int, _ col: Int) -> Bool {
        guard let shape, let r = grid.result, row < r.count, let v = r.bytes(row, col),
              PageRequest(table: ref, shape: shape).isCut(shape.columns[col]) else { return false }
        return v.count > PageRequest.longPrefix && (r.columns[col].isBinary || String(decoding: v, as: UTF8.self).unicodeScalars.count > PageRequest.longPrefix)
    }

    func gridEdit(_ row: Int, _ col: Int) {
        guard canEdit(row, col), let c = column(col) else {
            if !isView, column(col)?.isGenerated == true { status.stringValue = "\(column(col)!.name) is a generated column" } else { showStatus() }
            return NSSound.beep()
        }
        isPreview = false
        if let choices = c.choices { return choose(row, col, choices, nullable: c.nullable) }
        if isCut(row, col), let k = key(row) {
            let g = generation, ref = ref
            session.run({ try $0.rows("SELECT \(SQL.ident(c.name)) FROM \(ref.sql) WHERE \(k.sql)").text(0, 0) }) { [weak self] r in
                guard let self, self.generation == g else { return }
                switch r {
                case .success(let s): self.openEditor(row, col, original: s)
                case .failure(let e): alert(e, self.view.window)
                }
            }
            return
        }
        if row == grid.draftRow {
            var now: String?
            if case .text(let s)? = grid.draft?[col] { now = s }
            openEditor(row, col, original: now)
        } else {
            openEditor(row, col, original: grid.result?.text(row, col))
        }
    }

    private func openEditor(_ row: Int, _ col: Int, original: String?, typed: String? = nil, error: String? = nil) {
        let g = generation
        grid.edit(row, col, text: typed ?? original ?? "", error: error, selectAll: typed == nil) { [weak self] text, move in
            guard let self, self.generation == g else { return }
            if let text, text != (original ?? "") {
                if row == self.grid.draftRow { self.grid.draft?[col] = .text(text); self.grid.refresh(row: row); self.showStatus() }
                else { self.write(row, col, .text(text), original: original) }
            }
            if text != nil, let n = self.grid.neighbour(row, col, move), n.0 == row { self.gridEdit(n.0, n.1) }
        }
    }

    private func choose(_ row: Int, _ col: Int, _ choices: [String], nullable: Bool) {
        grid.focus(row, col)
        let menu = NSMenu(), now = row == grid.draftRow ? nil : grid.result?.text(row, col)
        for c in choices {
            let i = Action(c.isEmpty ? "(empty)" : c) { [weak self] in if c != now { self?.set(row, col, .text(c)) } }
            i.state = c == now ? .on : .off
            menu.addItem(i)
        }
        if nullable { menu.addItem(.separator()); menu.addItem(Action("NULL") { [weak self] in self?.set(row, col, .null) }) }
        let f = grid.table.frameOfCell(atColumn: col + 1, row: row)
        menu.popUp(positioning: menu.items.first { $0.state == .on }, at: NSPoint(x: f.minX, y: f.minY), in: grid.table)
    }

    private func set(_ row: Int, _ col: Int, _ v: NewValue) {
        if row == grid.draftRow { grid.draft?[col] = v; grid.refresh(row: row); showStatus() } else { write(row, col, v, original: grid.result?.text(row, col)) }
    }

    /// Saves one cell right away. If MySQL refuses it, the old value comes back and the editor reopens with what was typed.
    private func write(_ row: Int, _ col: Int, _ value: NewValue, original: String?) {
        guard let k = key(row), let c = column(col), let shape, let r = grid.result else { return }
        let g = generation, ref = ref, before = r.row(row), meta = r.columns[col]
        let after = k.setting(c.name, value.sql(c, meta))
        let request = PageRequest(table: ref, shape: shape)
        if after != k { pendingKeys[row] = after }
        switch value {
        case .text(let s) where !meta.isBinary && !meta.isBit: var now = before; now[col] = Bytes(s.utf8); r.replace(row, with: now)
        case .null: var now = before; now[col] = nil; r.replace(row, with: now)
        default: break
        }
        grid.refresh(row: row)
        session.run(write: true, { conn -> (Bytes?, Column, [Bytes?]?) in
            let old = try conn.update(ref, c, to: value, where: k.sql)
            // Read the row back: MySQL may have rounded the value or changed other columns.
            let fresh = try? conn.rows(request.rowSQL(after))
            return (old.old, old.meta, fresh.flatMap { $0.count == 1 ? $0.row(0) : nil })
        }) { [weak self] result in
            guard let self else { if case .failure(let e) = result { alert(e, nil, title: "Can't save \(c.name)") }; return }
            switch result {
            case .success(let (old, oldMeta, fresh)):
                self.undos.append(Change(key: after, column: c, value: old, meta: oldMeta))
                self.redos = []
                guard self.generation == g else { return }
                if let fresh { r.replace(row, with: fresh) }
                self.grid.refresh(row: row)
                self.status.stringValue = "Saved \(c.name) · ⌘Z to undo"
                self.main.detailsChanged()
            case .failure(let e):
                guard self.generation == g, self.view.window != nil else { return alert(e, self.main.window, title: "Can't save \(c.name) in \(ref.name)") }
                self.pendingKeys[row] = after != k ? k : self.pendingKeys[row]
                r.replace(row, with: before)
                self.grid.refresh(row: row)
                if case .text(let s) = value, c.choices == nil, !self.grid.isEditing { self.openEditor(row, col, original: original, typed: s, error: e.localizedDescription) }
                else { alert(e, self.view.window, title: "Can't save \(c.name)") }
                self.main.detailsChanged()
            }
        }
    }

    // MARK: Undo

    @objc func undo(_ sender: Any?) {
        if let t = view.window?.firstResponder as? NSTextView { t.undoManager?.undo(); return }
        revert(from: \.undos, to: \.redos, "Undid")
    }
    @objc func redo(_ sender: Any?) {
        if let t = view.window?.firstResponder as? NSTextView { t.undoManager?.redo(); return }
        revert(from: \.redos, to: \.undos, "Redid")
    }

    private func revert(from: ReferenceWritableKeyPath<TableTab, [Change]>, to: ReferenceWritableKeyPath<TableTab, [Change]>, _ verb: String) {
        guard let c = self[keyPath: from].popLast() else { return NSSound.beep() }
        let ref = ref, value = NewValue.raw(c.value), after = c.key.setting(c.column.name, SQL.literal(c.value, c.meta))
        session.run(write: true, { try $0.update(ref, c.column, to: value, where: c.key.sql) }) { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(let old):
                self[keyPath: to].append(Change(key: after, column: c.column, value: old.old, meta: old.meta))
                self.load(keepPosition: true)
                self.status.stringValue = "\(verb) the change to \(c.column.name)"
            case .failure(let e): alert(e, self.view.window, title: "Can't undo the change to \(c.column.name)")
            }
        }
    }

    // MARK: Adding and deleting rows

    @objc func addRow(_ sender: Any?) {
        guard mode.selectedSegment == 0, !isView, let shape, grid.result != nil else { return NSSound.beep() }
        grid.endEditing()
        if grid.draft?.isEmpty == false { return saveDraft { [weak self] in self?.addRow(nil) } }
        isPreview = false
        grid.draft = [:]
        showStatus()
        let first = shape.columns.firstIndex { !$0.isAutoIncrement && !$0.isGenerated } ?? 0
        grid.focus(grid.draftRow!, first)
        if shape.columns[first].choices == nil { gridEdit(grid.draftRow!, first) } else { focusContent() }
    }

    override func commit() {
        guard isViewLoaded else { return }
        grid.endEditing()
        saveDraft {}
    }

    private func saveDraft(_ then: @escaping () -> Void) {
        guard let d = grid.draft, !savingDraft, let shape, let r = grid.result else { return }
        let values = d.filter { $0.value != .useDefault }.sorted { $0.key < $1.key }
        guard !values.isEmpty else { grid.draft = nil; showStatus(); return then() }
        savingDraft = true
        let g = generation, ref = ref, list = values.map { (shape.columns[$0.key], $0.value) }, request = PageRequest(table: ref, shape: shape)
        session.run(write: true, { c -> [Bytes?]? in
            let id = try c.insert(ref, list)
            var literals: [String] = []
            for k in shape.key {
                let column = shape.columns.first { $0.name == k }!
                if let v = list.first(where: { $0.0.name == k })?.1 { literals.append(v.sql(column, Column(name: "", type: 253, charset: 45))) }
                else if column.isAutoIncrement && id > 0 { literals.append(String(id)) }
            }
            guard !literals.isEmpty, literals.count == shape.key.count else { return nil }
            let row = try? c.rows(request.rowSQL(RowKey(columns: shape.key, literals: literals)))
            return row.flatMap { $0.count == 1 ? $0.row(0) : nil }
        }) { [weak self] result in
            guard let self else { if case .failure(let e) = result { alert(e, nil, title: "Can't add the row to \(ref.name)") }; return }
            self.savingDraft = false
            switch result {
            case .success(let row):
                if self.generation == g {
                    self.grid.draft = nil
                    if let row { r.append(row); self.grid.table.noteNumberOfRowsChanged(); self.grid.refresh(row: r.count - 1) } else { self.load(keepPosition: true) }
                    self.total = nil
                    self.showStatus()
                    self.status.stringValue = "Row added"
                }
                then()
            case .failure(let e):
                if self.generation == g, self.view.window != nil, let n = self.grid.draftRow { self.grid.focus(n, self.grid.focusedColumn) }
                alert(e, self.view.window ?? self.main.window, title: "Can't add the row to \(ref.name)")
            }
        }
    }

    func gridReturn() -> Bool {
        guard grid.focusedRow == grid.draftRow, grid.draft?.isEmpty == false else { return false }
        saveDraft {}
        return true
    }
    func gridEscape() { if grid.draft != nil, !savingDraft { grid.draft = nil; showStatus() } }

    func gridFocusChanged() {
        if grid.draft != nil, grid.focusedRow != grid.draftRow { saveDraft {} }
        main.detailsChanged()
    }

    func gridDelete() {
        guard !isView, grid.focusedRow != grid.draftRow else { return }
        let rows = grid.selectedRows, keys = rows.compactMap(key)
        guard !rows.isEmpty, keys.count == rows.count else { return NSSound.beep() }
        let ref = ref, what = rows.count == 1 ? "this row" : "\(number(rows.count)) rows"
        confirm(view.window, "Delete \(what) from \(ref.name)?", "You can't undo this.", "Delete") { [weak self] in
            self?.session.run(write: true, { try $0.delete(ref, where: keys.map(\.sql)) }) { r in
                guard let self else { return }
                if case .failure(let e) = r { alert(e, self.view.window, title: "Nothing was deleted") } else { self.load(keepPosition: true) }
            }
        }
    }
    @objc func deleteRows(_ sender: Any?) { grid.endEditing(); gridDelete() }

    func gridMenu(_ row: Int, _ col: Int) -> NSMenu? {
        let m = NSMenu(), draft = row == grid.draftRow, editable = canEdit(row, col)
        guard let c = column(col) else { return nil }
        m.autoenablesItems = false
        m.addItem(Action("View Value", enabled: !draft) { [weak self] in self?.gridView(row, col) })
        m.addItem(Action("Edit", enabled: editable) { [weak self] in self?.gridEdit(row, col) })
        m.addItem(Action("Set to NULL", enabled: editable && c.nullable) { [weak self] in self?.set(row, col, .null) })
        m.addItem(Action("Set to Empty", enabled: editable) { [weak self] in self?.set(row, col, .text("")) })
        m.addItem(Action("Set to Default", enabled: editable && (c.defaultValue != nil || c.nullable || draft)) { [weak self] in self?.set(row, col, .useDefault) })
        m.addItem(.separator())
        m.addItem(Action("Copy", enabled: !draft) { [weak self] in self?.copyFull(row, col) })
        m.addItem(Action("Copy Rows", enabled: !draft) { [weak self] in self.map { put($0.grid.tsv(header: false)) } })
        m.addItem(Action("Copy Rows with Column Names", enabled: !draft) { [weak self] in self.map { put($0.grid.tsv(header: true)) } })
        m.addItem(.separator())
        let isNull = !draft && grid.result?.bytes(row, col) == nil
        let sub = NSMenu(), top = NSMenuItem(title: "Filter by This Value", action: nil, keyEquivalent: "")
        sub.autoenablesItems = false
        let short = isNull ? "NULL" : "“\((grid.result?.preview(row, col) ?? "").prefix(24))”"
        for op in isNull ? ["=", "≠"] : ["=", "≠", "contains", "starts with", ">", "<"] {
            sub.addItem(Action("\(c.name) \(isNull ? (op == "=" ? "is" : "is not") : op) \(short)") { [weak self] in self?.filter(row, col, op) })
        }
        top.submenu = sub
        top.isEnabled = !draft && !isCut(row, col)
        m.addItem(top)
        m.addItem(.separator())
        let n = grid.selectedRows.count
        m.addItem(Action(n > 1 ? "Delete \(number(n)) Rows…" : "Delete Row…", enabled: !draft && !isView && shape?.key.isEmpty == false) { [weak self] in self?.gridDelete() })
        return m
    }

    /// The whole value of a cell, read again if the page holds only its start.
    private func full(_ row: Int, _ col: Int, _ done: @escaping (String?) -> Void) {
        guard isCut(row, col), let k = key(row), let c = column(col) else { return done(grid.result?.text(row, col)) }
        let ref = ref
        session.run({ try $0.rows("SELECT \(SQL.ident(c.name)) FROM \(ref.sql) WHERE \(k.sql)").text(0, 0) }) { [weak self] in
            switch $0 {
            case .success(let s): done(s)
            case .failure(let e): alert(e, self?.view.window)
            }
        }
    }
    private func copyFull(_ row: Int, _ col: Int) { full(row, col) { put($0 ?? "NULL") } }
    func gridView(_ row: Int, _ col: Int) { if row != grid.draftRow { grid.focus(row, col); main.toggleViewer() } }
    override func loadValue(_ done: @escaping (CellValue?) -> Void) {
        let col = grid.focusedColumn, g = generation
        guard mode.selectedSegment == 0, let row = grid.focusedRow, row != grid.draftRow, let c = column(col) else { return done(nil) }
        full(row, col) { [weak self] in
            guard let self, self.generation == g, self.grid.focusedRow == row, self.grid.focusedColumn == col else { return }
            done(CellValue(column: c.name, table: self.name, text: $0, mark: self.mark(c.name)))
        }
    }
    func gridCopy(_ row: Int, _ col: Int) { copyFull(row, col) }

    // MARK: Details pane

    private var detailRow = -1
    override func loadDetails(_ done: @escaping ([DetailField]?) -> Void) {
        guard mode.selectedSegment == 0, let shape, let r = grid.result, let row = grid.focusedRow, row < r.count else { return done(nil) }
        detailRow = row
        let edit = !isView && !shape.key.isEmpty
        func fields(_ set: ResultSet, _ i: Int) -> [DetailField] {
            shape.columns.enumerated().map { DetailField(name: $1.name, type: $1.type, value: set.text(i, $0), editable: edit && !$1.isGenerated) }
        }
        guard shape.columns.indices.contains(where: { isCut(row, $0) }), let k = key(row) else { return done(fields(r, row)) }
        let g = generation, ref = ref
        session.run({ try $0.fullRow(ref, shape, where: k.sql) }) { [weak self] x in
            guard let self, self.generation == g, self.detailRow == row else { return }
            if case .success(let set) = x, set.count == 1 { done(fields(set, 0)) } else { done(nil) }
        }
    }
    override func saveDetail(_ index: Int, _ value: NewValue) {
        isPreview = false
        write(detailRow, index, value, original: nil)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        let typing = view.window?.firstResponder as? NSTextView
        switch item.action {
        case #selector(undo(_:)): return typing.map { $0.undoManager?.canUndo ?? false } ?? !undos.isEmpty
        case #selector(redo(_:)): return typing.map { $0.undoManager?.canRedo ?? false } ?? !redos.isEmpty
        case #selector(stop(_:)): return running
        case #selector(clearFilter(_:)): return !query.isEmpty
        case #selector(filterByValue(_:)): return mode.selectedSegment == 0 && grid.focusedRow != nil
        case #selector(addRow(_:)): return mode.selectedSegment == 0 && !isView
        case #selector(deleteRows(_:)): return mode.selectedSegment == 0 && !isView && !grid.selectedRows.isEmpty
        default: return true
        }
    }
}

func put(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}
