import AppKit

/// Columns and indexes of a table.
final class StructurePane: NSView {
    private unowned let tab: TableTab
    private let columns = TextTable([("Name", 160), ("Type", 170), ("NULL", 50), ("Key", 45), ("Default", 140), ("Extra", 170), ("Collation", 150), ("Comment", 200)])
    private let indexes = TextTable([("Name", 200), ("Type", 120), ("Columns", 400)])
    private var shape: TableShape?

    static let types = ["int", "int unsigned", "bigint", "bigint unsigned", "tinyint(1)", "smallint", "decimal(10,2)", "double", "varchar(255)", "char(36)", "text", "mediumtext", "longtext", "json",
                        "date", "datetime", "timestamp", "time", "enum('a','b')", "blob", "longblob", "binary(16)", "varbinary(255)"]

    init(_ tab: TableTab) {
        self.tab = tab
        super.init(frame: .zero)
        let editable = !tab.isView
        columns.onDoubleClick = { [weak self] in if editable { self?.editColumn($0) } }
        columns.menuFor = { [weak self] i in
            guard let self, editable else { return nil }
            let m = NSMenu()
            m.addItem(Action("Edit Column…") { self.editColumn(i) })
            m.addItem(Action("Drop Column…") { self.dropColumn(i) })
            return m
        }
        indexes.menuFor = { [weak self] i in
            guard let self, editable else { return nil }
            let m = NSMenu()
            m.addItem(Action("Drop Index…") { self.dropIndex(i) })
            return m
        }
        func header(_ s: String, _ add: Selector, _ tip: String) -> NSView {
            bar([label(s, size: 12, color: .labelColor, bold: true), spacer()] + (editable ? [icon("plus", tip, self, add)] : []), height: 30)
        }
        fill(vstack([header("Columns", #selector(addColumn), "Add Column"), columns, line(), header("Indexes", #selector(addIndex), "Add Index"), indexes]))
        indexes.heightAnchor.constraint(equalTo: columns.heightAnchor, multiplier: 0.4).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ s: TableShape) {
        shape = s
        columns.rows = s.columns.map { [$0.name, $0.type, $0.nullable ? "YES" : "NO", $0.key, $0.defaultValue ?? ($0.nullable ? "NULL" : ""), $0.extra, $0.collation, $0.comment] }
        indexes.rows = s.indexes.map { [$0.name, ($0.unique ? "UNIQUE " : "") + $0.type, $0.columns.joined(separator: ", ")] }
    }

    private func alter(_ change: String, _ form: Form?) {
        let sql = "ALTER TABLE \(tab.ref.sql) \(change)"
        tab.session.run(write: true, { try $0.query(sql) }) { [weak self] r in
            guard let self else { return }
            if let form { form.finish(r) { _ in self.tab.refresh() } }
            else if case .failure(let e) = r { alert(e, self.window, title: "Can't change \(self.tab.name)") }
            else { self.tab.refresh() }
        }
    }

    @objc private func addColumn() { columnForm(nil) }
    private func editColumn(_ i: Int) {
        guard let c = shape?.columns[i] else { return }
        // Rewriting these would lose parts that SHOW COLUMNS doesn't report.
        if c.isGenerated || SQL.isLong(type: c.type) && c.type.lowercased().hasPrefix("geom") {
            return alert(DBError(message: "Change \(c.isGenerated ? "generated" : "spatial") columns with ALTER TABLE in a query."), window, title: "This column can't be edited here")
        }
        columnForm(c)
    }

    private func columnForm(_ old: ColumnInfo?) {
        guard let shape, let window else { return }
        var draft = old.map { ColumnDraft($0, tableCollation: tab.main.tableInfo(tab.ref)?.collation ?? "") } ?? ColumnDraft()
        let start = draft
        let name = field(draft.name), type = NSComboBox()
        type.addItems(withObjectValues: Self.types)
        type.stringValue = draft.type
        type.completes = true
        let null = NSButton(checkboxWithTitle: "Allow NULL", target: nil, action: nil)
        null.state = draft.nullable ? .on : .off
        let kind = popup(["No default", "NULL", "Text or number", "Expression"])
        kind.selectItem(at: draft.kind.rawValue)
        let value = field(draft.value, placeholder: "For example 0, or CURRENT_TIMESTAMP as an expression")
        let auto = NSButton(checkboxWithTitle: "Auto increment", target: nil, action: nil)
        auto.state = draft.autoIncrement ? .on : .off
        let comment = field(draft.comment)
        let others = shape.columns.map(\.name).filter { $0 != old?.name }
        let place = popup([old == nil ? "Last" : "Keep position", "First"] + others.map { "After \($0)" })
        Form(old == nil ? "Add Column" : "Edit Column", ok: old == nil ? "Add" : "Save", rows: [
            ("Name", name), ("Type", type), ("", null), ("Default", kind), ("Value", value), ("", auto), ("Position", place), ("Comment", comment),
        ]) { [weak self] form in
            draft.name = name.stringValue
            draft.type = type.stringValue.trimmingCharacters(in: .whitespaces)
            // A collation only makes sense for the type it was read with.
            draft.collation = draft.type == start.type ? start.collation : ""
            draft.nullable = null.state == .on
            draft.kind = DefaultKind(rawValue: kind.indexOfSelectedItem) ?? .none
            draft.value = value.stringValue
            if draft.kind == .null && !draft.nullable { draft.kind = .none }
            draft.autoIncrement = auto.state == .on
            if draft.type != start.type && !["timestamp", "datetime"].contains(where: { draft.type.lowercased().hasPrefix($0) }) { draft.onUpdate = "" }
            draft.comment = comment.stringValue
            guard !draft.name.isEmpty, !draft.type.isEmpty else { return form.fail(DBError(message: "A column needs a name and a type.")) }
            let p = place.indexOfSelectedItem
            if old != nil && draft == start && p == 0 { return form.close() }
            let position = p == 0 ? "" : p == 1 ? " FIRST" : " AFTER \(SQL.ident(others[p - 2]))"
            self?.alter((old.map { "CHANGE COLUMN \(SQL.ident($0.name)) " } ?? "ADD COLUMN ") + draft.sql + position, form)
        }.begin(window)
    }

    private func dropColumn(_ i: Int) {
        guard let c = shape?.columns[i] else { return }
        confirm(window, "Drop the column \(c.name)?", "Its values in every row of \(tab.name) are deleted. You can't undo this.", "Drop Column") { [weak self] in
            self?.alter("DROP COLUMN \(SQL.ident(c.name))", nil)
        }
    }

    @objc private func addIndex() {
        guard let shape, let window else { return }
        let name = field("", placeholder: "Optional"), kind = popup(["INDEX", "UNIQUE INDEX", "FULLTEXT INDEX", "PRIMARY KEY"])
        let list = field(columns.selected.map { shape.columns[$0].name } ?? "", placeholder: "email, name(20)")
        Form("Add Index", ok: "Add", rows: [("Type", kind), ("Columns", list), ("Name", name)]) { [weak self] form in
            let parts = list.stringValue.split(separator: ",").map { p -> String in
                let s = p.trimmingCharacters(in: .whitespaces)
                if !shape.columns.contains(where: { $0.name == s }), let r = s.range(of: #"\(\d+\)$"#, options: .regularExpression) { return SQL.ident(String(s[..<r.lowerBound])) + s[r] }
                return SQL.ident(s)
            }
            guard !parts.isEmpty else { return form.fail(DBError(message: "Enter at least one column.")) }
            let k = kind.titleOfSelectedItem ?? "INDEX"
            self?.alter("ADD \(k) \(k == "PRIMARY KEY" || name.stringValue.isEmpty ? "" : SQL.ident(name.stringValue) + " ")(\(parts.joined(separator: ", ")))", form)
        }.begin(window)
    }

    private func dropIndex(_ i: Int) {
        guard let x = shape?.indexes[i] else { return }
        confirm(window, "Drop the index \(x.name)?", "The rows stay. Queries that used this index may become slower.", "Drop Index") { [weak self] in
            self?.alter(x.name == "PRIMARY" ? "DROP PRIMARY KEY" : "DROP INDEX \(SQL.ident(x.name))", nil)
        }
    }
}
