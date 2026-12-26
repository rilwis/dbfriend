//! Writing values into SQL, and splitting a script into statements.

pub fn ident(s: &str) -> String {
    format!("`{}`", s.replace('`', "``"))
}

pub fn hex(v: &[u8]) -> String {
    let digit = |n: u8| b"0123456789ABCDEF"[n as usize] as char;
    let mut out = String::with_capacity(v.len() * 2 + 2);
    out.push_str("0x");
    v.iter().for_each(|b| out.extend([digit(b >> 4), digit(b & 15)]));
    out
}

/// A quoted string. Needs a session without NO_BACKSLASH_ESCAPES.
pub fn string(s: &str) -> String {
    let mut out = Vec::with_capacity(s.len() + 2);
    write_string(s.as_bytes(), &mut out);
    String::from_utf8(out).unwrap_or_default()
}

pub fn write_string(s: &[u8], out: &mut Vec<u8>) {
    out.push(b'\'');
    for b in s {
        match b {
            0 => out.extend(b"\\0"),
            b'\n' => out.extend(b"\\n"),
            b'\r' => out.extend(b"\\r"),
            0x1A => out.extend(b"\\Z"),
            b'\'' | b'\\' => out.extend([b'\\', *b]),
            _ => out.push(*b),
        }
    }
    out.push(b'\'');
}

/// The first word, after comments and brackets.
pub fn first_word(s: &str) -> &str {
    let mut i = 0;
    while i < s.len() {
        let (kind, end) = token(s.as_bytes(), i);
        if kind == Token::Word {
            return &s[i..end];
        }
        let skip = kind == Token::Comment || is_space(s.as_bytes()[i]) || s.as_bytes()[i] == b'(';
        if !skip {
            break;
        }
        i = end;
    }
    ""
}

/// What the person typed into a cell of a column of this type.
pub fn typed(s: &str, kind: &str) -> String {
    let kind = kind.to_lowercase();
    if kind.starts_with("bit") && !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()) {
        return s.into();
    }
    if is_binary(&kind) && (s.starts_with("0x") || s.starts_with("0X")) {
        let digits = &s[2..];
        if digits.is_empty() {
            return "''".into();
        }
        if digits.len() % 2 == 0 && digits.bytes().all(|b| b.is_ascii_hexdigit()) {
            return format!("0x{digits}");
        }
    }
    string(s)
}

pub fn is_binary(kind: &str) -> bool {
    kind.contains("binary") || kind.contains("blob") || is_shape(kind)
}

pub fn is_shape(kind: &str) -> bool {
    ["geom", "point", "linestring", "polygon", "multi"].iter().any(|p| kind.starts_with(p))
}

/// Types whose values can be large, so a page of rows only loads the start of them.
pub fn is_long(kind: &str) -> bool {
    kind.contains("text") || kind.contains("blob") || kind.starts_with("json") || kind.starts_with("geom")
}

pub fn like_pattern(s: &str) -> String {
    s.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_")
}

// Reading SQL. All marks are ASCII, so bytes are enough.

#[derive(PartialEq, Clone, Copy)]
enum Token {
    Word,
    Number,
    Quoted,
    Comment,
    Other,
}

fn is_space(c: u8) -> bool {
    c == b' ' || (9..=13).contains(&c)
}

fn is_word(c: u8) -> bool {
    c.is_ascii_alphanumeric() || c == b'_' || c == b'$' || c > 127
}

/// The token at `i` and where it ends.
fn token(s: &[u8], i: usize) -> (Token, usize) {
    let n = s.len();
    let at = |j: usize| s.get(j).copied().unwrap_or(0);
    let c = s[i];
    if c == b'#' || (c == b'-' && at(i + 1) == b'-' && (i + 2 >= n || is_space(s[i + 2]))) {
        return (Token::Comment, s[i..].iter().position(|b| *b == b'\n').map_or(n, |j| i + j));
    }
    if c == b'/' && at(i + 1) == b'*' {
        return (Token::Comment, s[i + 2..].windows(2).position(|w| w == b"*/").map_or(n, |j| i + j + 4));
    }
    if matches!(c, b'\'' | b'"' | b'`') {
        let mut j = i + 1;
        while j < n {
            if s[j] == b'\\' && c != b'`' {
                j += 2;
            } else if s[j] == c {
                if at(j + 1) != c {
                    return (Token::Quoted, j + 1);
                }
                j += 2;
            } else {
                j += 1;
            }
        }
        return (Token::Quoted, n);
    }
    if is_word(c) {
        let digit = c.is_ascii_digit();
        let end = s[i..].iter().position(|b| !is_word(*b) && !(digit && *b == b'.')).map_or(n, |j| i + j);
        return (if digit { Token::Number } else { Token::Word }, end);
    }
    (Token::Other, i + 1)
}

/// Splits a script the way the mysql client does, `DELIMITER` lines included. Returns where each statement is.
pub fn split(sql: &str) -> Vec<std::ops::Range<usize>> {
    let (s, n) = (sql.as_bytes(), sql.len());
    let mut out = Vec::new();
    let mut delimiter = b";".to_vec();
    let (mut start, mut last, mut runs, mut i) = (None, 0, false, 0);
    while i < n {
        if is_space(s[i]) {
            i += 1;
            continue;
        }
        if s[i..].starts_with(&delimiter) {
            if let (Some(start), true) = (start, runs) {
                out.push(start..last);
            }
            (start, runs) = (None, false);
            i += delimiter.len();
            continue;
        }
        let (kind, end) = token(s, i);
        if !runs && kind == Token::Word && s[i..end].eq_ignore_ascii_case(b"DELIMITER") {
            let line = s[end..].iter().position(|b| *b == b'\n').map_or(n, |j| end + j);
            let d = s[end..line].trim_ascii();
            if !d.is_empty() {
                delimiter = d.to_vec();
            }
            start = None;
            i = line + 1;
            continue;
        }
        start = start.or(Some(i));
        // A comment alone isn't a statement, unless it is one MySQL runs: /*! ... */
        if kind != Token::Comment || matches!(s.get(i + 1..i + 3), Some(b"*!" | b"*M")) {
            runs = true;
        }
        // A custom delimiter such as END$$ can sit inside what would be one word.
        let mut stop = end;
        if matches!(kind, Token::Word | Token::Number) && delimiter != b";" {
            stop = (i + 1..end).find(|j| s[*j..].starts_with(&delimiter)).unwrap_or(end);
        }
        last = stop.min(n);
        i = stop;
    }
    if let (Some(start), true) = (start, runs) {
        out.push(start..last);
    }
    out
}

/// Where the character is that Windows counts as number `n`, in UTF-16.
pub fn offset(text: &str, n: usize) -> usize {
    let mut units = 0;
    for (i, c) in text.char_indices() {
        if units >= n {
            return i;
        }
        units += c.len_utf16();
    }
    text.len()
}

/// The statement the cursor is in, or just after.
pub fn statement_at(cursor: usize, sql: &str) -> Option<std::ops::Range<usize>> {
    let all = split(sql);
    all.iter().rev().find(|r| r.start <= cursor).or(all.first()).cloned()
}
