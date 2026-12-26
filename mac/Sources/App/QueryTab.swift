import AppKit
import UniformTypeIdentifiers

/// An SQL editor with its own connection and its results below.
final class QueryTab: Tab, GridSource {
    override var symbol: String { "chevron.left.forwardslash.chevron.right" }
    static let maxRows = 100_000

    let code = CodeView(editable: true)
    private(set) var file: URL?
    private var saved = ""
    private lazy var session = Session(main.login, purpose: .script)
    private var database: String
    private let grid = Grid()
    private let message = NSTextView()
    private let messageScroll = NSScrollView()
    private let picker = FlatPopup(size: 11)
    private let status = label("")
    private let spinner = NSProgressIndicator()
    private lazy var runButton = icon("play.fill", "Run Statement (⌘↩)", self, #selector(runStatement(_:)))
    private lazy var stopButton = icon("stop.fill", "Stop (⌘.)", self, #selector(stop(_:)))
    private lazy var csvButton = icon("square.and.arrow.up", "Export Result as CSV", self, #selector(exportResult))
    private var cancel: CancelFlag?

    private struct Item { var sql: String; var set: ResultSet?; var note: String; var truncated = false; var failed = false }
    private var items: [Item] = []

    init(_ main: MainWindow, name: String, text: String = "", file: URL? = nil) {
        database = main.database
        super.init(main, name: name)
        code.string = text
        self.file = file
        saved = file == nil ? "" : text
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        grid.source = self
        runButton.contentTintColor = .controlAccentColor
        stopButton.isEnabled = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        picker.target = self
        picker.action = #selector(pick)
        picker.isHidden = true
        csvButton.isHidden = true
        message.isEditable = false
        message.font = codeFont
        message.textContainerInset = NSSize(width: 8, height: 8)
        message.autoresizingMask = [.width]
        message.setAccessibilityLabel("Messages")
        messageScroll.documentView = message
        messageScroll.hasVerticalScroller = true
        messageScroll.isHidden = true
        code.onChange = { [weak self] in self?.main.keepDrafts() }
        let results = NSView()
        results.fill(grid)
        results.fill(messageScroll)
        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(code)
        split.addArrangedSubview(results)
        split.setHoldingPriority(.init(260), forSubviewAt: 0)
        code.heightAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        results.heightAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        view = NSView()
        view.fill(vstack([split, line(), bar([runButton, stopButton, spinner, picker, spacer(), status, csvButton], height: 30)]))
        DispatchQueue.main.async { split.setPosition(split.bounds.height * 0.4, ofDividerAt: 0) }
        status.stringValue = database.isEmpty ? "No database selected" : database
    }

    override func focusContent() { view.window?.makeFirstResponder(code.text) }
    override func close() { cancel?.set(); if cancel != nil { session.cancel() }; session.close() }
    override var closeWarning: String? {
        let t = code.string.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || code.string == saved ? nil : "The SQL in “\(name)” hasn't been saved to a file."
    }

    // MARK: Running

    @objc func runStatement(_ sender: Any?) {
        let sel = code.text.selectedRange()
        if sel.length > 0 { return run(SQL.split((code.string as NSString).substring(with: sel)).map(\.text)) }
        guard let s = SQL.statement(at: sel.location, in: code.string) else { return NSSound.beep() }
        run([s.text])
    }
    @objc func runAll(_ sender: Any?) { run(SQL.split(code.string).map(\.text)) }
    override func refresh() { if let i = items.first, items.count == 1, i.set != nil, SQL.firstWord(i.sql) == "SELECT" { run([i.sql]) } }

    @objc func stop(_ sender: Any?) {
        guard let c = cancel else { return }
        c.set()
        session.cancel()
        status.stringValue = "Stopping…"
    }

    private func run(_ list: [String]) {
        guard cancel == nil, !list.isEmpty else { return NSSound.beep() }
        let flag = CancelFlag(), session = session, start = Date()
        cancel = flag
        runButton.isEnabled = false
        stopButton.isEnabled = true
        spinner.startAnimation(nil)
        status.stringValue = "Running…"
        session.run({ c -> ([Item], String?) in
            var out: [Item] = [], db: String?
            for sql in list {
                if flag.isSet { out.append(Item(sql: sql, note: "Stopped. This statement and those after it did not run.", failed: true)); break }
                let t = Date()
                func ms() -> String { "\(Int(Date().timeIntervalSince(t) * 1000)) ms" }
                do {
                    for o in try c.query(sql, maxRows: Self.maxRows, maxBytes: 1 << 28) {
                        if let s = o.result {
                            let n = number(s.count) + (s.count == 1 ? " row" : " rows")
                            out.append(Item(sql: sql, set: s, note: (o.truncated ? "First \(n)" : n) + " · \(ms())", truncated: o.truncated))
                        } else {
                            let n = "\(number(o.affected)) \(o.affected == 1 ? "row" : "rows") affected"
                            out.append(Item(sql: sql, note: [n, o.insertID > 0 ? "insert id \(o.insertID)" : "", o.warnings > 0 ? "\(o.warnings) warnings" : "", o.info, ms()].filter { !$0.isEmpty }.joined(separator: " · ")))
                        }
                    }
                    if SQL.firstWord(sql) == "USE" {
                        db = try c.rows("SELECT DATABASE()").text(0, 0)
                        // After a dropped connection, come back to the same database.
                        session.login.database = db ?? ""
                    }
                } catch {
                    out.append(Item(sql: sql, note: flag.isSet && (error as? DBError)?.code == 1317 ? "Stopped" : error.localizedDescription, failed: true))
                    break
                }
            }
            return (out, db)
        }) { [weak self] r in
            guard let self else { return }
            self.cancel = nil
            self.runButton.isEnabled = true
            self.stopButton.isEnabled = false
            self.spinner.stopAnimation(nil)
            switch r {
            case .success(let (items, db)):
                self.items = items
                if let db { self.database = db }
            case .failure(let e): self.items = [Item(sql: list[0], note: e.localizedDescription, failed: true)]
            }
            self.showItems(total: list.count, ms: Int(Date().timeIntervalSince(start) * 1000))
            if list.contains(where: { ["CREATE", "DROP", "ALTER", "RENAME", "TRUNCATE"].contains(SQL.firstWord($0)) }) { self.main.reload() }
        }
    }

    private func showItems(total: Int, ms: Int) {
        let menu = NSMenu()
        for (i, x) in items.enumerated() {
            let sql = x.sql.replacingOccurrences(of: "\n", with: " ").prefix(50)
            menu.addItem(NSMenuItem(title: "\(i + 1). \(x.failed ? "⚠︎ " : "")\(sql)", action: nil, keyEquivalent: ""))
        }
        picker.menu = menu
        picker.isHidden = items.count < 2
        // An error matters most, then the last rows.
        let best = items.firstIndex(where: \.failed) ?? items.lastIndex { $0.set != nil } ?? items.count - 1
        picker.selectItem(at: best)
        pick()
    }

    @objc private func pick() {
        let i = max(0, picker.indexOfSelectedItem)
        guard i < items.count else { return }
        let x = items[i]
        grid.isHidden = x.set == nil
        messageScroll.isHidden = x.set != nil
        csvButton.isHidden = x.set == nil
        grid.show(x.set)
        message.string = x.set == nil ? x.note : ""
        message.textColor = x.failed ? .systemRed : .labelColor
        status.stringValue = (x.set == nil ? "" : x.note + " · ") + (database.isEmpty ? "No database selected" : database)
        main.detailsChanged()
    }

    // MARK: Grid (read-only)

    func gridEdit(_ row: Int, _ col: Int) { main.showDetails() }
    func gridSort(_ col: Int) {}
    func gridFocusChanged() { main.detailsChanged() }
    func gridDelete() { NSSound.beep() }
    func gridEscape() {}
    func gridReturn() -> Bool { false }
    func gridCopy(_ row: Int, _ col: Int) { put(grid.result?.text(row, col) ?? "NULL") }
    func gridView(_ row: Int, _ col: Int) { grid.focus(row, col); main.toggleViewer() }
    func gridHeaderMenu(_ col: Int) -> NSMenu? { nil }
    func gridHeaderTip(_ col: Int) -> String? { nil }
    override func loadValue(_ done: @escaping (CellValue?) -> Void) {
        guard let r = grid.result, let row = grid.focusedRow, row < r.count, r.columns.indices.contains(grid.focusedColumn) else { return done(nil) }
        done(CellValue(column: r.columns[grid.focusedColumn].name, table: "", text: r.text(row, grid.focusedColumn)))
    }
    func gridMenu(_ row: Int, _ col: Int) -> NSMenu? {
        let m = NSMenu()
        m.addItem(Action("View Value") { [weak self] in self?.gridView(row, col) })
        m.addItem(.separator())
        m.addItem(Action("Copy") { [weak self] in self?.gridCopy(row, col) })
        m.addItem(Action("Copy Rows") { [weak self] in self.map { put($0.grid.tsv(header: false)) } })
        m.addItem(Action("Copy Rows with Column Names") { [weak self] in self.map { put($0.grid.tsv(header: true)) } })
        return m
    }
    override func loadDetails(_ done: @escaping ([DetailField]?) -> Void) {
        guard let r = grid.result, let row = grid.focusedRow, row < r.count else { return done(nil) }
        done(r.columns.enumerated().map { DetailField(name: $1.name, type: "", value: r.text(row, $0), editable: false) })
    }

    // MARK: Files

    @objc private func exportResult() {
        guard let set = grid.result, let w = view.window else { return }
        let p = NSSavePanel()
        p.allowedContentTypes = [.commaSeparatedText]
        p.nameFieldStringValue = "result.csv"
        if items.indices.contains(max(0, picker.indexOfSelectedItem)), items[max(0, picker.indexOfSelectedItem)].truncated {
            p.message = "Only the \(number(set.count)) rows shown are exported. Add your own LIMIT, or export the table, to get more."
        }
        p.beginSheetModal(for: w) { r in
            guard r == .OK, let url = p.url else { return }
            do {
                let out = try FileOutput(url)
                Export.appendHeader(set.columns.map(\.name), to: &out.buffer)
                Export.appendCSV(set, to: &out.buffer)
                do { try out.finish() } catch { out.discard(); throw error }
            } catch { alert(error, w, title: "Can't export") }
        }
    }

    @objc func saveDocument(_ sender: Any?) {
        guard let w = view.window else { return }
        func write(_ url: URL) {
            do {
                try code.string.write(to: url, atomically: true, encoding: .utf8)
                file = url
                saved = code.string
                name = url.lastPathComponent
            } catch { alert(error, w, title: "Can't save") }
        }
        if let file { return write(file) }
        let p = NSSavePanel()
        p.allowedContentTypes = [UTType(filenameExtension: "sql") ?? .plainText]
        p.nameFieldStringValue = name.replacingOccurrences(of: " ", with: "-").lowercased() + ".sql"
        p.beginSheetModal(for: w) { if $0 == .OK, let u = p.url { write(u) } }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(stop(_:)): return cancel != nil
        case #selector(runStatement(_:)), #selector(runAll(_:)): return cancel == nil
        default: return true
        }
    }
}
