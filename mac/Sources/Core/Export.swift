import Foundation

/// Writes to a temporary file next to the target and moves it into place only when complete.
final class FileOutput {
    private let target: URL, temp: URL
    private let handle: FileHandle
    var buffer = Bytes()

    init(_ target: URL) throws {
        self.target = target
        temp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString.prefix(8)).part")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw DBError(message: "Can't write to \(target.deletingLastPathComponent().path)") }
        handle = try FileHandle(forWritingTo: temp)
    }
    func put(_ s: String) { buffer += Bytes(s.utf8) }
    func flush(over n: Int = 0) throws {
        if buffer.count > n { try handle.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true) }
    }
    func finish() throws {
        try flush()
        try handle.close()
        if FileManager.default.fileExists(atPath: target.path) { _ = try FileManager.default.replaceItemAt(target, withItemAt: temp) }
        else { try FileManager.default.moveItem(at: temp, to: target) }
    }
    func discard() {
        try? handle.close()
        try? FileManager.default.removeItem(at: temp)
    }
}

final class CancelFlag {
    private let lock = NSLock()
    private var on = false
    var isSet: Bool { lock.withLock { on } }
    func set() { lock.withLock { on = true } }
    func check() throws { if isSet { throw CancellationError() } }
}

struct DumpOptions { var structure = true; var data = true; var drop = true }

enum Export {
    static func appendCSV(_ set: ResultSet, to out: inout Bytes) {
        for r in 0..<set.count {
            for c in set.columns.indices {
                if c > 0 { out.append(44) }
                // NULL is an empty field and an empty text is "", so the two stay different.
                guard let v = set.bytes(r, c) else { continue }
                appendField(set.columns[c].isBinary || set.columns[c].isBit ? Bytes(ResultSet.text(v, set.columns[c]).utf8) : v, to: &out)
            }
            out += [13, 10]
        }
    }

    static func appendField(_ v: Bytes, to out: inout Bytes) {
        guard v.isEmpty || v.contains(where: { $0 == 34 || $0 == 44 || $0 == 10 || $0 == 13 }) else { out += v; return }
        out.append(34)
        for b in v { if b == 34 { out.append(34) }; out.append(b) }
        out.append(34)
    }

    static func appendHeader(_ names: [String], to out: inout Bytes) {
        for (i, n) in names.enumerated() {
            if i > 0 { out.append(44) }
            appendField(Bytes(n.utf8), to: &out)
        }
        out += [13, 10]
    }

    /// The result of `sql` as CSV.
    static func csv(_ c: Connection, _ sql: String, names: [String], to url: URL, cancel: CancelFlag, progress: @escaping (Int) -> Void) throws {
        let out = try FileOutput(url)
        do {
            appendHeader(names, to: &out.buffer)
            var n = 0
            try c.query(sql, onBatch: { set in
                try cancel.check()
                appendCSV(set, to: &out.buffer)
                try out.flush()
                n += set.count
                progress(n)
            })
            try out.finish()
        } catch { out.discard(); throw error }
    }

    static func dump(_ c: Connection, _ db: String, tables: [TableInfo], _ o: DumpOptions, to url: URL, cancel: CancelFlag, progress: @escaping (Int) -> Void) throws {
        let out = try FileOutput(url)
        do {
            // One snapshot for all tables, and times in UTC so the file means the same on any server.
            try c.query("SET SESSION time_zone = '+00:00'")
            try c.query("SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ")
            try c.query("START TRANSACTION WITH CONSISTENT SNAPSHOT")
            out.put("""
            -- dbfriend export of \(db.replacingOccurrences(of: "\n", with: " "))
            -- MySQL \(c.version)

            SET NAMES utf8mb4;
            SET @old_time_zone = @@time_zone, time_zone = '+00:00';
            SET @old_sql_mode = @@sql_mode, sql_mode = 'NO_AUTO_VALUE_ON_ZERO';
            SET @old_foreign_key_checks = @@foreign_key_checks, foreign_key_checks = 0;
            SET @old_unique_checks = @@unique_checks, unique_checks = 0;


            """)
            var n = 0
            for t in tables where !t.isView {
                try cancel.check()
                let ref = TableRef(db: db, name: t.name), name = SQL.ident(t.name)
                if o.structure {
                    if o.drop { out.put("DROP TABLE IF EXISTS \(name);\n") }
                    out.put(try c.createStatement(db, t.name, view: false) + ";\n\n")
                }
                guard o.data else { continue }
                let columns = try c.shape(db, t.name).columns.filter { !$0.isGenerated }.map { SQL.ident($0.name) }.joined(separator: ", ")
                let head = Bytes("INSERT INTO \(name) (\(columns)) VALUES\n".utf8)
                // Statements stay near 1 MB, well under max_allowed_packet.
                var size = 0
                try c.query("SELECT \(columns) FROM \(ref.sql)", onBatch: { set in
                    try cancel.check()
                    for r in 0..<set.count {
                        let before = out.buffer.count
                        out.buffer += size == 0 ? head : [44, 10]
                        out.buffer.append(40)
                        for i in set.columns.indices {
                            if i > 0 { out.buffer += [44, 32] }
                            SQL.append(set.bytes(r, i), set.columns[i], to: &out.buffer)
                        }
                        out.buffer.append(41)
                        size += out.buffer.count - before
                        if size > 1_000_000 { out.buffer += [59, 10]; size = 0 }
                    }
                    try out.flush(over: 1 << 20)
                    n += set.count
                    progress(n)
                })
                if size > 0 { out.buffer += [59, 10] }
                out.put("\n")
            }
            for t in tables where t.isView && o.structure {
                if o.drop { out.put("DROP VIEW IF EXISTS \(SQL.ident(t.name));\n") }
                // SHOW CREATE VIEW leaves the database name out only when it is the current one.
                out.put(try c.createStatement(db, t.name, view: true).replacingOccurrences(of: SQL.ident(db) + ".", with: "") + ";\n\n")
            }
            out.put("""
            SET unique_checks = @old_unique_checks, foreign_key_checks = @old_foreign_key_checks;
            SET sql_mode = @old_sql_mode, time_zone = @old_time_zone;

            """)
            try c.query("COMMIT")
            try out.finish()
        } catch {
            out.discard()
            c.close()
            throw error
        }
    }
}
