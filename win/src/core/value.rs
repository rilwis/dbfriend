//! Reading JSON and PHP serialized values.

#[derive(PartialEq, Clone, Copy, Debug)]
enum Kind {
    Text,
    Number,
    Word,
    List,
    Map,
    Object,
}

/// One value inside the data.
struct Node {
    key: String,
    kind: Kind,
    /// The value of a simple node, or the class of an object.
    text: String,
    children: Vec<Node>,
}

pub struct Decoded {
    pub is_php: bool,
    /// Readable text.
    pub text: String,
    /// A length or count is wrong, so PHP can't read it. A search and replace in the database does this.
    pub broken: bool,
}

pub fn decode(s: &str) -> Option<Decoded> {
    if !looks_like(s) || s.len() >= 1 << 23 {
        return None;
    }
    let mut p = Parser { b: s.as_bytes(), i: 0, broken: false };
    p.space();
    let is_php = !matches!(p.now(), b'{' | b'[');
    let root = if is_php { p.php(0)? } else { p.json(0)? };
    p.space();
    if p.i != p.b.len() {
        return None;
    }
    // JSON keeps its values and the order of its keys exactly.
    let text = if is_php {
        let mut out = String::new();
        root.write(&mut out, 0);
        out
    } else {
        layout(s, true)
    };
    Some(Decoded { is_php, text, broken: p.broken })
}

/// A quick look at the first characters. It is also right for a value that was cut.
pub fn looks_like(s: &str) -> bool {
    let b = s.trim_start().as_bytes();
    if b.len() < 2 {
        return false;
    }
    match b[0] {
        b'{' | b'[' => {
            let c = b[1..].iter().copied().find(|c| *c > 32).unwrap_or(0);
            matches!(c, b'"' | b'}') || (b[0] == b'[' && (b"[]{-tfn".contains(&c) || c.is_ascii_digit()))
        }
        b'a' | b'O' | b'C' | b's' | b'E' => b[1] == b':' && b.get(2).is_some_and(u8::is_ascii_digit),
        _ => false,
    }
}

fn quote(s: &str) -> String {
    let mut o = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            '\t' => o.push_str("\\t"),
            c if (c as u32) < 32 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

impl Node {
    fn new(kind: Kind, text: impl Into<String>, children: Vec<Node>) -> Node {
        Node { key: String::new(), kind, text: text.into(), children }
    }

    fn write(&self, s: &mut String, depth: usize) {
        let list = self.kind == Kind::List;
        match self.kind {
            Kind::Text => return s.push_str(&quote(&self.text)),
            Kind::Word => return s.push_str(&self.text),
            Kind::Number if self.text.ends_with(|c: char| c.is_ascii_digit()) && !self.text.starts_with('+') => return s.push_str(&self.text),
            Kind::Number => return s.push_str(&quote(&self.text)),
            _ => {}
        }
        s.push(if list { '[' } else { '{' });
        let mut first = true;
        let mut next = |s: &mut String| {
            if !first {
                s.push(',');
            }
            first = false;
            s.push('\n');
            s.push_str(&"  ".repeat(depth + 1));
        };
        if self.kind == Kind::Object {
            next(s);
            s.push_str(&format!("\"__class\": {}", quote(&self.text)));
        }
        for c in &self.children {
            next(s);
            if !list {
                s.push_str(&quote(&c.key));
                s.push_str(": ");
            }
            c.write(s, depth + 1);
        }
        if !first {
            s.push('\n');
            s.push_str(&"  ".repeat(depth));
        }
        s.push(if list { ']' } else { '}' });
    }
}

/// JSON with new spacing and nothing else changed.
pub fn layout(s: &str, indent: bool) -> String {
    let mut out = Vec::with_capacity(s.len() * 2);
    let (mut depth, mut quoted, mut escaped, mut previous) = (0usize, false, false, 0);
    let line = |out: &mut Vec<u8>, depth: usize| {
        if indent {
            out.push(b'\n');
            out.resize(out.len() + depth * 2, b' ');
        }
    };
    for c in s.bytes() {
        if quoted {
            out.push(c);
            if escaped {
                escaped = false;
            } else if c == b'\\' {
                escaped = true;
            } else if c == b'"' {
                quoted = false;
            }
            continue;
        }
        if c <= 32 {
            continue;
        }
        let opened = matches!(previous, b'{' | b'[');
        if matches!(c, b'}' | b']') {
            depth = depth.saturating_sub(1);
            if !opened {
                line(&mut out, depth);
            }
        } else if opened {
            line(&mut out, depth);
        }
        out.push(c);
        match c {
            b'{' | b'[' => depth += 1,
            b'"' => quoted = true,
            b',' => line(&mut out, depth),
            b':' if indent => out.push(b' '),
            _ => {}
        }
        previous = c;
    }
    String::from_utf8_lossy(&out).into_owned()
}

struct Parser<'a> {
    b: &'a [u8],
    i: usize,
    broken: bool,
}

const MAX_DEPTH: usize = 200;

impl Parser<'_> {
    fn now(&self) -> u8 {
        self.b.get(self.i).copied().unwrap_or(0)
    }
    fn space(&mut self) {
        while self.i < self.b.len() && matches!(self.b[self.i], 1..=32) {
            self.i += 1;
        }
    }
    fn take(&mut self, c: u8) -> Option<()> {
        (self.i < self.b.len() && self.b[self.i] == c).then(|| self.i += 1)
    }
    fn slice(&self, from: usize, to: usize) -> String {
        String::from_utf8_lossy(&self.b[from..to]).into_owned()
    }
    /// Everything up to `end`, which is skipped.
    fn until(&mut self, end: u8) -> Option<String> {
        let j = self.i + self.b[self.i..].iter().position(|c| *c == end)?;
        let s = self.slice(self.i, j);
        self.i = j + 1;
        Some(s)
    }
    fn number(&mut self) -> Option<usize> {
        self.until(b':')?.parse().ok()
    }

    fn php(&mut self, depth: usize) -> Option<Node> {
        let t = *self.b.get(self.i).filter(|_| depth < MAX_DEPTH)?;
        self.i += 1;
        if t == b'N' {
            return self.take(b';').map(|_| Node::new(Kind::Word, "null", vec![]));
        }
        self.take(b':')?;
        let simple = |kind, text: String| Some(Node::new(kind, text, vec![]));
        match t {
            b'b' => simple(Kind::Word, if self.until(b';')? == "1" { "true" } else { "false" }.into()),
            b'i' => simple(Kind::Number, self.until(b';')?.parse::<i64>().ok()?.to_string()),
            b'd' => simple(Kind::Number, self.until(b';')?),
            b'r' | b'R' => simple(Kind::Text, format!("→ value {}", self.until(b';')?)),
            b's' => simple(Kind::Text, self.string()?),
            b'E' => simple(Kind::Text, self.string()?.replace(':', "::")),
            b'a' => {
                let n = self.number()?;
                let c = self.pairs(n, depth)?;
                let is_list = c.iter().enumerate().all(|(i, c)| c.key == i.to_string());
                Some(Node::new(if is_list { Kind::List } else { Kind::Map }, "", c))
            }
            b'O' | b'C' => {
                self.until(b':')?;
                self.take(b'"')?;
                let name = self.until(b'"')?;
                self.take(b':')?;
                let n = self.number()?;
                if t == b'O' {
                    let c = self.pairs(n, depth)?;
                    return Some(Node::new(Kind::Object, name, c));
                }
                self.take(b'{')?;
                let end = self.i.checked_add(n).filter(|e| self.b.get(*e) == Some(&b'}'))?;
                let mut data = Node::new(Kind::Text, self.slice(self.i, end), vec![]);
                data.key = "data".into();
                self.i = end + 1;
                Some(Node::new(Kind::Object, name, vec![data]))
            }
            _ => None,
        }
    }

    fn pairs(&mut self, n: usize, depth: usize) -> Option<Vec<Node>> {
        self.take(b'{')?;
        let mut out = Vec::new();
        while self.take(b'}').is_none() {
            let k = self.php(depth + 1).filter(|k| matches!(k.kind, Kind::Text | Kind::Number))?;
            let mut v = self.php(depth + 1)?;
            // Private and protected properties are stored as \0Class\0name and \0*\0name.
            v.key = if k.text.starts_with('\0') { k.text.rsplit('\0').next().unwrap_or_default().into() } else { k.text };
            out.push(v);
        }
        self.broken |= out.len() != n;
        Some(out)
    }

    /// `5:"hello";`, with the length in bytes. If the length is wrong, it looks for the real end.
    fn string(&mut self) -> Option<String> {
        let n = self.number()?;
        self.take(b'"')?;
        let ends = |j: usize| self.b.get(j) == Some(&b'"') && self.b.get(j + 1) == Some(&b';');
        let (start, exact) = (self.i, self.i.checked_add(n).filter(|j| ends(*j)));
        let end = match exact {
            Some(j) => j,
            None => (start..self.b.len()).find(|j| ends(*j) && self.b.get(j + 2).is_none_or(|c| b"sibdaOCNRrE}".contains(c)))?,
        };
        self.broken |= exact.is_none();
        self.i = end + 2;
        Some(self.slice(start, end))
    }

    /// Only checks JSON: its own text is shown.
    fn json(&mut self, depth: usize) -> Option<Node> {
        self.space();
        if depth >= MAX_DEPTH {
            return None;
        }
        let open = self.now();
        match open {
            b'{' | b'[' => {
                let end = if open == b'{' { b'}' } else { b']' };
                self.i += 1;
                self.space();
                if self.take(end).is_some() {
                    return Some(Node::new(Kind::Map, "", vec![]));
                }
                loop {
                    if open == b'{' {
                        self.space();
                        self.quoted()?;
                        self.space();
                        self.take(b':')?;
                    }
                    self.json(depth + 1)?;
                    self.space();
                    if self.take(end).is_some() {
                        return Some(Node::new(Kind::Map, "", vec![]));
                    }
                    self.take(b',')?;
                }
            }
            b'"' => self.quoted()?,
            _ => {
                let start = self.i;
                while matches!(self.now(), b'a'..=b'z' | b'0'..=b'9' | b'-' | b'+' | b'.' | b'E') {
                    self.i += 1;
                }
                let word = self.slice(start, self.i);
                let number = word.starts_with(|c: char| c == '-' || c.is_ascii_digit()) && word.parse::<f64>().is_ok();
                if !number && !["true", "false", "null"].contains(&word.as_str()) {
                    return None;
                }
            }
        }
        Some(Node::new(Kind::Word, "", vec![]))
    }

    fn quoted(&mut self) -> Option<()> {
        self.take(b'"')?;
        while self.i < self.b.len() {
            match self.b[self.i] {
                b'\\' => self.i += 2,
                b'"' => {
                    self.i += 1;
                    return Some(());
                }
                _ => self.i += 1,
            }
        }
        None
    }
}
