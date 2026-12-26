import Foundation

struct TableInfo: Equatable {
    var name: String
    var isView = false
    var rows: Int?
    var bytes = 0
    var engine = ""
    var collation = ""
}

struct ColumnInfo: Equatable {
    var name = ""
    var type = ""
    var collation = ""
    var nullable = true
    var key = ""
    var defaultValue: String?
    var extra = ""
    var comment = ""

    var isGenerated: Bool { extra.uppercased().contains("GENERATED") && !extra.uppercased().contains("DEFAULT_GENERATED") }
    var isAutoIncrement: Bool { extra.lowercased().contains("auto_increment") }

    /// The choices of an ENUM column.
    var choices: [String]? {
        guard type.lowercased().hasPrefix("enum("), type.hasSuffix(")") else { return nil }
        return type.dropFirst(5).dropLast().replacingOccurrences(of: "''", with: "\u{0}").split(separator: "'", omittingEmptySubsequences: false)
            .enumerated().filter { $0.offset % 2 == 1 }.map { $0.element.replacingOccurrences(of: "\u{0}", with: "'") }
    }
}

struct IndexInfo: Equatable {
    var name: String
    var unique: Bool
    var type: String
    var columns: [String]
    /// False for prefix and expression indexes, which can't identify a row by whole column values.
    var plain: Bool
}

struct TableShape {
    var columns: [ColumnInfo]
    var indexes: [IndexInfo]
    /// Columns that identify one row: the primary key, or a unique index without NULLs.
    var key: [String] {
        func fits(_ i: IndexInfo) -> Bool {
            i.unique && i.plain && i.columns.allSatisfy { n in columns.contains { $0.name == n && !$0.nullable } }
        }
        return (indexes.first { $0.name == "PRIMARY" && fits($0) } ?? indexes.first(where: fits))?.columns ?? []
    }
}

/// How the default of a column is written.
enum DefaultKind: Int { case none, null, value, expression }

struct ColumnDraft: Equatable {
    var name = ""
    var type = "varchar(255)"
    var collation = ""
    var nullable = true
    var kind = DefaultKind.none
    var value = ""
    var autoIncrement = false
    var onUpdate = ""
    var invisible = false
    var comment = ""

    init() {}
    init(_ c: ColumnInfo, tableCollation: String) {
        name = c.name; type = c.type; collation = c.collation == tableCollation ? "" : c.collation; nullable = c.nullable; comment = c.comment
        autoIncrement = c.isAutoIncrement
        let extra = c.extra
        invisible = extra.uppercased().contains("INVISIBLE")
        if let r = extra.range(of: "on update ", options: .caseInsensitive) {
            onUpdate = String(extra[r.upperBound...].prefix { $0 != " " })
        }
        if let d = c.defaultValue {
            let isTime = ["timestamp", "datetime"].contains { c.type.lowercased().hasPrefix($0) }
            let now = d.range(of: #"^current_timestamp(\(\d*\))?$"#, options: [.regularExpression, .caseInsensitive]) != nil
            if extra.uppercased().contains("DEFAULT_GENERATED") || (isTime && now) || c.type.lowercased().hasPrefix("bit") {
                kind = .expression
                value = d.replacingOccurrences(of: "\\'", with: "'")
            } else {
                kind = .value
                value = d
            }
        } else {
            kind = c.nullable && !["text", "blob", "json", "geom"].contains { c.type.lowercased().contains($0) } ? .null : .none
        }
    }

    var sql: String {
        var s = "\(SQL.ident(name)) \(type)"
        if !collation.isEmpty { s += " COLLATE \(collation)" }
        s += nullable ? " NULL" : " NOT NULL"
        switch kind {
        case .none: break
        case .null: s += " DEFAULT NULL"
        case .value: s += " DEFAULT \(SQL.string(value))"
        case .expression:
            let bare = value.range(of: #"^(current_timestamp(\(\d*\))?|b'[01]*'|\(.*\))$"#, options: [.regularExpression, .caseInsensitive]) != nil
            s += " DEFAULT " + (bare ? value : "(\(value))")
        }
        if !onUpdate.isEmpty { s += " ON UPDATE \(onUpdate)" }
        if autoIncrement { s += " AUTO_INCREMENT" }
        if invisible { s += " INVISIBLE" }
        if !comment.isEmpty { s += " COMMENT \(SQL.string(comment))" }
        return s
    }
}

extension Connection {
    static let systemDatabases: Set<String> = ["information_schema", "performance_schema", "mysql", "sys"]

    func databases() throws -> [String] {
        let r = try rows("SHOW DATABASES")
        return (0..<r.count).compactMap { r.text($0, 0) }.sorted {
            let a = Self.systemDatabases.contains($0), b = Self.systemDatabases.contains($1)
            return a == b ? $0.localizedStandardCompare($1) == .orderedAscending : b
        }
    }

    func tables(_ db: String) throws -> [TableInfo] {
        let r = try rows("SHOW TABLE STATUS FROM \(SQL.ident(db))")
        return (0..<r.count).map { i in
            // A view has no engine. Neither has a broken table, but that one says why in Comment.
            let view = r.text(i, "Engine") == nil && (r.text(i, "Comment") ?? "").uppercased() == "VIEW"
            return TableInfo(name: r.text(i, "Name") ?? "", isView: view, rows: r.text(i, "Rows").flatMap { Int($0) },
                             bytes: (Int(r.text(i, "Data_length") ?? "") ?? 0) + (Int(r.text(i, "Index_length") ?? "") ?? 0),
                             engine: r.text(i, "Engine") ?? "", collation: r.text(i, "Collation") ?? "")
        }
    }

    func shape(_ db: String, _ table: String) throws -> TableShape {
        let from = "FROM \(SQL.ident(table)) FROM \(SQL.ident(db))"
        let c = try rows("SHOW FULL COLUMNS \(from)")
        let columns = (0..<c.count).map { i in
            ColumnInfo(name: c.text(i, "Field") ?? "", type: c.text(i, "Type") ?? "", collation: c.text(i, "Collation") ?? "",
                       nullable: c.text(i, "Null") == "YES", key: c.text(i, "Key") ?? "", defaultValue: c.text(i, "Default"),
                       extra: c.text(i, "Extra") ?? "", comment: c.text(i, "Comment") ?? "")
        }
        let x = try rows("SHOW INDEX \(from)")
        var indexes: [IndexInfo] = []
        for i in 0..<x.count {
            let name = x.text(i, "Key_name") ?? "", column = x.text(i, "Column_name")
            let part = x.text(i, "Sub_part")
            let label = (column ?? x.text(i, "Expression").map { "(\($0))" } ?? "") + (part.map { "(\($0))" } ?? "")
            let plain = column != nil && part == nil
            if indexes.last?.name == name {
                indexes[indexes.count - 1].columns.append(label)
                if !plain { indexes[indexes.count - 1].plain = false }
            } else {
                indexes.append(IndexInfo(name: name, unique: x.text(i, "Non_unique") == "0", type: x.text(i, "Index_type") ?? "", columns: [label], plain: plain))
            }
        }
        return TableShape(columns: columns, indexes: indexes)
    }

    func createStatement(_ db: String, _ table: String, view: Bool) throws -> String {
        try rows("SHOW CREATE \(view ? "VIEW" : "TABLE") \(SQL.ident(db)).\(SQL.ident(table))").text(0, 1) ?? ""
    }
}

// MARK: Browsing and editing rows

struct Filter: Equatable {
    static let operators = ["=", "≠", "contains", "doesn't contain", "starts with", "ends with", "<", ">", "≤", "≥", "between", "in list", "matches regex", "is empty", "is not empty", "is NULL", "is not NULL"]
    /// A condition written by the user, instead of a column and an operator.
    static let custom = "SQL"
    /// Empty to look in every column.
    var column = ""
    var op = "="
    var value = ""

    /// False while the condition still misses its value.
    var isComplete: Bool { !value.isEmpty || !takesValue || ["=", "≠"].contains(op) }
    var takesValue: Bool { !op.hasPrefix("is ") }
    /// The text to point out in the rows found.
    var mark: String? { ["contains", "starts with", "ends with", "="].contains(op) && !value.isEmpty ? value : nil }

    func sql(_ columns: [ColumnInfo]) -> String {
        // The line break ends a comment, if there is one.
        if op == Self.custom { return "(\(value)\n)" }
        if column.isEmpty {
            let all = columns.filter { c in !["bit", "geom", "point", "linestring", "polygon", "multi"].contains { c.type.lowercased().hasPrefix($0) } }
            return all.isEmpty ? "FALSE" : "(" + all.map { Filter(column: $0.name, op: op, value: value).sql(columns) }.joined(separator: " OR ") + ")"
        }
        let info = columns.first { $0.name == column }, type = info?.type ?? "", c = "t.\(SQL.ident(column))"
        func lit(_ s: String) -> String { SQL.literal(typed: s, type: type) }
        // JSON compares with upper and lower case apart, and older character sets refuse text they can't hold.
        var text = c
        if type.lowercased() == "json" { text = "CONVERT(\(c) USING utf8mb4)" }
        else if let k = info?.collation, !k.isEmpty, !k.hasPrefix("utf8"), !value.utf8.allSatisfy({ $0 < 128 }) { text = "CONVERT(\(c) USING utf8mb4)" }
        func like(_ a: String, _ b: String) -> String { SQL.string(a + SQL.likePattern(value) + b) }
        switch op {
        case "≠": return "\(c) <> \(lit(value))"
        case "≤": return "\(c) <= \(lit(value))"
        case "≥": return "\(c) >= \(lit(value))"
        case "<", ">": return "\(c) \(op) \(lit(value))"
        case "contains": return "\(text) LIKE \(like("%", "%"))"
        case "doesn't contain": return "(\(text) NOT LIKE \(like("%", "%")) OR \(c) IS NULL)"
        case "starts with": return "\(text) LIKE \(like("", "%"))"
        case "ends with": return "\(text) LIKE \(like("%", ""))"
        case "matches regex": return "\(text) REGEXP \(SQL.string(value))"
        case "between":
            let (a, b) = range
            return "\(c) BETWEEN \(lit(a)) AND \(lit(b))"
        case "in list": return "\(c) IN (\(value.split(separator: ",").map { lit($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: ", ")))"
        case "is empty": return "(\(c) IS NULL OR CONCAT(\(c)) = '')"
        case "is not empty": return "CONCAT(\(c)) <> ''"
        case "is NULL": return "\(c) IS NULL"
        case "is not NULL": return "\(c) IS NOT NULL"
        default: return "\(c) = \(lit(value))"
        }
    }

    /// The two ends of "1 and 10", "1, 10" or "1..10".
    private var range: (String, String) {
        for s in [" and ", "..", ","] {
            if let r = value.range(of: s, options: .caseInsensitive) { return (value[..<r.lowerBound].trimmingCharacters(in: .whitespaces), value[r.upperBound...].trimmingCharacters(in: .whitespaces)) }
        }
        return (value, value)
    }

    enum Typed: Equatable { case text, unfinished, condition(Filter) }

    /// Understands what is typed in the search field as a condition, such as `id > 10`, `status = draft` or `meta_key: price`.
    static func typed(_ s: String, _ columns: [ColumnInfo]) -> Typed {
        let t = s.trimmingCharacters(in: .whitespaces)
        // The longest name first, so that "post_id" wins over "post".
        for c in columns.map(\.name).sorted(by: { $0.count > $1.count }) {
            for name in [c, "`\(c)`"] {
                guard let r = t.range(of: name, options: [.caseInsensitive, .anchored]) else { continue }
                let rest = t[r.upperBound...].trimmingCharacters(in: .whitespaces), spaced = t[r.upperBound...].first == " "
                if spaced {
                    switch rest.lowercased() {
                    case "is null": return .condition(Filter(column: c, op: "is NULL"))
                    case "is not null": return .condition(Filter(column: c, op: "is not NULL"))
                    case "is empty": return .condition(Filter(column: c, op: "is empty"))
                    case "is not empty": return .condition(Filter(column: c, op: "is not empty"))
                    case "is", "is not", "in", "like": return .unfinished
                    default: break
                    }
                    for (w, op) in [("in ", "in list"), ("like ", "contains"), ("between ", "between")] where rest.lowercased().hasPrefix(w) {
                        let v = rest.dropFirst(w.count).trimmingCharacters(in: CharacterSet(charactersIn: w == "in " ? " ()" : w == "like " ? " %'\"" : " "))
                        return v.isEmpty ? .unfinished : .condition(Filter(column: c, op: op, value: v))
                    }
                }
                for (w, op) in [("!=", "≠"), ("<>", "≠"), (">=", "≥"), ("<=", "≤"), ("=", "="), (">", ">"), ("<", "<"), (":", "contains")] where rest.hasPrefix(w) {
                    var v = rest.dropFirst(w.count).trimmingCharacters(in: .whitespaces)
                    if v.isEmpty { return .unfinished }
                    if v.count > 1, let q = v.first, q == "'" || q == "\"", v.last == q { v = String(v.dropFirst().dropLast()) }
                    return .condition(Filter(column: c, op: op, value: v))
                }
            }
        }
        return .text
    }
}

/// What to put in a cell.
enum NewValue: Equatable {
    case null, useDefault, text(String), raw(Bytes?)

    func sql(_ c: ColumnInfo, _ meta: Column) -> String {
        switch self {
        case .null: return "NULL"
        case .useDefault: return "DEFAULT"
        case .text(let s): return SQL.literal(typed: s, type: c.type)
        case .raw(let b): return SQL.literal(b, meta)
        }
    }
}

struct TableRef: Equatable {
    var db: String
    var name: String
    var sql: String { "\(SQL.ident(db)).\(SQL.ident(name))" }
}

/// Identifies one row by its key columns, as SQL literals.
struct RowKey: Equatable {
    var columns: [String]
    var literals: [String]
    var sql: String { zip(columns, literals).map { "\(SQL.ident($0)) = \($1)" }.joined(separator: " AND ") }
    /// The key after `column` was set to `literal`.
    func setting(_ column: String, _ literal: String) -> RowKey {
        var k = self
        if let i = columns.firstIndex(of: column) { k.literals[i] = literal }
        return k
    }
}

struct PageRequest {
    static let size = 1000
    static let longPrefix = 300
    var table: TableRef
    var shape: TableShape
    var filters: [Filter] = []
    /// True if one matching condition is enough.
    var any = false
    /// The search field; it always has to match.
    var search: Filter?
    var sort: (column: String, ascending: Bool)?
    var page = 0

    var condition: String {
        var parts = search.map { [$0.sql(shape.columns)] } ?? []
        let list = filters.map { $0.sql(shape.columns) }
        if any && list.count > 1 { parts.append("(" + list.joined(separator: " OR ") + ")") } else { parts += list }
        return parts.isEmpty ? "" : " WHERE " + parts.joined(separator: " AND ")
    }

    /// Long values are cut only when the row has a key, so that the rest can be loaded later.
    func isCut(_ c: ColumnInfo) -> Bool { !shape.key.isEmpty && SQL.isLong(type: c.type) }

    private var columnList: String {
        shape.columns.map { c -> String in
            let n = "t.\(SQL.ident(c.name))"
            return isCut(c) ? "LEFT(\(n), \(Self.longPrefix + 1)) AS \(SQL.ident(c.name))" : n
        }.joined(separator: ", ")
    }

    /// One row, in the same form as the page.
    func rowSQL(_ key: RowKey) -> String { "SELECT \(columnList) FROM \(table.sql) AS t WHERE \(key.sql) LIMIT 1" }

    /// Asks for one row more than a page, to learn whether there is a next page.
    var sql: String {
        var order: [String] = []
        let dir = sort.map { $0.ascending ? "" : " DESC" } ?? ""
        if let sort { order.append("t.\(SQL.ident(sort.column))\(dir)") }
        // The key makes the order complete, so no row shows up on two pages.
        order += shape.key.filter { $0 != sort?.column }.map { "t.\(SQL.ident($0))\(dir)" }
        return "SELECT \(columnList) FROM \(table.sql) AS t\(condition)" + (order.isEmpty ? "" : " ORDER BY " + order.joined(separator: ", "))
            + " LIMIT \(Self.size + 1) OFFSET \(page * Self.size)"
    }

    /// Gives up after two seconds; the caller then shows an estimate.
    var countSQL: String { "SELECT /*+ MAX_EXECUTION_TIME(2000) */ COUNT(*) FROM \(table.sql) AS t\(condition)" }
}

extension Connection {
    /// Values in use in a column, to choose from. It looks at the first rows only, so it is quick on any table.
    func sample(_ t: TableRef, _ column: String) throws -> [String] {
        let r = try rows("SELECT /*+ MAX_EXECUTION_TIME(1000) */ DISTINCT v FROM (SELECT \(SQL.ident(column)) AS v FROM \(t.sql) LIMIT 10000) AS x WHERE v IS NOT NULL ORDER BY v LIMIT 300")
        return (0..<r.count).compactMap { r.text($0, 0) }
    }

    /// The whole row, long values included.
    func fullRow(_ t: TableRef, _ shape: TableShape, where key: String) throws -> ResultSet {
        let list = shape.columns.map { SQL.ident($0.name) }.joined(separator: ", ")
        return try rows("SELECT \(list) FROM \(t.sql) WHERE \(key) LIMIT 1")
    }

    /// Changes one cell. Returns the old value, for undo.
    func update(_ t: TableRef, _ column: ColumnInfo, to value: NewValue, where key: String) throws -> (old: Bytes?, meta: Column) {
        let before = try rows("SELECT \(SQL.ident(column.name)) FROM \(t.sql) WHERE \(key) LIMIT 1")
        guard before.count == 1 else { throw DBError(message: "This row no longer exists. Refresh to see the current data.") }
        let meta = before.columns[0]
        let done = try query("UPDATE \(t.sql) SET \(SQL.ident(column.name)) = \(value.sql(column, meta)) WHERE \(key) LIMIT 1")
        guard done.first?.affected == 1 else { throw DBError(message: "This row no longer exists. Refresh to see the current data.") }
        return (before.bytes(0, 0), meta)
    }

    /// Returns the new AUTO_INCREMENT id, or 0.
    func insert(_ t: TableRef, _ values: [(ColumnInfo, NewValue)]) throws -> UInt64 {
        let any = Column(name: "", type: 253, charset: 45)
        let names = values.map { SQL.ident($0.0.name) }.joined(separator: ", ")
        let list = values.map { $0.1.sql($0.0, any) }.joined(separator: ", ")
        return try query("INSERT INTO \(t.sql) (\(names)) VALUES (\(list))").first?.insertID ?? 0
    }

    /// Deletes all of these rows or none of them.
    func delete(_ t: TableRef, where keys: [String]) throws {
        try query("START TRANSACTION")
        do {
            var at = 0
            while at < keys.count {
                let part = keys[at..<min(at + 500, keys.count)]
                try query("DELETE FROM \(t.sql) WHERE \(part.map { "(\($0))" }.joined(separator: " OR "))")
                at += part.count
            }
            try query("COMMIT")
        } catch {
            _ = try? query("ROLLBACK")
            throw error
        }
    }
}
