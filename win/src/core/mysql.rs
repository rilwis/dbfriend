//! The MySQL client protocol: signing in, and running statements as text.

use super::sql;
use sha1::{Digest, Sha1};
use sha2::Sha256;
use std::io::{BufReader, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

pub type Result<T> = std::result::Result<T, String>;

#[derive(Clone, Default)]
pub struct Login {
    pub host: String,
    pub port: u16,
    pub user: String,
    pub password: String,
    pub database: String,
}

#[derive(Clone, Default, Debug)]
pub struct Column {
    pub name: String,
    kind: u8,
    charset: u16,
}

impl Column {
    pub fn is_number(&self) -> bool {
        matches!(self.kind, 0..=5 | 8 | 9 | 13 | 246)
    }
    pub fn is_bit(&self) -> bool {
        self.kind == 16
    }
    pub fn is_binary(&self) -> bool {
        self.charset == 63 && (self.kind == 15 || (self.kind >= 249 && self.kind != 245))
    }
    pub fn text(&self, v: &[u8]) -> String {
        if self.is_bit() {
            v.iter().fold(0u64, |n, b| n << 8 | *b as u64).to_string()
        } else if self.is_binary() {
            sql::hex(v)
        } else {
            String::from_utf8_lossy(v).into_owned()
        }
    }
    /// A value read from the server, written so that the server reads back the same value.
    pub fn literal(&self, v: Option<&[u8]>) -> String {
        let mut out = Vec::new();
        self.write_literal(v, &mut out);
        String::from_utf8_lossy(&out).into_owned()
    }
    pub fn write_literal(&self, v: Option<&[u8]>, out: &mut Vec<u8>) {
        match v {
            None => out.extend(b"NULL"),
            Some(v) if self.is_number() && !v.is_empty() => out.extend(v),
            Some(v) if self.is_bit() => out.extend(self.text(v).bytes()),
            Some(v) if self.is_binary() && !v.is_empty() => out.extend(sql::hex(v).bytes()),
            Some(v) => sql::write_string(v, out),
        }
    }
}

/// Rows in one block of memory: much smaller than a string for every cell.
#[derive(Default)]
pub struct Rows {
    pub columns: Vec<Column>,
    data: Vec<u8>,
    /// Where each cell ends, times two, plus one for NULL.
    ends: Vec<usize>,
    pub cut: bool,
}

impl Rows {
    /// A list made by the app itself, to show like any other.
    pub fn of(names: &[&str], rows: Vec<Vec<String>>) -> Rows {
        let columns = names.iter().map(|n| Column { name: n.to_string(), kind: 253, charset: 45 }).collect();
        let mut out = Rows { columns, ..Default::default() };
        for cell in rows.iter().flatten() {
            out.data.extend(cell.as_bytes());
            out.ends.push(out.data.len() << 1);
        }
        out
    }
    pub fn len(&self) -> usize {
        self.ends.len() / self.columns.len().max(1)
    }
    pub fn get(&self, row: usize, column: usize) -> Option<&[u8]> {
        let i = row * self.columns.len() + column;
        let end = *self.ends.get(i)?;
        let start = if i == 0 { 0 } else { self.ends[i - 1] >> 1 };
        (end & 1 == 0).then(|| &self.data[start..end >> 1])
    }
    pub fn text(&self, row: usize, column: usize) -> Option<String> {
        self.get(row, column).map(|v| self.columns[column].text(v))
    }
    pub fn named(&self, row: usize, name: &str) -> Option<String> {
        self.columns.iter().position(|c| c.name.eq_ignore_ascii_case(name)).and_then(|c| self.text(row, c))
    }
    /// The start of the value on one line, for a cell.
    pub fn preview(&self, row: usize, column: usize) -> Option<String> {
        let v = self.get(row, column)?;
        let c = &self.columns[column];
        let head = &v[..v.len().min(300)];
        let mut s = c.text(head);
        if head.len() < v.len() {
            while s.ends_with('\u{FFFD}') {
                s.pop();
            }
            s.push('…');
        }
        Some(s.replace(['\n', '\r', '\t'], " "))
    }
    pub fn truncate(&mut self, rows: usize) {
        self.ends.truncate(rows * self.columns.len());
        self.data.truncate(self.ends.last().map_or(0, |e| e >> 1));
    }
}

#[derive(Default)]
pub struct Outcome {
    /// Has no columns if the statement returned no rows.
    pub rows: Rows,
    pub affected: u64,
    pub insert_id: u64,
}

pub struct Connection {
    stream: BufReader<TcpStream>,
    sequence: u8,
    login: Login,
    pub version: String,
    pub thread: u32,
    /// The connection can't be used after a network error in the middle of an answer.
    pub broken: bool,
    pub in_transaction: bool,
}

const LOST: &str = "The connection to MySQL was lost";

impl Connection {
    pub fn open(login: &Login) -> Result<Connection> {
        let mut c = Connection::open_plain(login)?;
        c.query("SET SESSION sql_mode = REPLACE(@@sql_mode, 'NO_BACKSLASH_ESCAPES', '')")?;
        Ok(c)
    }

    /// Keeps the settings of the server. For files, which were written for them.
    pub fn open_plain(login: &Login) -> Result<Connection> {
        let host = if login.host.is_empty() || login.host == "localhost" { "127.0.0.1" } else { &login.host };
        let mut last = format!("Can't find {host}");
        let mut stream = None;
        for address in (host, login.port).to_socket_addrs().map_err(|e| format!("Can't find {host}: {e}"))? {
            match TcpStream::connect_timeout(&address, Duration::from_secs(5)) {
                Ok(s) => {
                    stream = Some(s);
                    break;
                }
                Err(e) => last = format!("Can't connect to MySQL on {host}:{}. Is it running?\n\n{e}", login.port),
            }
        }
        let stream = stream.ok_or(last)?;
        let _ = stream.set_nodelay(true);
        let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
        let mut c = Connection { stream: BufReader::with_capacity(1 << 16, stream), sequence: 0, login: login.clone(), version: String::new(), thread: 0, broken: false, in_transaction: false };
        c.sign_in()?;
        // A statement can run for as long as it needs.
        let _ = c.stream.get_ref().set_read_timeout(None);
        c.query("SET NAMES utf8mb4")?;
        Ok(c)
    }

    pub fn login(&self) -> &Login {
        &self.login
    }

    /// Also the database to come back to after the connection was lost.
    pub fn use_database(&mut self, name: &str) -> Result<()> {
        self.query(&format!("USE {}", sql::ident(name)))?;
        self.login.database = name.into();
        Ok(())
    }

    /// Nothing is waiting between two statements, unless the server said goodbye.
    pub fn is_closed(&self) -> bool {
        let s = self.stream.get_ref();
        let _ = s.set_nonblocking(true);
        let quiet = matches!(s.peek(&mut [0]), Err(e) if e.kind() == std::io::ErrorKind::WouldBlock);
        let _ = s.set_nonblocking(false);
        !quiet
    }

    /// Runs one statement and returns the last result that has rows, or else the last one.
    pub fn query(&mut self, sql: &str) -> Result<Outcome> {
        self.query_bytes(sql.as_bytes(), usize::MAX)
    }

    pub fn rows(&mut self, sql: &str) -> Result<Rows> {
        self.query(sql).map(|o| o.rows)
    }

    pub fn query_bytes(&mut self, sql: &[u8], limit: usize) -> Result<Outcome> {
        self.start(sql)?;
        let mut best = Outcome::default();
        loop {
            let (outcome, more) = self.result(limit, None)?;
            if !outcome.rows.columns.is_empty() || best.rows.columns.is_empty() {
                best = outcome;
            }
            if !more {
                return Ok(best);
            }
        }
    }

    /// Hands over the rows of one SELECT in groups, at least one. If `take` fails, the connection can't be used any more.
    pub fn stream(&mut self, sql: &str, take: &mut dyn FnMut(&Rows) -> Result<()>) -> Result<()> {
        self.start(sql.as_bytes())?;
        self.result(usize::MAX, Some(take)).map(|_| ())
    }

    fn start(&mut self, sql: &[u8]) -> Result<()> {
        if self.broken {
            return Err(LOST.into());
        }
        self.sequence = 0;
        let mut out = Vec::with_capacity(sql.len() + 1);
        out.push(3);
        out.extend_from_slice(sql);
        self.send(&out)
    }

    fn result(&mut self, limit: usize, mut take: Option<&mut dyn FnMut(&Rows) -> Result<()>>) -> Result<(Outcome, bool)> {
        let first = self.packet()?;
        let mut r = Reader(&first);
        match first.first() {
            Some(0) => {
                r.take(1)?;
                let (affected, insert_id) = (r.length()?, r.length()?);
                let status = r.int(2)?;
                self.in_transaction = status & 1 != 0;
                return Ok((Outcome { affected, insert_id, ..Default::default() }, status & 8 != 0));
            }
            Some(0xFF) => return Err(server_error(&first)),
            Some(0xFB) => {
                // An empty packet refuses to send a local file. The server answers with an error.
                self.send(&[])?;
                let _ = self.packet()?;
                return Err("LOAD DATA LOCAL isn't supported".into());
            }
            _ => {}
        }
        let count = r.length()? as usize;
        let mut rows = Rows::default();
        for _ in 0..count {
            let p = self.packet()?;
            let mut r = Reader(&p);
            for _ in 0..4 {
                r.string()?;
            }
            let name = String::from_utf8_lossy(r.string()?).into_owned();
            r.string()?;
            r.length()?;
            let charset = r.int(2)? as u16;
            r.int(4)?;
            rows.columns.push(Column { name, kind: r.int(1)? as u8, charset });
        }
        self.packet()?; // the end of the columns
        loop {
            let p = self.packet()?;
            if p.first() == Some(&0xFE) && p.len() < 9 {
                let status = Reader(&p[3..]).int(2)?;
                self.in_transaction = status & 1 != 0;
                if let Some(take) = &mut take {
                    take(&rows).inspect_err(|_| self.broken = true)?;
                }
                return Ok((Outcome { rows, ..Default::default() }, status & 8 != 0));
            }
            if p.first() == Some(&0xFF) {
                return Err(server_error(&p));
            }
            if let Some(take) = take.as_mut().filter(|_| rows.data.len() > 1 << 20 || rows.ends.len() > 1 << 16) {
                take(&rows).inspect_err(|_| self.broken = true)?;
                rows.truncate(0);
            }
            if rows.len() >= limit {
                rows.cut = true;
                continue;
            }
            let mut r = Reader(&p);
            for _ in 0..count {
                if r.0.first() == Some(&0xFB) {
                    r.take(1)?;
                    rows.ends.push(rows.data.len() << 1 | 1);
                } else {
                    rows.data.extend_from_slice(r.string()?);
                    rows.ends.push(rows.data.len() << 1);
                }
            }
        }
    }

    // Packets

    fn lost(&mut self, e: std::io::Error) -> String {
        self.broken = true;
        format!("{LOST}: {e}")
    }

    fn packet(&mut self) -> Result<Vec<u8>> {
        let mut out = Vec::new();
        loop {
            let mut head = [0; 4];
            self.stream.read_exact(&mut head).map_err(|e| self.lost(e))?;
            let n = u32::from_le_bytes([head[0], head[1], head[2], 0]) as usize;
            self.sequence = head[3].wrapping_add(1);
            let at = out.len();
            out.resize(at + n, 0);
            self.stream.read_exact(&mut out[at..]).map_err(|e| self.lost(e))?;
            if n < 0xFF_FFFF {
                return Ok(out);
            }
        }
    }

    fn send(&mut self, mut data: &[u8]) -> Result<()> {
        loop {
            let (part, rest) = data.split_at(data.len().min(0xFF_FFFF));
            let mut head = (part.len() as u32).to_le_bytes();
            head[3] = self.sequence;
            self.sequence = self.sequence.wrapping_add(1);
            let mut out = Vec::with_capacity(4 + part.len());
            out.extend_from_slice(&head);
            out.extend_from_slice(part);
            self.stream.get_mut().write_all(&out).map_err(|e| self.lost(e))?;
            if part.len() < 0xFF_FFFF {
                return Ok(());
            }
            data = rest;
        }
    }

    // Signing in

    fn sign_in(&mut self) -> Result<()> {
        let hello = self.packet()?;
        if hello.first() == Some(&0xFF) {
            return Err(server_error(&hello));
        }
        let mut r = Reader(&hello);
        if r.int(1)? != 10 {
            return Err("This is not a MySQL server this app can use".into());
        }
        self.version = String::from_utf8_lossy(r.until_nul()).into_owned();
        self.thread = r.int(4)? as u32;
        let mut nonce = r.take(8)?.to_vec();
        r.take(8)?;
        let n = r.int(1)? as usize;
        r.take(10)?;
        nonce.extend_from_slice(r.take(n.saturating_sub(8).max(13))?);
        nonce.pop();
        let mut plugin = String::from_utf8_lossy(r.until_nul()).into_owned();
        if plugin.is_empty() {
            plugin = "mysql_native_password".into();
        }

        // LONG_PASSWORD, FOUND_ROWS, LONG_FLAG, PROTOCOL_41, TRANSACTIONS, SECURE_CONNECTION, MULTI_RESULTS, PLUGIN_AUTH
        let mut capabilities: u32 = 0x1 | 0x2 | 0x4 | 0x200 | 0x2000 | 0x8000 | 0x20000 | 0x80000;
        if !self.login.database.is_empty() {
            capabilities |= 0x8;
        }
        let mut out = Vec::new();
        out.extend(capabilities.to_le_bytes());
        out.extend((1u32 << 30).to_le_bytes());
        out.push(45);
        out.extend([0; 23]);
        out.extend(self.login.user.as_bytes());
        out.push(0);
        let answer = self.scramble(&plugin, &nonce);
        out.push(answer.len() as u8);
        out.extend(answer);
        if !self.login.database.is_empty() {
            out.extend(self.login.database.as_bytes());
            out.push(0);
        }
        out.extend(plugin.as_bytes());
        out.push(0);
        self.send(&out)?;

        loop {
            let p = self.packet()?;
            match p.first() {
                Some(0) => return Ok(()),
                Some(0xFF) => return Err(server_error(&p)),
                Some(0xFE) => {
                    let mut r = Reader(&p[1..]);
                    plugin = String::from_utf8_lossy(r.until_nul()).into_owned();
                    nonce = r.0.to_vec();
                    if nonce.last() == Some(&0) {
                        nonce.pop();
                    }
                    if !["mysql_native_password", "caching_sha2_password", "sha256_password"].contains(&plugin.as_str()) {
                        return Err(format!("This account signs in with {plugin}, which this app doesn't support"));
                    }
                    let answer = self.scramble(&plugin, &nonce);
                    self.send(&answer)?;
                }
                Some(1) => match &p[1..] {
                    [3] => {}
                    [4] => self.send(&[2])?,
                    pem => {
                        let secret = seal(pem, &self.login.password, &nonce).ok_or("The server sent a key this app can't read")?;
                        self.send(&secret)?;
                    }
                },
                _ => return Err("Unexpected answer while signing in".into()),
            }
        }
    }

    fn scramble(&self, plugin: &str, nonce: &[u8]) -> Vec<u8> {
        let password = self.login.password.as_bytes();
        let mix = |a: &[u8], b: &[u8]| a.iter().zip(b).map(|(a, b)| a ^ b).collect();
        match plugin {
            "sha256_password" => vec![!password.is_empty() as u8],
            _ if password.is_empty() => vec![],
            "caching_sha2_password" => {
                let a = Sha256::digest(password);
                mix(&a, &Sha256::new().chain_update(Sha256::digest(a)).chain_update(nonce).finalize())
            }
            _ => {
                let a = Sha1::digest(password);
                mix(&a, &Sha1::new().chain_update(nonce).chain_update(Sha1::digest(a)).finalize())
            }
        }
    }
}

/// Stops the statement that a connection is running, from another one.
pub fn cancel(login: &Login, thread: u32) -> Result<()> {
    Connection::open(&Login { database: String::new(), ..login.clone() })?.query(&format!("KILL QUERY {thread}")).map(|_| ())
}

fn server_error(p: &[u8]) -> String {
    let code = p.get(1..3).map_or(0, |c| u16::from_le_bytes([c[0], c[1]]));
    let text = p.get(3..).unwrap_or_default();
    let text = if text.first() == Some(&b'#') { text.get(6..).unwrap_or_default() } else { text };
    format!("{} (error {code})", String::from_utf8_lossy(text))
}

struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        if n > self.0.len() {
            return Err("MySQL sent an answer this app can't read".into());
        }
        let (a, b) = self.0.split_at(n);
        self.0 = b;
        Ok(a)
    }
    fn int(&mut self, n: usize) -> Result<u64> {
        Ok(self.take(n)?.iter().rev().fold(0, |v, b| v << 8 | *b as u64))
    }
    fn length(&mut self) -> Result<u64> {
        match self.int(1)? {
            0xFC => self.int(2),
            0xFD => self.int(3),
            0xFE => self.int(8),
            n => Ok(n),
        }
    }
    fn string(&mut self) -> Result<&'a [u8]> {
        let n = self.length()?;
        self.take(n as usize)
    }
    fn until_nul(&mut self) -> &'a [u8] {
        let n = self.0.iter().position(|b| *b == 0).unwrap_or(self.0.len());
        let s = &self.0[..n];
        self.0 = &self.0[(n + 1).min(self.0.len())..];
        s
    }
}

// The password, sealed with the server's public key (RSA, OAEP with SHA-1). MySQL asks for this the first
// time an account signs in without TLS. Only the public half is used here, so timing gives nothing away.

fn seal(pem: &[u8], password: &str, nonce: &[u8]) -> Option<Vec<u8>> {
    let text = std::str::from_utf8(pem).ok()?;
    let der = base64(&text.lines().filter(|l| !l.starts_with("--")).collect::<String>())?;
    let (n, e) = public_key(&der)?;
    let size = n.len();
    let mut message: Vec<u8> = password.bytes().chain([0]).collect();
    message.iter_mut().enumerate().for_each(|(i, b)| *b ^= nonce[i % nonce.len()]);
    if nonce.is_empty() || message.len() + 42 > size {
        return None;
    }
    let mut block = Sha1::digest(b"").to_vec();
    block.resize(size - 21 - message.len() - 1, 0);
    block.push(1);
    block.extend(message);
    let mut seed = [0u8; 20];
    random(&mut seed)?;
    let mask = |data: &mut [u8], seed: &[u8]| {
        for (i, part) in data.chunks_mut(20).enumerate() {
            let m = Sha1::new().chain_update(seed).chain_update((i as u32).to_be_bytes()).finalize();
            part.iter_mut().zip(m).for_each(|(a, b)| *a ^= b);
        }
    };
    mask(&mut block, &seed);
    mask(&mut seed, &block);
    let whole: Vec<u8> = [0].into_iter().chain(seed).chain(block).collect();
    Some(power(&whole, &e, &n))
}

#[cfg(windows)]
fn random(out: &mut [u8]) -> Option<()> {
    use windows::Win32::Security::Cryptography::{BCryptGenRandom, BCRYPT_USE_SYSTEM_PREFERRED_RNG};
    unsafe { BCryptGenRandom(None, out, BCRYPT_USE_SYSTEM_PREFERRED_RNG) }.is_ok().then_some(())
}

#[cfg(not(windows))]
fn random(out: &mut [u8]) -> Option<()> {
    std::fs::File::open("/dev/urandom").ok()?.read_exact(out).ok()
}

fn base64(s: &str) -> Option<Vec<u8>> {
    let (mut out, mut bits, mut n) = (Vec::new(), 0u32, 0);
    for c in s.bytes().filter(|c| !c.is_ascii_whitespace() && *c != b'=') {
        let v = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".iter().position(|x| *x == c)?;
        bits = bits << 6 | v as u32;
        n += 6;
        if n >= 8 {
            n -= 8;
            out.push((bits >> n) as u8);
        }
    }
    Some(out)
}

/// SEQUENCE { SEQUENCE { algorithm }, BIT STRING { SEQUENCE { INTEGER n, INTEGER e } } }
fn public_key(der: &[u8]) -> Option<(Vec<u8>, Vec<u8>)> {
    fn open<'a>(d: &mut &'a [u8], tag: u8) -> Option<&'a [u8]> {
        if *d.first()? != tag {
            return None;
        }
        let (mut n, mut at) = (*d.get(1)? as usize, 2);
        if n > 127 {
            let k = n & 127;
            if k > 4 {
                return None;
            }
            n = d.get(2..2 + k)?.iter().fold(0, |v, b| v << 8 | *b as usize);
            at += k;
        }
        let inside = d.get(at..at + n)?;
        *d = &d[at + n..];
        Some(inside)
    }
    let mut outer = open(&mut &der[..], 0x30)?;
    open(&mut outer, 0x30)?;
    let mut key = open(&mut outer, 3)?.get(1..)?;
    let mut key = open(&mut key, 0x30)?;
    let trim = |v: &[u8]| v.iter().skip_while(|b| **b == 0).copied().collect::<Vec<_>>();
    let (n, e) = (trim(open(&mut key, 2)?), trim(open(&mut key, 2)?));
    (n.len() >= 64 && n.len() <= 1024 && !e.is_empty()).then_some((n, e))
}

/// base ^ exponent mod modulus, with big-endian numbers, by shifting and adding.
fn power(base: &[u8], exponent: &[u8], modulus: &[u8]) -> Vec<u8> {
    let size = modulus.len().div_ceil(4);
    let load = |v: &[u8]| {
        let mut out = vec![0u32; size + 1];
        v.iter().rev().enumerate().for_each(|(i, b)| out[i / 4] |= (*b as u32) << (i % 4 * 8));
        out
    };
    let m = load(modulus);
    let less = |a: &[u32]| a.iter().rev().lt(m.iter().rev());
    let subtract = |a: &mut [u32]| {
        let mut borrow = 0i64;
        for (a, m) in a.iter_mut().zip(&m) {
            let v = *a as i64 - *m as i64 + borrow;
            *a = v as u32;
            borrow = v >> 32;
        }
    };
    let multiply = |a: &[u32], b: &[u32]| {
        let mut out = vec![0u32; size + 1];
        for bit in (0..size * 32).rev() {
            let mut carry = 0;
            for x in out.iter_mut() {
                let next = *x >> 31;
                *x = *x << 1 | carry;
                carry = next;
            }
            if !less(&out) {
                subtract(&mut out);
            }
            if a[bit / 32] >> (bit % 32) & 1 == 1 {
                let mut carry = 0u64;
                for (x, y) in out.iter_mut().zip(b) {
                    carry += *x as u64 + *y as u64;
                    *x = carry as u32;
                    carry >>= 32;
                }
                if !less(&out) {
                    subtract(&mut out);
                }
            }
        }
        out
    };
    let base = load(base);
    let mut out = load(&[1]);
    for bit in exponent.iter().flat_map(|b| (0..8).rev().map(move |i| b >> i & 1)) {
        out = multiply(&out, &out);
        if bit == 1 {
            out = multiply(&out, &base);
        }
    }
    (0..modulus.len()).rev().map(|i| (out[i / 4] >> (i % 4 * 8)) as u8).collect()
}
