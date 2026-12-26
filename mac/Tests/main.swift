import Foundation

// Core tests. Run them with ./build.sh test; the ones that need MySQL use DBFRIEND_TEST_PORT and the
// accounts in ../shared/tests/seed.sql.
var passed = 0, failed = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { passed += 1 } else { failed += 1; print("FAIL line \(line): \(what)") }
}
func equal<T: Equatable>(_ a: T, _ b: T, _ what: String = "", line: Int = #line) { check(a == b, "\(what) got \(a), want \(b)", line: line) }
func fails(_ what: String, code: Int? = nil, line: Int = #line, _ body: () throws -> Void) {
    do { try body(); check(false, "\(what): no error", line: line) }
    catch { check(code == nil || (error as? DBError)?.code == code, "\(what): \(error)", line: line) }
}
func texts(_ s: String) -> [String] { SQL.split(s).map(\.text) }
/// The file reader must cut a script exactly like the editor does, whatever the size of the pieces it reads.
func sameInFile(_ sql: String, line: Int = #line) {
    let f = FileManager.default.temporaryDirectory.appendingPathComponent("dbfriend-split-\(getpid()).sql"); defer { try? FileManager.default.removeItem(at: f) }
    do {
        try Data(sql.utf8).write(to: f)
        for chunk in [1, 7, 70, 1 << 20] {
            let r = try ScriptFile(f, chunk: chunk); var got: [String] = []
            while let s = try r.next() { got.append(String(decoding: s.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) }
            equal(got, texts(sql), "pieces of \(chunk)", line: line)
        }
    } catch { check(false, "\(error)", line: line) }
}
for s in ["", ";;", "SELECT 1", "SELECT 1;\nSELECT 'a;b\\'c' ; SELECT \"x\"\"y;\", `a``;b`;", "SELECT /* ; */ 1; SELECT 2--1; SELECT 'đ😀;';",
          "/*!40101 SET NAMES utf8mb4 */;\nSELECT 3", "DELIMITER $$\nCREATE PROCEDURE p() BEGIN SELECT 1; END$$\ndelimiter ;\nSELECT 5;", "SELECT 'open; text",
          "INSERT INTO t VALUES ('" + String(repeating: "x;", count: 200) + "');\nSELECT 1;"] { sameInFile(s) }

equal(SQL.ident("a`b"), "`a``b`")
equal(SQL.string("it's \\ \n"), "'it\\'s \\\\ \\n'")
equal(texts("select 1; select ';' ; -- x;\n select `a;b`"), ["select 1", "select ';'", "-- x;\n select `a;b`"])
equal(texts("/* only */ ; # c"), [])
equal(texts("/*!40101 SET x=1 */;"), ["/*!40101 SET x=1 */"])
equal(texts("DELIMITER $$\ncreate procedure p() begin select 1; end$$\nDELIMITER ;\nselect 2"), ["create procedure p() begin select 1; end", "select 2"])
equal(texts("select 'a\\';b'; select 2"), ["select 'a\\';b'", "select 2"])
equal(texts("select 1--1; select 2"), ["select 1--1", "select 2"])
equal(texts("select 'open"), ["select 'open"])
let script = "select 1;\n\nselect 'é😀';\nselect 3"
equal(SQL.statement(at: 3, in: script)?.text, "select 1")
equal(SQL.statement(at: 10, in: script)?.text, "select 1")
equal(SQL.statement(at: 13, in: script)?.text, "select 'é😀'")
equal(SQL.statement(at: (script as NSString).length, in: script)?.text, "select 3")
equal(SQL.firstWord(" -- x\n (select 1)"), "SELECT")
equal(SQL.literal(typed: "0xZZ", type: "blob"), "'0xZZ'")
equal(SQL.literal(typed: "0x0aFF", type: "blob"), "0x0aFF")
equal(SQL.literal(typed: "0x0a", type: "varchar(9)"), "'0x0a'")
equal(SQL.literal(typed: "5", type: "bit(8)"), "5")
equal(ColumnInfo(type: "enum('a','it''s','c,d')").choices, ["a", "it's", "c,d"])
// Cases that every version of the app must pass
func cases(_ name: String) -> Any { try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "../shared/tests/cases/\(name).json"))) }
let typed = cases("filter") as! [String: Any]
let cols = (typed["columns"] as! [[String: String]]).map { ColumnInfo(name: $0["name"]!, type: $0["type"]!) }
for c in typed["cases"] as! [[String: String]] {
    let want: Filter.Typed = switch c["result"] {
    case "condition": .condition(Filter(column: c["column"]!, op: c["op"]!, value: c["value"]!))
    case "unfinished": .unfinished
    default: .text
    }
    equal(Filter.typed(c["typed"]!, cols), want)
}
for c in cases("value") as! [[String: Any]] {
    let text = c["in"] as! String, d = Decoded(text)
    equal(d.map { Decoded.compact($0.root.json) }, c["json"] as? String)
    if let d { equal(d.broken, c["broken"] as! Bool) } else { check(c["json"] is NSNull, "not data: \(text.prefix(30))") }
}
check(Decoded(String(repeating: "[", count: 5000)) == nil, "too deep")
equal(Decoded(#" {"z": [1.50, -2e3, {}], "a": "\u00e9\ud83d\ude00\n\/", "a": null} "#)?.root.json, "{\n  \"z\": [\n    1.50,\n    -2e3,\n    {}\n  ],\n  \"a\": \"é😀\\n/\",\n  \"a\": null\n}")
equal(Decoded.pretty(#"{"u":"\u00e9","n":[]}"#)?.0, "{\n  \"u\": \"\\u00e9\",\n  \"n\": []\n}"); equal(Decoded.compact("{ \"a b\" : [ 1 , 2 ] }"), #"{"a b":[1,2]}"#)
let inner = Decoded(#"a:1:{s:1:"j";s:9:"{"k":[1]}";}"#)!.root.children[0]; equal(inner.nested?.format, .json); equal(inner.items.first?.key, "k")
do { let big = "a:200000:{" + (0..<200000).map { "i:\($0);s:5:\"value\";" }.joined() + "}", t = Date(); equal(Decoded(big)?.root.children.count, 200000); print("decoded \(big.utf8.count / 1_000_000) MB in \(Int(Date().timeIntervalSince(t) * 1000)) ms") }

equal(Filter(column: "n", op: "contains", value: "50%_\\").sql([]), "t.`n` LIKE '%50\\\\%\\\\_\\\\\\\\%'")
var csv = Bytes()
let rs = ResultSet([Column(name: "a", type: 253, charset: 45), Column(name: "b", type: 253, charset: 45)])
rs.append([Bytes("x,\"y\"".utf8), nil]); rs.append([[], Bytes("é".utf8)])
Export.appendCSV(rs, to: &csv)
equal(String(decoding: csv, as: UTF8.self), "\"x,\"\"y\"\"\",\r\n\"\",é\r\n")
rs.removeLast(from: 1); rs.append([Bytes("z".utf8), nil])
equal(rs.text(1, 0), "z"); equal(rs.text(1, 1), nil); equal(rs.count, 2)
let long = ResultSet([Column(name: "a", type: 253, charset: 45)])
long.append([Bytes(String(repeating: "é", count: 400).utf8)]); long.append([Bytes(("a" + String(repeating: "é", count: 400)).utf8)])
check(!long.preview(0, 0)!.contains("\u{FFFD}") && !long.preview(1, 0)!.contains("\u{FFFD}"), "preview cuts between characters")

if let port = ProcessInfo.processInfo.environment["DBFRIEND_TEST_PORT"].flatMap(Int.init) {
    func login(_ u: String = "native", _ p: String = "natpw", _ db: String = "dbf_shop") -> Login { Login(port: port, user: u, password: p, database: db) }
    do {
        for (u, p) in [("native", "natpw"), ("sha2", "sha2pw"), ("sha2", "sha2pw")] {
            equal(try Connection(login(u, p), purpose: .app).rows("SELECT CURRENT_USER()").text(0, 0), "\(u)@%")
        }
        for u in ["native", "sha2"] { fails("wrong password", code: 1045) { _ = try Connection(login(u, "nope"), purpose: .app) } }
        fails("closed port") { _ = try Connection(Login(port: 1), purpose: .app) }

        let c = try Connection(login(), purpose: .app)
        try c.query("DROP DATABASE IF EXISTS dbf_tmp"); try c.query("CREATE DATABASE dbf_tmp"); try c.query("USE dbf_tmp")
        // Values, empty and NULL, large packets
        let r = try c.rows("SELECT 1, NULL, '', 'Chị 😀', x'00ff', b'101', 1.50, JSON_OBJECT('a', 1)")
        equal(r.columns.indices.map { r.text(0, $0) }, ["1", nil, "", "Chị 😀", "0x00FF", "0x05", "1.50", "{\"a\": 1}"])
        try c.query("CREATE TABLE big (id INT PRIMARY KEY, v LONGTEXT, b LONGBLOB)")
        try c.query("INSERT INTO big VALUES (1, REPEAT('é', 1500000), REPEAT(x'00FF', 1000000))")
        equal(try c.rows("SELECT v FROM big").text(0, 0)?.count, 1_500_000)
        try c.query("SET GLOBAL max_allowed_packet = 67108864")
        let wide = try Connection(login(), purpose: .app)
        for n in [0xFFFFFF - 5, 0xFFFFFF - 4, 0xFFFFFF, 0xFFFFFF + 9, 34_000_000] {
            equal(try wide.rows("SELECT REPEAT('x', \(n)), 7").text(0, 1), "7", "packet of \(n)")
        }
        equal(try wide.rows("SELECT LENGTH('\(String(repeating: "x", count: 17_000_000))')").text(0, 0), "17000000", "sending a large packet")
        equal(try wide.rows("SELECT 'after'").text(0, 0), "after")
        // Limits
        let cap = try c.query("WITH RECURSIVE n AS (SELECT 1 i UNION ALL SELECT i+1 FROM n WHERE i < 1000) SELECT a.i FROM n a, n b, n c", maxRows: 5000)[0]
        check(cap.truncated && cap.result?.count == 5000, "row limit")
        equal(try c.rows("SELECT 'usable'").text(0, 0), "usable", "after a stopped query")
        // Several results from CALL
        try c.query("CREATE PROCEDURE p() BEGIN SELECT 1; SELECT 2, 3; END")
        equal(try c.query("CALL p()").map { $0.result?.columns.count ?? 0 }, [1, 2, 0])
        fails("syntax", code: 1064) { try c.query("SELEC 1") }
        equal(try c.rows("SELECT 'ok'").text(0, 0), "ok", "after an error")
        // Backslash safety under NO_BACKSLASH_ESCAPES
        try c.query("SET GLOBAL sql_mode = CONCAT(@@GLOBAL.sql_mode, ',NO_BACKSLASH_ESCAPES')")
        let s = try Connection(login(), purpose: .app)
        try c.query("SET GLOBAL sql_mode = REPLACE(@@GLOBAL.sql_mode, 'NO_BACKSLASH_ESCAPES', '')")
        for t in ["\\", "\\' OR 1=1 -- ", "'", "\u{0}\n\r\u{1A}\"", "%_"] { equal(try s.rows("SELECT \(SQL.string(t))").text(0, 0), t) }

        // Catalog
        check(try c.databases().contains("dbf_shop"), "databases")
        let tables = try c.tables("dbf_shop")
        equal(tables.filter(\.isView).map(\.name), ["v_paid"]); check(tables.contains { $0.name == "we`ird tbl" }, "odd name")
        let orders = try c.shape("dbf_shop", "orders")
        equal(orders.key, ["id"]); equal(orders.columns.first { $0.name == "status" }?.choices, ["new", "paid"])
        equal(try c.shape("dbf_shop", "we`ird tbl").key, [])

        // Browse, filter, sort, cut
        try c.query("CREATE TABLE t (id INT AUTO_INCREMENT PRIMARY KEY, n INT, s VARCHAR(50), body TEXT, bin VARBINARY(9), f BIT(4), d DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP, g INT AS (n * 2) STORED, e VARCHAR(20) NOT NULL DEFAULT 'a\\'b' COMMENT 'it''s')")
        try c.query("INSERT INTO t (n, s, body, bin, f) WITH RECURSIVE x AS (SELECT 1 i UNION ALL SELECT i+1 FROM x WHERE i < 1000) SELECT i % 7, CONCAT('row ', i), REPEAT('é', i), UNHEX(HEX(i)), i % 16 FROM x")
        try c.query("INSERT INTO t (n, s, body, bin, f) SELECT n, s, body, bin, f FROM t")
        let ref = TableRef(db: "dbf_tmp", name: "t"), shape = try c.shape("dbf_tmp", "t")
        var q = PageRequest(table: ref, shape: shape)
        equal(try c.rows(q.sql).count, 1001)
        q.sort = ("n", false); q.page = 1
        equal(try c.rows(q.sql).count, 1000)
        q.page = 0; q.filters = [Filter(column: "s", op: "ends with", value: "w 77"), Filter(column: "n", op: "in list", value: "0, 1")]
        let hit = try c.rows(q.sql)
        equal(hit.count, 2); equal(hit.text(0, "body")?.count, 77); equal(try c.rows(q.countSQL).text(0, 0), "2")
        q.filters = []; q.search = Filter(op: "contains", value: "w 77"); check(try c.rows(q.sql).count > 0, "search every column"); q.search = Filter(op: "contains", value: "no such é"); equal(try c.rows(q.sql).count, 0); q.search = nil
        q.filters = [Filter(column: "id", op: "between", value: "3 and 5")]; equal(try c.rows(q.sql).count, 3); q.filters.append(Filter(column: "id", op: "=", value: "9")); equal(try c.rows(q.sql).count, 0); q.any = true; equal(try c.rows(q.sql).count, 4); q.any = false
        q.filters = [Filter(op: Filter.custom, value: "id < 4 -- note")]; equal(try c.rows(q.sql).count, 3); q.filters = [Filter(column: "s", op: "matches regex", value: "^row 1$")]; equal(try c.rows(q.sql).count, 2); q.filters = [Filter(column: "id", op: "is empty")]; equal(try c.rows(q.sql).count, 0)
        q.filters = [Filter(column: "bin", op: "=", value: "0x31")]; equal(try c.rows(q.sql).count, 2)
        q.filters = [Filter(column: "id", op: "=", value: "500")]
        equal(try c.rows(q.sql).text(0, "body")?.count, 301, "long values are cut")
        equal(try c.fullRow(ref, shape, where: "id = 500").text(0, "body")?.count, 500)

        // Edit
        func col(_ n: String) -> ColumnInfo { shape.columns.first { $0.name == n }! }
        let e1 = try c.update(ref, col("s"), to: .text("it's \\ 😀"), where: "`id` = 1")
        equal(e1.old.map { String(decoding: $0, as: UTF8.self) }, "row 1")
        equal(try c.rows("SELECT s FROM t WHERE id = 1").text(0, 0), "it's \\ 😀")
        _ = try c.update(ref, col("s"), to: .raw(e1.old), where: "`id` = 1"); equal(try c.rows("SELECT s FROM t WHERE id = 1").text(0, 0), "row 1")
        let e2 = try c.update(ref, col("bin"), to: .text("0x00FF"), where: "`id` = 1"); equal(try c.rows("SELECT HEX(bin) FROM t WHERE id = 1").text(0, 0), "00FF")
        _ = try c.update(ref, col("bin"), to: .raw(e2.old), where: "`id` = 1"); equal(try c.rows("SELECT HEX(bin) FROM t WHERE id = 1").text(0, 0), "01")
        _ = try c.update(ref, col("f"), to: .text("9"), where: "`id` = 1"); equal(try c.rows("SELECT f FROM t WHERE id = 1").text(0, 0), "9")
        _ = try c.update(ref, col("n"), to: .null, where: "`id` = 1"); equal(try c.rows("SELECT n FROM t WHERE id = 1").text(0, 0), nil)
        _ = try c.update(ref, col("e"), to: .text("same"), where: "`id` = 1"); _ = try c.update(ref, col("e"), to: .text("same"), where: "`id` = 1")
        _ = try c.update(ref, col("e"), to: .useDefault, where: "`id` = 1"); equal(try c.rows("SELECT e FROM t WHERE id = 1").text(0, 0), "a'b")
        fails("bad number", code: 1366) { _ = try c.update(ref, col("n"), to: .text("abc"), where: "`id` = 1") }
        fails("missing row") { _ = try c.update(ref, col("n"), to: .text("1"), where: "`id` = 999999") }
        let id = try c.insert(ref, [(col("s"), .text("new")), (col("n"), .null)]); check(id > 1000, "insert id")
        try c.delete(ref, where: ["`id` = \(id)", "`id` = 2"]); equal(try c.rows("SELECT COUNT(*) FROM t WHERE id IN (2, \(id))").text(0, 0), "0")
        let shop = TableRef(db: "dbf_shop", name: "customers")
        fails("foreign key", code: 1451) { try c.delete(shop, where: ["`id` = 50", "`id` = 1"]) }
        equal(try c.rows("SELECT COUNT(*) FROM dbf_shop.customers WHERE id = 50").text(0, 0), "1", "a failed delete removes nothing")

        // Rewriting a column from what the server reports must change nothing
        try c.query("CREATE TABLE defs (a INT NOT NULL AUTO_INCREMENT PRIMARY KEY, b VARCHAR(9) COLLATE utf8mb4_bin DEFAULT 'x\\'y', c TIMESTAMP(3) NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3), d JSON DEFAULT (JSON_ARRAY('q')), e BIT(3) DEFAULT b'101', f ENUM('a','b''c') NOT NULL DEFAULT 'b''c' COMMENT 'hi \\\\ there', g TEXT, h DECIMAL(5,2) UNSIGNED DEFAULT '1.50', i VARCHAR(30) DEFAULT 'CURRENT_TIMESTAMP')")
        let before = try c.createStatement("dbf_tmp", "defs", view: false)
        for k in try c.shape("dbf_tmp", "defs").columns { try c.query("ALTER TABLE defs CHANGE \(SQL.ident(k.name)) \(ColumnDraft(k, tableCollation: "utf8mb4_0900_ai_ci").sql)") }
        equal(try c.createStatement("dbf_tmp", "defs", view: false), before)

        // Dump, then load into another database: every table must match
        try c.query("CREATE VIEW v AS SELECT id, s FROM t"); try c.query("CREATE TABLE f (x FLOAT, y DOUBLE, z DATE, p POINT)")
        try c.query("INSERT INTO f VALUES (1.5, 1e100, '2024-02-29', POINT(1, 2)), (NULL, NULL, NULL, NULL)")
        try c.query("INSERT INTO t (id, s, body) VALUES (999999, '', 'a;b\\nc''\\\\')")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dbfriend-test.sql"); defer { try? FileManager.default.removeItem(at: file) }
        try Export.dump(try Connection(login(), purpose: .app), "dbf_tmp", tables: try c.tables("dbf_tmp"), DumpOptions(), to: file, cancel: CancelFlag()) { _ in }
        try c.query("DROP DATABASE IF EXISTS dbf_copy"); try c.query("CREATE DATABASE dbf_copy")
        let l = try Connection(login("native", "natpw", "dbf_copy"), purpose: .script)
        for st in SQL.split(try String(contentsOf: file, encoding: .utf8)) { try l.query(st.text) }
        for t in ["big", "t", "defs", "f"] {
            equal(try c.rows("CHECKSUM TABLE dbf_copy.\(t)").text(0, 1), try c.rows("CHECKSUM TABLE dbf_tmp.\(t)").text(0, 1), "checksum of \(t)")
        }
        equal(try c.rows("SELECT COUNT(*) FROM dbf_copy.v").text(0, 0), try c.rows("SELECT COUNT(*) FROM dbf_tmp.t").text(0, 0))
        let stop = CancelFlag(); stop.set()
        fails("cancelled export") { try Export.dump(try Connection(login(), purpose: .app), "dbf_tmp", tables: try c.tables("dbf_tmp"), DumpOptions(), to: file, cancel: stop) { _ in } }
        check(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).allSatisfy { !$0.hasSuffix(".part") }, "no leftovers")

        // Import: the same dump, read from the file in pieces
        func load(_ text: String, _ cancel: CancelFlag = CancelFlag()) throws -> Import.Progress {
            try Data(text.utf8).write(to: file)
            return try Import.run(file, on: try Connection(login("native", "natpw", "dbf_copy"), purpose: .script), cancel: cancel) { _ in }
        }
        func one(_ sql: String) throws -> String? { try c.rows(sql).text(0, 0) }
        try Export.dump(try Connection(login(), purpose: .app), "dbf_tmp", tables: try c.tables("dbf_tmp"), DumpOptions(), to: file, cancel: CancelFlag()) { _ in }
        try c.query("DROP DATABASE dbf_copy"); try c.query("CREATE DATABASE dbf_copy")
        let whole = try Import.run(file, on: try Connection(login("native", "natpw", "dbf_copy"), purpose: .script), cancel: CancelFlag()) { _ in }
        check(whole.done == whole.size && whole.statements > 5, "import progress")
        for t in ["big", "t", "defs", "f"] {
            equal(try c.rows("CHECKSUM TABLE dbf_copy.\(t)").text(0, 1), try c.rows("CHECKSUM TABLE dbf_tmp.\(t)").text(0, 1), "imported checksum of \(t)")
        }
        _ = try load("CREATE TABLE i (id INT PRIMARY KEY, b BLOB);\n/*!40101 SET NAMES utf8mb4 */;\n/* only a comment */;\nDELIMITER $$\nCREATE PROCEDURE pr() BEGIN SELECT 1; SELECT 2; END$$\nDELIMITER ;\nINSERT INTO i VALUES (1, 'a;b'), (2, 'c\\';--')")
        equal(try one("SELECT COUNT(*) FROM dbf_copy.i"), "2", "last statement without a semicolon")
        equal(try one("SELECT COUNT(*) FROM information_schema.routines WHERE routine_schema = 'dbf_copy'"), "1", "procedure")
        do { _ = try load("INSERT INTO i VALUES (3, '');\n\nINSERT INTO i VALUES (3, '');\nINSERT INTO i VALUES (4, '');"); check(false, "duplicate key") }
        catch { check(error.localizedDescription.hasPrefix("Line 3: Duplicate"), "line of the error: \(error.localizedDescription)") }
        equal(try one("SELECT COUNT(*) FROM dbf_copy.i"), "3", "what ran before the error stays, the rest doesn't run")
        _ = try load("SET AUTOCOMMIT = 0;\nSTART TRANSACTION;\nINSERT INTO i VALUES (5, '');\nCOMMIT;")
        equal(try one("SELECT COUNT(*) FROM dbf_copy.i"), "4", "a phpMyAdmin dump commits")
        fails("no COMMIT at the end") { _ = try load("START TRANSACTION;\nINSERT INTO i VALUES (6, '');") }
        equal(try one("SELECT COUNT(*) FROM dbf_copy.i"), "4", "an unfinished transaction is dropped")
        fails("stopped import") { _ = try load("INSERT INTO i VALUES (7, '');", stop) }
        try Data([0x1F, 0x8B, 8, 0]).write(to: file); fails("gzip") { _ = try ScriptFile(file) }
        // Bytes that aren't UTF-8 arrive unchanged
        try Data(Bytes("INSERT INTO i VALUES (8, _binary '".utf8) + [0xFF, 0x80, 0xC3] + Bytes("');".utf8)).write(to: file)
        _ = try Import.run(file, on: try Connection(login("native", "natpw", "dbf_copy"), purpose: .script), cancel: CancelFlag()) { _ in }
        equal(try one("SELECT HEX(b) FROM dbf_copy.i WHERE id = 8"), "FF80C3", "raw bytes")

        // Sessions: cancel, reconnect, lost transaction
        let ses = Session(login(), purpose: .script)
        func wait<T>(_ body: @escaping (Connection) throws -> T) -> Result<T, Error> {
            var got: Result<T, Error>?
            ses.run(body) { got = $0 }
            while got == nil { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
            return got!
        }
        let tid = try wait { $0.threadID }.get()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { ses.cancel() }
        let t0 = Date(); _ = wait { try $0.query("SELECT SLEEP(20)") }; check(Date().timeIntervalSince(t0) < 3, "Stop")
        try c.query("KILL \(tid)"); usleep(200_000)
        check(try wait { $0.threadID }.get() != tid, "reconnects")
        let t2 = try wait { c in try c.query("START TRANSACTION"); return c.threadID }.get(); try c.query("KILL \(t2)"); usleep(200_000)
        if case .success = wait({ try $0.query("COMMIT") }) { check(false, "a lost transaction must not look committed") } else { passed += 1 }

        // Speed
        let t3 = Date(); let many = try c.rows("SELECT a.id, a.s, a.n, a.d FROM t a JOIN (SELECT id FROM t LIMIT 100) b")
        print("read \(many.count) rows in \(Int(Date().timeIntervalSince(t3) * 1000)) ms")
        try c.query("DROP DATABASE dbf_tmp"); try c.query("DROP DATABASE dbf_copy")
    } catch { failed += 1; print("FAIL: \(error)") }
} else { print("DBFRIEND_TEST_PORT is not set: tests that need MySQL were skipped") }
print("\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
