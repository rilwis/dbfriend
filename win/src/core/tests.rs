use super::mysql::{cancel, Connection, Login};
use super::file::{self, Content, Script};
use super::table::{self, ColumnDraft, ColumnInfo, DefaultKind, Filter, Request, Typed, OPERATORS};
use super::{sql, value};
use std::sync::atomic::AtomicBool;
use serde_json::Value;

fn cases(name: &str) -> Value {
    serde_json::from_str(&std::fs::read_to_string(format!("../shared/tests/cases/{name}.json")).unwrap()).unwrap()
}

#[test]
fn conditions() {
    let all = cases("filter");
    let text = |v: &Value| v.as_str().unwrap().to_string();
    let columns: Vec<_> = all["columns"].as_array().unwrap().iter().map(|c| ColumnInfo { name: text(&c["name"]), kind: text(&c["type"]), ..Default::default() }).collect();
    for c in all["cases"].as_array().unwrap() {
        let got = match Filter::typed(c["typed"].as_str().unwrap(), &columns) {
            Typed::Text => "text".into(),
            Typed::Unfinished => "unfinished".into(),
            Typed::Condition(f) => format!("condition {} {} {}", f.column, f.op, f.value),
        };
        let want = if c["result"] == "condition" { format!("condition {} {} {}", text(&c["column"]), text(&c["op"]), text(&c["value"])) } else { text(&c["result"]) };
        assert_eq!(got, want, "{}", c["typed"]);
    }
    // Letters that change length in lower case must not break the search field.
    for s in ["İ", "post_İd = 1", "k between İ and é", "é", "k = '"] {
        Filter::typed(s, &columns);
    }
}

#[test]
fn values() {
    for c in cases("value").as_array().unwrap() {
        let got = value::decode(c["in"].as_str().unwrap());
        assert_eq!(got.as_ref().map(|d| value::layout(&d.text, false)), c["json"].as_str().map(String::from), "{}", c["in"]);
        if let Some(d) = got {
            assert_eq!(d.broken, c["broken"].as_bool().unwrap(), "{}", c["in"]);
        }
    }
}

#[test]
fn scripts() {
    let split = |s: &str| sql::split(s).into_iter().map(|r| s[r].to_string()).collect::<Vec<_>>();
    assert_eq!(split("DELIMITER $$\ncreate procedure p() begin select 1; end$$\nDELIMITER ;\nselect 2"), ["create procedure p() begin select 1; end", "select 2"]);
    assert_eq!(split("select ';' ; -- a;b\n/* c; */ select `;`, \"\\\";\";; # end"), ["select ';'", "-- a;b\n/* c; */ select `;`, \"\\\";\""]);
    assert_eq!(split("/* only a comment */;/*!40101 SET NAMES utf8mb4 */;"), ["/*!40101 SET NAMES utf8mb4 */"]);
    for s in ["", ";", "'", "/*", "'\\", "é", "select 'open; text"] {
        split(s);
    }
    assert_eq!(sql::statement_at(12, "select 1;\nselect 2;\nselect 3"), Some(10..18));
    assert_eq!([0, 1, 2, 4, 5, 9].map(|n| sql::offset("aé😀b", n)), [0, 1, 3, 7, 8, 8]);
}

#[test]
fn files() {
    let text = "\u{FEFF}-- c;\nselect ';', \"a\\\";\" ;;\n/* only */;/*!40101 SET x */;\nDELIMITER $$\ncreate p begin select 1; end$$\ndelimiter ;\n# x;\nselect `;`, 'it''s'\n, 2 -- end;";
    let want = [("select ';', \"a\\\";\"", 2), ("/*!40101 SET x */", 3), ("create p begin select 1; end", 5), ("select `;`, 'it''s'\n, 2 -- end;", 8)];
    for chunk in [1, 3, 64, 1 << 20] {
        let mut s = Script::new(text.as_bytes(), chunk).unwrap();
        for (sql, line) in want {
            assert_eq!(s.next().unwrap().map(|(s, l)| (String::from_utf8(s).unwrap(), l)), Some((sql.into(), line)), "{chunk}");
        }
        assert!(s.next().unwrap().is_none() && s.done() == text.len() as u64);
    }
    for (bytes, word) in [(&b"\x1F\x8B123"[..], "compressed"), (b"\xFF\xFEa\0", "UTF-16")] {
        assert!(Script::new(bytes, 9).err().unwrap().contains(word));
    }
    for s in ["", ";", "'", "/*", "DELIMITER", "delimiter $$", "\\"] {
        let mut s = Script::new(s.as_bytes(), 2).unwrap();
        while s.next().unwrap().is_some() {}
    }
    assert_eq!(["/* a */ (select 1)", "", "'x' y", "DROP x"].map(sql::first_word), ["select", "", "", "DROP"]);
}

/// Needs the throwaway server of mac/README.md, with shared/tests/seed.sql.
#[test]
fn server() {
    let Some(port) = std::env::var("DBFRIEND_TEST_PORT").ok().and_then(|p| p.parse().ok()) else {
        return println!("DBFRIEND_TEST_PORT is not set: the test with MySQL was skipped");
    };
    let login = |user: &str, password: &str| Login { host: "localhost".into(), port, user: user.into(), password: password.into(), database: "dbf_shop".into() };
    let mut c = Connection::open(&login("native", "natpw")).unwrap();
    // Without a cached password the server asks for it sealed with its key, then it takes the short way.
    c.query("FLUSH PRIVILEGES").unwrap();
    for _ in 0..2 {
        assert_eq!(Connection::open(&login("sha2", "sha2pw")).unwrap().rows("SELECT CURRENT_USER()").unwrap().text(0, 0).unwrap(), "sha2@%");
    }
    c.query("FLUSH PRIVILEGES").unwrap();
    for user in ["native", "sha2"] {
        assert!(Connection::open(&login(user, "nope")).err().unwrap().contains("1045"));
    }
    assert!(Connection::open(&Login { port: 1, ..login("native", "") }).err().unwrap().contains("Is it running?"));

    assert!(table::databases(&mut c).unwrap().contains(&"dbf_shop".into()));
    let tables = table::tables(&mut c, "dbf_shop").unwrap();
    assert!(tables.iter().any(|t| t.name == "v_paid" && t.is_view) && tables.iter().any(|t| t.name == "customers" && !t.is_view));

    c.query("DROP TABLE IF EXISTS w").unwrap();
    c.query("CREATE TABLE w (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(50), body LONGTEXT, raw BLOB, flags BIT(8), g INT AS (LENGTH(name)), e DECIMAL(9,2) DEFAULT 1.5) CHARSET utf8mb4").unwrap();
    let mut q = Request { db: "dbf_shop".into(), table: "w".into(), shape: table::shape(&mut c, "dbf_shop", "w").unwrap(), ..Default::default() };
    assert!(q.shape.key == ["id"] && q.shape.columns[5].generated && !q.shape.columns[6].generated);
    let long = "đ".repeat(1000);
    let id = q.insert(&mut c, &[(1, Some("it's \\ \"x\" 😀\n2".into())), (2, Some(long.clone())), (3, Some("0x00FF".into())), (4, Some("5".into()))]).unwrap();
    assert_eq!(id, 1);
    assert_eq!(q.insert(&mut c, &[(1, None)]).unwrap(), 2);
    let r = c.rows(&q.sql()).unwrap();
    assert_eq!((r.len(), r.text(0, 1).unwrap().as_str(), r.preview(0, 1).unwrap().as_str()), (2, "it's \\ \"x\" 😀\n2", "it's \\ \"x\" 😀 2"));
    assert_eq!((r.text(0, 3).unwrap().as_str(), r.text(0, 4).unwrap().as_str(), r.text(1, 1), r.text(1, 6).unwrap().as_str()), ("0x00FF", "5", None, "1.50"));
    assert_eq!(r.text(0, 2).unwrap().chars().count(), table::LONG + 1);
    let key = q.key(&r, 0).unwrap();
    assert_eq!(q.value(&mut c, 2, &key).unwrap().unwrap(), long);
    q.update(&mut c, 1, Some("Đổi"), &key).unwrap();
    q.update(&mut c, 1, Some("Đổi"), &key).unwrap(); // the same value again is not a missing row
    let undo = q.update(&mut c, 6, None, &key).unwrap();
    assert_eq!((undo.column, undo.old.as_deref()), (6, Some("1.50")));
    assert_eq!((q.value(&mut c, 1, &key).unwrap().unwrap().as_str(), q.value(&mut c, 6, &key).unwrap()), ("Đổi", None));
    // A change of the key itself can be undone too, and the old key no longer finds the row.
    let undo = q.update(&mut c, 0, Some("99"), &key).unwrap();
    assert!(q.update(&mut c, 1, None, &key).err().unwrap().contains("no longer exists"));
    assert!(q.delete(&mut c, &[undo.key.clone(), key.clone()]).is_err());
    assert_eq!(q.row(&mut c, &undo.key).unwrap().text(0, 0).unwrap(), "99");
    q.update(&mut c, undo.column, undo.old.as_deref(), &undo.key).unwrap();
    assert_eq!(c.rows(&q.count_sql()).unwrap().text(0, 0).unwrap(), "2"); // all or none
    q.delete(&mut c, &[key]).unwrap();
    assert_eq!(c.rows(&q.count_sql()).unwrap().text(0, 0).unwrap(), "1");
    c.query("DROP TABLE w").unwrap();

    // Every condition runs, in one column and in all of them.
    q = Request { table: "customers".into(), shape: table::shape(&mut c, "dbf_shop", "customers").unwrap(), sort: Some(("name".into(), false)), ..q };
    let mut count = |typed: &str| {
        let filter = match Filter::typed(typed, &q.shape.columns) {
            Typed::Condition(f) => f,
            _ => Filter::text(typed),
        };
        q.filter = Some(filter);
        c.rows(&q.sql()).unwrap_or_else(|e| panic!("{typed}: {e}")).len()
    };
    for (typed, n) in [("id = 1", 1), ("id in 1,2,3", 3), ("id between 1 and 9", 9), ("id != 1", 102), ("note is null", 101), ("note is not null", 2), ("note is empty", 102), ("note is not empty", 1), ("name: nguyễn", 1), ("User 1", 11), ("100%", 0), ("id >= 100", 4), ("it's", 1)] {
        assert_eq!(count(typed), n, "{typed}");
    }

    // Every operator runs, joined with and / or.
    q.filter = None;
    let filter = |column: &str, op: &'static str, value: &str| Filter { column: column.into(), op, value: value.into() };
    for op in OPERATORS {
        for column in ["id", "name"] {
            q.conditions = vec![filter(column, op, "1")];
            c.rows(&q.sql()).unwrap_or_else(|e| panic!("{column} {op}: {e}"));
        }
    }
    let mut both = |list: Vec<Filter>, any| {
        (q.conditions, q.any) = (list, any);
        c.rows(&q.sql()).unwrap().len()
    };
    let list = vec![filter("id", "≤", "2"), filter("name", "starts with", "User 9"), filter("", "SQL", "id = 50 -- note")];
    assert_eq!((both(list.clone(), true), both(list, false), both(vec![filter("note", "doesn't contain", "it")], false)), (14, 0, 102));

    // Changing the structure: a column that is written back unchanged stays the same.
    c.query("DROP TABLE IF EXISTS s").unwrap();
    c.query("CREATE TABLE s (id INT AUTO_INCREMENT PRIMARY KEY, e ENUM('A','b''c') COLLATE utf8mb4_bin NOT NULL DEFAULT 'A' COMMENT 'it''s', t TIMESTAMP(3) NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3), b BIT(3) DEFAULT b'101', x VARCHAR(9) DEFAULT (UPPER('q')), n VARCHAR(5), KEY k (n(2), e))").unwrap();
    let info = super::table::TableInfo { name: "s".into(), is_view: false };
    let before = table::create_statement(&mut c, "dbf_shop", &info).unwrap();
    let s = table::shape(&mut c, "dbf_shop", "s").unwrap();
    for column in &s.columns {
        let draft = ColumnDraft::of(column, &s.collation);
        c.query(&format!("ALTER TABLE s CHANGE COLUMN {} {}", sql::ident(&column.name), draft.sql())).unwrap_or_else(|e| panic!("{}: {e}", draft.sql()));
    }
    assert_eq!(table::create_statement(&mut c, "dbf_shop", &info).unwrap(), before);
    assert_eq!((s.indexes[1].columns.join("+"), s.column_list().text(1, 1).unwrap(), s.index_list().text(0, 1).unwrap()), ("n(2)+e".into(), "enum('A','b''c')".into(), "UNIQUE BTREE".into()));
    let mut draft = ColumnDraft { name: "new".into(), kind: "int".into(), default: DefaultKind::Value, value: "7".into(), ..Default::default() };
    draft.set_kind("bigint");
    c.query(&format!("ALTER TABLE s ADD COLUMN {} FIRST, ADD INDEX ({})", draft.sql(), table::index_columns("x(3), new", &s.columns))).unwrap();
    assert_eq!(table::shape(&mut c, "dbf_shop", "s").unwrap().columns[0].default.as_deref(), Some("7"));

    // Export, import into another database, and compare every table.
    c.query("INSERT INTO s (e, n) VALUES ('A', 'x'), ('b''c', NULL)").unwrap();
    c.query("CREATE TABLE big (id INT PRIMARY KEY, v VARCHAR(400), raw VARBINARY(20)) SELECT a.id * 1000 + b.id AS id, REPEAT('é\\n', 100) AS v, UNHEX(SHA1(a.id * 1000 + b.id)) AS raw FROM customers a, customers b").unwrap();
    let (no, quiet) = (AtomicBool::new(false), |_: u64| {});
    let all = table::tables(&mut c, "dbf_shop").unwrap();
    let folder = std::env::temp_dir().join(format!("dbfriend-test-{}", std::process::id()));
    std::fs::create_dir_all(&folder).unwrap();
    let path = folder.join("dump.sql");
    let what = Content { structure: true, data: true, drop: true };
    let own = || Connection::open(&login("native", "natpw")).unwrap();
    file::export_sql(&mut own(), "dbf_shop", &all, what, &path, &no, &quiet).unwrap();
    c.query("DROP DATABASE IF EXISTS dbf_copy").unwrap();
    c.query("CREATE DATABASE dbf_copy CHARACTER SET utf8mb4").unwrap();
    let copy = Login { database: "dbf_copy".into(), ..login("native", "natpw") };
    for _ in 0..2 {
        // The second time it replaces the tables.
        assert!(file::import(&mut Connection::open_plain(&copy).unwrap(), &path, &no, &quiet).unwrap() > 20);
    }
    for t in &all {
        let sum = |c: &mut Connection, db: &str| c.rows(&format!("CHECKSUM TABLE {}.{}", sql::ident(db), sql::ident(&t.name))).unwrap().text(0, 1);
        assert_eq!(sum(&mut c, "dbf_shop"), sum(&mut c, "dbf_copy"), "{}", t.name);
        assert_eq!(table::create_statement(&mut c, "dbf_shop", t).unwrap(), table::create_statement(&mut c, "dbf_copy", t).unwrap().replace("`dbf_copy`.", ""));
    }
    // An error tells the line, and what came before stays.
    std::fs::write(&path, "CREATE TABLE e1 (a INT);\nINSERT INTO e1 VALUES (1);\n\nOOPS;").unwrap();
    let error = file::import(&mut Connection::open_plain(&copy).unwrap(), &path, &no, &quiet).unwrap_err();
    assert!(error.starts_with("Line 4:") && error.ends_with("was imported."), "{error}");
    assert_eq!(c.rows("SELECT COUNT(*) FROM dbf_copy.e1").unwrap().text(0, 0).unwrap(), "1");
    std::fs::write(&path, "BEGIN; INSERT INTO e1 VALUES (2);").unwrap();
    assert!(file::import(&mut Connection::open_plain(&copy).unwrap(), &path, &no, &quiet).unwrap_err().contains("never commits"));
    // CSV keeps NULL and an empty text apart. A cancelled export leaves the old file alone.
    file::export_csv(&mut own(), "dbf_shop", "customers", &path, &no, &quiet).unwrap();
    let csv = std::fs::read_to_string(&path).unwrap();
    assert!(csv.starts_with("id,name,email,note,created_at\r\n1,Nguyễn Văn A,a@example.com,,") && csv.contains("c@example.com,\"\",") && csv.contains("\"it's \"\"quoted\"\""), "{csv}");
    assert_eq!(file::export_csv(&mut own(), "dbf_shop", "big", &path, &AtomicBool::new(true), &quiet).unwrap_err(), file::CANCELLED);
    assert_eq!(std::fs::read_to_string(&path).unwrap(), csv);
    assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 1);
    std::fs::remove_dir_all(&folder).unwrap();
    c.query("DROP TABLE s, big").unwrap();
    c.query("DROP DATABASE dbf_copy").unwrap();

    // A table without a key can't be changed. A view has none either.
    let bare = table::shape(&mut c, "dbf_shop", "we`ird tbl").unwrap();
    assert!(bare.key.is_empty() && table::shape(&mut c, "dbf_shop", "v_paid").unwrap().key.is_empty());

    // Errors leave the connection usable, long statements pass, results are cut, and a statement can be stopped.
    assert!(c.query("SELEC 1").err().unwrap().contains("1064"));
    assert_eq!(c.rows(&format!("SELECT LENGTH('{}')", "x".repeat(17 << 20))).unwrap().text(0, 0).unwrap(), (17 << 20).to_string());
    assert_eq!(c.rows("SELECT REPEAT('y', 17 * 1024 * 1024)").unwrap().get(0, 0).unwrap().len(), 17 << 20);
    let cut = c.query_bytes(b"SELECT * FROM customers", 10).unwrap().rows;
    assert!(cut.len() == 10 && cut.cut);
    assert_eq!(c.query("UPDATE customers SET note = note").unwrap().affected, 103);
    // The app connects again by itself after the server closed the connection.
    let dead = Connection::open(&login("native", "natpw")).unwrap();
    assert!(!dead.is_closed() && !c.is_closed());
    c.query(&format!("KILL {}", dead.thread)).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(300));
    assert!(dead.is_closed());
    let (l, thread) = (c.login().clone(), c.thread);
    let stop = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(300));
        cancel(&l, thread).unwrap();
    });
    let start = std::time::Instant::now();
    let _ = c.query("SELECT SLEEP(20)");
    stop.join().unwrap();
    assert!(start.elapsed().as_secs() < 5);
    assert_eq!(c.rows("SELECT 1").unwrap().text(0, 0).unwrap(), "1");
}
