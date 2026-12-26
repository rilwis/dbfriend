//! Exporting to SQL and CSV files, and running SQL files of any size.

use super::mysql::{Column, Connection, Result, Rows};
use super::sql::{self, ident};
use super::table::{self, TableInfo};
use std::fs::File;
use std::io::{BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

pub const CANCELLED: &str = "Cancelled";

fn check(cancel: &AtomicBool) -> Result<()> {
    if cancel.load(Ordering::Relaxed) { Err(CANCELLED.into()) } else { Ok(()) }
}

/// Calls `tell` at most ten times a second.
struct Teller<'a>(&'a dyn Fn(u64), Option<Instant>);

impl Teller<'_> {
    fn tell(&mut self, n: u64) {
        if self.1.is_none_or(|t| t.elapsed().as_millis() > 100) {
            self.1 = Some(Instant::now());
            (self.0)(n);
        }
    }
}

/// Writes to a temporary file next to the target and moves it into place only when complete.
fn write(target: &Path, fill: impl FnOnce(&mut BufWriter<File>) -> Result<()>) -> Result<()> {
    let name = target.file_name().unwrap_or_default().to_string_lossy();
    let temp: PathBuf = target.with_file_name(format!(".{name}.{}.part", std::process::id()));
    let fail = |e: std::io::Error| format!("Can't write to {}: {e}", target.display());
    let mut out = BufWriter::with_capacity(1 << 20, File::create(&temp).map_err(fail)?);
    let result = fill(&mut out).and_then(|_| out.flush().map_err(fail));
    drop(out);
    let result = result.and_then(|_| std::fs::rename(&temp, target).map_err(fail));
    if result.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    result
}

fn put(out: &mut impl Write, bytes: &[u8]) -> Result<()> {
    out.write_all(bytes).map_err(|e| format!("Can't write the file: {e}"))
}

// CSV

fn field(v: &[u8], out: &mut Vec<u8>) {
    if !v.is_empty() && !v.iter().any(|b| b"\",\n\r".contains(b)) {
        return out.extend_from_slice(v);
    }
    out.push(b'"');
    for b in v {
        if *b == b'"' {
            out.push(b'"');
        }
        out.push(*b);
    }
    out.push(b'"');
}

fn csv_head(columns: &[Column]) -> Vec<u8> {
    let mut out = Vec::new();
    for (i, c) in columns.iter().enumerate() {
        if i > 0 {
            out.push(b',');
        }
        field(c.name.as_bytes(), &mut out);
    }
    out.extend(b"\r\n");
    out
}

fn csv_rows(rows: &Rows, out: &mut Vec<u8>) {
    for r in 0..rows.len() {
        for (i, c) in rows.columns.iter().enumerate() {
            if i > 0 {
                out.push(b',');
            }
            // NULL is an empty field and an empty text is "", so the two stay different.
            match rows.get(r, i) {
                None => {}
                Some(v) if c.is_binary() || c.is_bit() => field(c.text(v).as_bytes(), out),
                Some(v) => field(v, out),
            }
        }
        out.extend(b"\r\n");
    }
}

pub fn save_csv(rows: &Rows, path: &Path) -> Result<()> {
    write(path, |out| {
        let mut text = csv_head(&rows.columns);
        csv_rows(rows, &mut text);
        put(out, &text)
    })
}

/// A whole table as CSV.
pub fn export_csv(c: &mut Connection, db: &str, name: &str, path: &Path, cancel: &AtomicBool, tell: &dyn Fn(u64)) -> Result<()> {
    write(path, |out| {
        let (mut n, mut is_first, mut teller) = (0, true, Teller(tell, None));
        c.stream(&format!("SELECT * FROM {}.{}", ident(db), ident(name)), &mut |rows| {
            check(cancel)?;
            let mut text = if std::mem::take(&mut is_first) { csv_head(&rows.columns) } else { vec![] };
            csv_rows(rows, &mut text);
            n += rows.len() as u64;
            teller.tell(n);
            put(out, &text)
        })
    })
}

// SQL

#[derive(Clone, Copy)]
pub struct Content {
    pub structure: bool,
    pub data: bool,
    pub drop: bool,
}

/// Needs a connection of its own: it changes the session, and an error leaves the connection unusable.
pub fn export_sql(c: &mut Connection, db: &str, tables: &[TableInfo], what: Content, path: &Path, cancel: &AtomicBool, tell: &dyn Fn(u64)) -> Result<()> {
    // One snapshot for all tables, and times in UTC so the file means the same on any server.
    c.query("SET SESSION time_zone = '+00:00'")?;
    c.query("SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ")?;
    c.query("START TRANSACTION WITH CONSISTENT SNAPSHOT")?;
    write(path, |out| {
        let head = format!(
            "-- DBFriend export of {}\n-- MySQL {}\n\nSET NAMES utf8mb4;\nSET @old_time_zone = @@time_zone, time_zone = '+00:00';\nSET @old_sql_mode = @@sql_mode, sql_mode = 'NO_AUTO_VALUE_ON_ZERO';\nSET @old_foreign_key_checks = @@foreign_key_checks, foreign_key_checks = 0;\nSET @old_unique_checks = @@unique_checks, unique_checks = 0;\n\n",
            db.replace(['\n', '\r'], " "),
            c.version
        );
        put(out, head.as_bytes())?;
        let (mut n, mut teller) = (0, Teller(tell, None));
        for t in tables.iter().filter(|t| !t.is_view) {
            check(cancel)?;
            let name = ident(&t.name);
            if what.structure {
                if what.drop {
                    put(out, format!("DROP TABLE IF EXISTS {name};\n").as_bytes())?;
                }
                put(out, format!("{};\n\n", table::create_statement(c, db, t)?).as_bytes())?;
            }
            if !what.data {
                continue;
            }
            let columns: Vec<_> = table::shape(c, db, &t.name)?.columns.iter().filter(|c| !c.generated).map(|c| ident(&c.name)).collect();
            let columns = columns.join(", ");
            // Statements stay near 1 MB, well under max_allowed_packet.
            let mut size = 0;
            c.stream(&format!("SELECT {columns} FROM {}.{name}", ident(db)), &mut |rows| {
                check(cancel)?;
                let mut text = Vec::new();
                for r in 0..rows.len() {
                    let before = text.len();
                    if size == 0 {
                        text.extend(format!("INSERT INTO {name} ({columns}) VALUES\n").bytes());
                    } else {
                        text.extend(b",\n");
                    }
                    text.push(b'(');
                    for (i, c) in rows.columns.iter().enumerate() {
                        if i > 0 {
                            text.extend(b", ");
                        }
                        c.write_literal(rows.get(r, i), &mut text);
                    }
                    text.push(b')');
                    size += text.len() - before;
                    if size > 1_000_000 {
                        text.extend(b";\n");
                        size = 0;
                    }
                }
                n += rows.len() as u64;
                teller.tell(n);
                put(out, &text)
            })?;
            put(out, if size > 0 { b";\n\n" } else { b"\n" })?;
        }
        for t in tables.iter().filter(|t| t.is_view && what.structure) {
            if what.drop {
                put(out, format!("DROP VIEW IF EXISTS {};\n", ident(&t.name)).as_bytes())?;
            }
            // SHOW CREATE VIEW leaves the database name out only when it is the current one.
            let text = table::create_statement(c, db, t)?.replace(&format!("{}.", ident(db)), "");
            put(out, format!("{text};\n\n").as_bytes())?;
        }
        put(out, b"SET unique_checks = @old_unique_checks, foreign_key_checks = @old_foreign_key_checks;\nSET sql_mode = @old_sql_mode, time_zone = @old_time_zone;\n")?;
        c.query("COMMIT").map(|_| ())
    })
}

// Running a SQL file

/// Reads the statements of a file one at a time, so a file of any size needs little memory. It works on bytes,
/// because dumps can hold text that isn't UTF-8. Same rules as `sql::split`.
pub struct Script<R> {
    input: R,
    chunk: usize,
    data: Vec<u8>,
    at: usize,
    dropped: u64,
    ended: bool,
    delimiter: Vec<u8>,
    line: usize,
    counted: usize,
}

enum Mode {
    Plain,
    Quote(u8),
    Line,
    Block,
}

impl<R: Read> Script<R> {
    pub fn new(input: R, chunk: usize) -> Result<Script<R>> {
        let mut s = Script { input, chunk, data: vec![], at: 0, dropped: 0, ended: false, delimiter: b";".to_vec(), line: 1, counted: 0 };
        while s.data.len() < 4 && !s.ended {
            s.fill()?;
        }
        if s.data.starts_with(&[0x1F, 0x8B]) || s.data.starts_with(b"PK\x03\x04") {
            return Err("This file is compressed. Unzip it first, then import the .sql file inside.".into());
        }
        if s.data.starts_with(&[0xFF, 0xFE]) || s.data.starts_with(&[0xFE, 0xFF]) {
            return Err("This file is saved as UTF-16. Save it as UTF-8 first.".into());
        }
        if s.data.starts_with(&[0xEF, 0xBB, 0xBF]) {
            s.at = 3;
        }
        Ok(s)
    }

    fn fill(&mut self) -> Result<()> {
        let n = self.input.by_ref().take(self.chunk as u64).read_to_end(&mut self.data).map_err(|e| format!("Can't read the file: {e}"))?;
        self.ended |= n == 0;
        Ok(())
    }

    /// How much of the file is behind the last statement.
    pub fn done(&self) -> u64 {
        self.dropped + self.at as u64
    }

    fn count_lines(&mut self, to: usize) {
        if to > self.counted {
            self.line += self.data[self.counted..to].iter().filter(|b| **b == b'\n').count();
            self.counted = to;
        }
    }

    /// The next statement and the line it starts on.
    pub fn next(&mut self) -> Result<Option<(Vec<u8>, usize)>> {
        if self.at > 0 && self.data.len() - self.at < 1 << 16 || self.at > 1 << 24 {
            self.count_lines(self.at);
            self.data.drain(..self.at);
            self.dropped += self.at as u64;
            self.counted -= self.at;
            self.at = 0;
        }
        // Where the first word or run comment of the statement is.
        let (mut first, mut i, mut mode) = (None, self.at, Mode::Plain);
        loop {
            // Enough bytes ahead to recognise any mark without asking for more.
            let limit = if self.ended { self.data.len() } else { self.data.len().saturating_sub(64) };
            while i < limit {
                let s = &self.data;
                let (c, next) = (s[i], s.get(i + 1).copied().unwrap_or(0));
                match mode {
                    Mode::Quote(q) => {
                        if c == b'\\' && q != b'`' || c == q && next == q {
                            i += 2;
                        } else {
                            i += 1;
                            if c == q {
                                mode = Mode::Plain;
                            }
                        }
                    }
                    Mode::Line => {
                        i += 1;
                        if c == b'\n' {
                            mode = Mode::Plain;
                        }
                    }
                    Mode::Block => {
                        i += 1;
                        if c == b'*' && next == b'/' {
                            i += 1;
                            mode = Mode::Plain;
                        }
                    }
                    Mode::Plain if c == b' ' || (9..=13).contains(&c) => i += 1,
                    Mode::Plain if s[i..].starts_with(&self.delimiter) => {
                        let end = i;
                        self.at = i + self.delimiter.len();
                        i = self.at;
                        if let Some(first) = first {
                            return Ok(Some(self.statement(first, end)));
                        }
                    }
                    Mode::Plain if c == b'#' || c == b'-' && next == b'-' && s.get(i + 2).is_none_or(|c| *c <= 32) => mode = Mode::Line,
                    Mode::Plain if c == b'/' && next == b'*' => {
                        // MySQL runs /*! ... */, and MariaDB also /*M! ... */.
                        if matches!(s.get(i + 2), Some(b'!' | b'M')) {
                            first = first.or(Some(i));
                        }
                        i += 2;
                        mode = Mode::Block;
                    }
                    Mode::Plain if first.is_none() && s[i..].get(..9).is_some_and(|w| w.eq_ignore_ascii_case(b"DELIMITER")) && s.get(i + 9).is_some_and(|c| *c <= 32) => {
                        let Some(end) = s[i..].iter().position(|b| *b == b'\n').map(|n| i + n).or(self.ended.then_some(s.len())) else { break };
                        let mark = s[i + 9..end].trim_ascii();
                        if !mark.is_empty() {
                            self.delimiter = mark.to_vec();
                        }
                        i = end;
                        self.at = i;
                    }
                    Mode::Plain => {
                        first = first.or(Some(i));
                        i += 1;
                        if matches!(c, b'\'' | b'"' | b'`') {
                            mode = Mode::Quote(c);
                        }
                    }
                }
            }
            if self.ended {
                self.at = self.data.len();
                let end = self.at;
                return Ok(first.map(|f| self.statement(f, end)));
            }
            self.fill()?;
        }
    }

    fn statement(&mut self, first: usize, end: usize) -> (Vec<u8>, usize) {
        self.count_lines(first);
        (self.data[first..end].trim_ascii_end().to_vec(), self.line)
    }
}

/// Runs a file and returns how many statements it had. It stops at the first error; what ran before stays, as with
/// the mysql command. Rows are committed in groups, which is much faster than one by one, unless the file has its
/// own transactions. Needs a connection of its own.
pub fn import(c: &mut Connection, path: &Path, cancel: &AtomicBool, tell: &dyn Fn(u64)) -> Result<usize> {
    let most: usize = c.rows("SELECT @@max_allowed_packet")?.text(0, 0).and_then(|t| t.parse().ok()).unwrap_or(usize::MAX);
    let mut script = Script::new(File::open(path).map_err(|e| format!("Can't open {}: {e}", path.display()))?, 1 << 20)?;
    let (mut count, mut group, mut bytes, mut own, mut teller) = (0, 0, 0, false, Teller(tell, None));
    c.query("SET autocommit = 0")?;
    let commit = |c: &mut Connection, own: bool| if !own && c.in_transaction { c.query("COMMIT").map(|_| ()) } else { Ok(()) };
    let mut run = |c: &mut Connection, own: &mut bool| -> Result<()> {
        while let Some((s, line)) = script.next()? {
            check(cancel)?;
            let start = String::from_utf8_lossy(&s[..s.len().min(200)]).to_uppercase();
            let word = sql::first_word(&start);
            let mut step = || {
                if s.len() >= most {
                    return Err(format!("This statement is {} MB, but MySQL accepts at most {} MB. Raise max_allowed_packet in MySQL's settings, restart it and import again.", s.len() / 1_000_000, most / 1_000_000));
                }
                if !*own && (["BEGIN", "START"].contains(&word) || start.contains("AUTOCOMMIT") && ["SET", ""].contains(&word)) {
                    commit(c, false)?;
                    c.query("SET autocommit = 1")?;
                    *own = true;
                }
                if !["INSERT", "REPLACE"].contains(&word) || group >= 1000 || bytes >= 1 << 24 {
                    commit(c, *own)?;
                    (group, bytes) = (0, 0);
                }
                match c.query_bytes(&s, 0) {
                    // Nothing to run: a comment for another server.
                    Err(e) if e.ends_with("(error 1065)") => Ok(()),
                    r => r.map(|_| ()),
                }
            };
            if let Err(e) = step() {
                check(cancel)?;
                let before = if *own || count == 0 { "" } else { "\n\nEverything before this line was imported." };
                return Err(format!("Line {line}: {e}{before}"));
            }
            count += 1;
            group += 1;
            bytes += s.len();
            teller.tell(script.done());
        }
        Ok(())
    };
    let result = run(c, &mut own);
    let committed = commit(c, own);
    result.and(committed)?;
    if own && c.in_transaction {
        return Err("The file starts a transaction and never commits it, so MySQL dropped those changes. The file may be incomplete.".into());
    }
    Ok(count)
}
