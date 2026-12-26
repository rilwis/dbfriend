//! Tables: what they hold, which rows to show, and changing them.

use super::mysql::{Connection, Result, Rows};
use super::sql;

pub const PAGE: usize = 1000;
/// Long values are cut here in the list, and loaded whole when they are opened.
pub const LONG: usize = 300;
const GONE: &str = "This row no longer exists. Refresh to see the current data.";

#[derive(Clone, Default, Debug)]
pub struct ColumnInfo {
    pub name: String,
    pub kind: String,
    pub collation: String,
    pub nullable: bool,
    pub generated: bool,
    /// The type as MySQL writes it. `kind` is in lower case.
    pub definition: String,
    pub key: String,
    pub default: Option<String>,
    pub extra: String,
    pub comment: String,
}

#[derive(Clone, Default, Debug)]
pub struct IndexInfo {
    pub name: String,
    pub unique: bool,
    pub kind: String,
    pub columns: Vec<String>,
}

#[derive(Clone, Default)]
pub struct Shape {
    pub columns: Vec<ColumnInfo>,
    /// Columns that identify one row: the primary key, or a unique index without NULLs.
    pub key: Vec<String>,
    pub indexes: Vec<IndexInfo>,
    pub collation: String,
    /// About how many rows the table has.
    pub rows: u64,
}

impl Shape {
    /// The columns as a list to show.
    pub fn column_list(&self) -> Rows {
        let row = |c: &ColumnInfo| {
            let default = c.default.clone().unwrap_or(if c.nullable { "NULL".into() } else { String::new() });
            vec![c.name.clone(), c.definition.clone(), if c.nullable { "YES" } else { "NO" }.into(), c.key.clone(), default, c.extra.clone(), c.collation.clone(), c.comment.clone()]
        };
        Rows::of(&["Name", "Type", "NULL", "Key", "Default", "Extra", "Collation", "Comment"], self.columns.iter().map(row).collect())
    }

    pub fn index_list(&self) -> Rows {
        let row = |i: &IndexInfo| vec![i.name.clone(), format!("{}{}", if i.unique { "UNIQUE " } else { "" }, i.kind), i.columns.join(", ")];
        Rows::of(&["Name", "Type", "Columns"], self.indexes.iter().map(row).collect())
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct TableInfo {
    pub name: String,
    pub is_view: bool,
}

const SYSTEM: [&str; 4] = ["information_schema", "performance_schema", "mysql", "sys"];

pub fn databases(c: &mut Connection) -> Result<Vec<String>> {
    let r = c.rows("SHOW DATABASES")?;
    let mut all: Vec<String> = (0..r.len()).filter_map(|i| r.text(i, 0)).collect();
    all.sort_by_key(|d| (SYSTEM.contains(&d.as_str()), d.to_lowercase()));
    Ok(all)
}

pub fn tables(c: &mut Connection, db: &str) -> Result<Vec<TableInfo>> {
    let r = c.rows(&format!("SHOW FULL TABLES FROM {}", sql::ident(db)))?;
    Ok((0..r.len()).filter_map(|i| Some(TableInfo { name: r.text(i, 0)?, is_view: r.text(i, 1)?.contains("VIEW") })).collect())
}

pub fn shape(c: &mut Connection, db: &str, table: &str) -> Result<Shape> {
    let from = format!("FROM {} FROM {}", sql::ident(table), sql::ident(db));
    let r = c.rows(&format!("SHOW FULL COLUMNS {from}"))?;
    let columns: Vec<ColumnInfo> = (0..r.len())
        .map(|i| {
            let get = |n| r.named(i, n).unwrap_or_default();
            let extra = get("Extra").to_uppercase();
            ColumnInfo {
                name: get("Field"),
                kind: get("Type").to_lowercase(),
                definition: get("Type"),
                key: get("Key"),
                default: r.named(i, "Default"),
                extra: get("Extra"),
                comment: get("Comment"),
                collation: get("Collation"),
                nullable: get("Null") == "YES",
                generated: extra.contains("GENERATED") && !extra.contains("DEFAULT_GENERATED"),
            }
        })
        .collect();
    let r = c.rows(&format!("SHOW INDEX {from}"))?;
    // Prefix and expression indexes can't identify a row by whole column values.
    let mut indexes: Vec<(IndexInfo, bool)> = Vec::new();
    for i in 0..r.len() {
        let name = r.named(i, "Key_name").unwrap_or_default();
        let (column, part) = (r.named(i, "Column_name"), r.named(i, "Sub_part"));
        let unique = r.named(i, "Non_unique").as_deref() == Some("0");
        let fits = unique && part.is_none() && column.as_ref().is_some_and(|n| columns.iter().any(|c| c.name == *n && !c.nullable));
        if indexes.last().is_none_or(|l| l.0.name != name) {
            indexes.push((IndexInfo { name, unique, kind: r.named(i, "Index_type").unwrap_or_default(), columns: vec![] }, true));
        }
        let last = indexes.last_mut().unwrap();
        last.1 &= fits;
        let label = column.unwrap_or_else(|| format!("({})", r.named(i, "Expression").unwrap_or_default()));
        last.0.columns.push(label + &part.map_or(String::new(), |p| format!("({p})")));
    }
    let key = indexes.iter().find(|i| i.0.name == "PRIMARY" && i.1).or(indexes.iter().find(|i| i.1)).map(|i| i.0.columns.clone()).unwrap_or_default();
    let r = c.rows(&format!("SELECT TABLE_COLLATION, TABLE_ROWS FROM information_schema.TABLES WHERE TABLE_SCHEMA = {} AND TABLE_NAME = {}", sql::string(db), sql::string(table)))?;
    let rows = r.text(0, 1).and_then(|n| n.parse().ok()).unwrap_or(0);
    Ok(Shape { columns, key, indexes: indexes.into_iter().map(|i| i.0).collect(), collation: r.text(0, 0).unwrap_or_default(), rows })
}

pub fn create_statement(c: &mut Connection, db: &str, t: &TableInfo) -> Result<String> {
    let kind = if t.is_view { "VIEW" } else { "TABLE" };
    Ok(c.rows(&format!("SHOW CREATE {kind} {}.{}", sql::ident(db), sql::ident(&t.name)))?.text(0, 1).unwrap_or_default())
}

// Changing columns

#[derive(Clone, Copy, PartialEq, Debug, Default)]
pub enum DefaultKind {
    #[default]
    None,
    Null,
    Value,
    Expression,
}

#[derive(Clone, PartialEq, Debug, Default)]
pub struct ColumnDraft {
    pub name: String,
    pub kind: String,
    pub collation: String,
    pub nullable: bool,
    pub default: DefaultKind,
    pub value: String,
    pub auto_increment: bool,
    pub on_update: String,
    pub invisible: bool,
    pub comment: String,
}

fn is_time(kind: &str) -> bool {
    let kind = kind.to_lowercase();
    kind.starts_with("timestamp") || kind.starts_with("datetime")
}

/// CURRENT_TIMESTAMP, with or without a precision.
fn is_now(s: &str) -> bool {
    let s = s.to_lowercase();
    s.strip_prefix("current_timestamp").is_some_and(|r| r.is_empty() || r.strip_prefix('(').and_then(|r| r.strip_suffix(')')).is_some_and(|n| n.bytes().all(|b| b.is_ascii_digit())))
}

impl ColumnDraft {
    pub fn of(c: &ColumnInfo, table_collation: &str) -> ColumnDraft {
        let extra = c.extra.to_uppercase();
        let on_update = extra.find("ON UPDATE ").map_or("", |i| c.extra[i + 10..].split(' ').next().unwrap_or(""));
        let (default, value) = match &c.default {
            Some(d) if extra.contains("DEFAULT_GENERATED") || (is_time(&c.kind) && is_now(d)) || c.kind.starts_with("bit") => (DefaultKind::Expression, d.replace("\\'", "'")),
            Some(d) => (DefaultKind::Value, d.clone()),
            None if c.nullable && !sql::is_long(&c.kind) => (DefaultKind::Null, String::new()),
            None => (DefaultKind::None, String::new()),
        };
        ColumnDraft {
            name: c.name.clone(),
            kind: c.definition.clone(),
            collation: if c.collation == table_collation { String::new() } else { c.collation.clone() },
            nullable: c.nullable,
            default,
            value,
            auto_increment: extra.contains("AUTO_INCREMENT"),
            on_update: on_update.into(),
            invisible: extra.contains("INVISIBLE"),
            comment: c.comment.clone(),
        }
    }

    /// Keeps `ON UPDATE CURRENT_TIMESTAMP` only while the type is still a time.
    pub fn set_kind(&mut self, kind: &str) {
        if kind != self.kind && !is_time(kind) {
            self.on_update.clear();
        }
        self.kind = kind.into();
    }

    pub fn sql(&self) -> String {
        let mut s = format!("{} {}", sql::ident(&self.name), self.kind);
        if !self.collation.is_empty() {
            s += &format!(" COLLATE {}", self.collation);
        }
        s += if self.nullable { " NULL" } else { " NOT NULL" };
        match self.default {
            DefaultKind::None => {}
            DefaultKind::Null => s += if self.nullable { " DEFAULT NULL" } else { "" },
            DefaultKind::Value => s += &format!(" DEFAULT {}", sql::string(&self.value)),
            DefaultKind::Expression => {
                let v = &self.value;
                let bits = v.to_lowercase().strip_prefix("b'").and_then(|r| r.strip_suffix('\'').map(|r| r.bytes().all(|b| b == b'0' || b == b'1'))) == Some(true);
                s += &if is_now(v) || bits || (v.starts_with('(') && v.ends_with(')')) { format!(" DEFAULT {v}") } else { format!(" DEFAULT ({v})") };
            }
        }
        if !self.on_update.is_empty() {
            s += &format!(" ON UPDATE {}", self.on_update);
        }
        if self.auto_increment {
            s += " AUTO_INCREMENT";
        }
        if self.invisible {
            s += " INVISIBLE";
        }
        if !self.comment.is_empty() {
            s += &format!(" COMMENT {}", sql::string(&self.comment));
        }
        s
    }
}

/// The columns of a new index, written like `email, name(20)`.
pub fn index_columns(list: &str, columns: &[ColumnInfo]) -> String {
    let part = |p: &str| {
        let length = p.strip_suffix(')').and_then(|r| r.rsplit_once('(')).filter(|(_, n)| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()));
        match length {
            Some((name, n)) if !columns.iter().any(|c| c.name == p) => format!("{}({n})", sql::ident(name.trim())),
            _ => sql::ident(p),
        }
    };
    list.split(',').map(str::trim).filter(|p| !p.is_empty()).map(part).collect::<Vec<_>>().join(", ")
}

// Conditions

#[derive(Clone, Debug, PartialEq, Default)]
pub struct Filter {
    /// Empty to look in every column, which only works with "contains".
    pub column: String,
    pub op: &'static str,
    pub value: String,
}

#[derive(Debug, PartialEq)]
pub enum Typed {
    Text,
    Unfinished,
    Condition(Filter),
}

pub const OPERATORS: [&str; 18] =
    ["=", "≠", "contains", "doesn't contain", "starts with", "ends with", "<", ">", "≤", "≥", "between", "in list", "matches regex", "is empty", "is not empty", "is NULL", "is not NULL", CUSTOM];
/// A condition written by the user, instead of a column and an operator.
pub const CUSTOM: &str = "SQL";

impl Filter {
    /// False while the condition still misses its value.
    pub fn is_complete(&self) -> bool {
        !self.value.trim().is_empty() || !Filter::takes_value(self.op) || ["=", "≠"].contains(&self.op)
    }

    pub fn takes_value(op: &str) -> bool {
        !op.starts_with("is ")
    }

    pub fn text(value: &str) -> Filter {
        Filter { column: String::new(), op: "contains", value: value.into() }
    }

    pub fn sql(&self, columns: &[ColumnInfo]) -> String {
        if self.op == CUSTOM {
            // The line break ends a comment, if there is one.
            return format!("({}\n)", self.value);
        }
        if self.column.is_empty() {
            let all: Vec<_> = columns
                .iter()
                .filter(|c| !c.kind.starts_with("bit") && !sql::is_shape(&c.kind))
                .map(|c| Filter { column: c.name.clone(), ..self.clone() }.sql(columns))
                .collect();
            return if all.is_empty() { "FALSE".into() } else { format!("({})", all.join(" OR ")) };
        }
        let info = columns.iter().find(|c| c.name == self.column).cloned().unwrap_or_default();
        let c = format!("t.{}", sql::ident(&self.column));
        let v = &self.value;
        let lit = |s: &str| sql::typed(s, &info.kind);
        // JSON compares with upper and lower case apart, and older character sets refuse text they can't hold.
        let convert = info.kind == "json" || (!info.collation.is_empty() && !info.collation.starts_with("utf8") && !v.is_ascii());
        let text = if convert { format!("CONVERT({c} USING utf8mb4)") } else { c.clone() };
        let like = |a: &str, b: &str| sql::string(&format!("{a}{}{b}", sql::like_pattern(v)));
        match self.op {
            "≠" => format!("{c} <> {}", lit(v)),
            "≤" => format!("{c} <= {}", lit(v)),
            "≥" => format!("{c} >= {}", lit(v)),
            "<" | ">" => format!("{c} {} {}", self.op, lit(v)),
            "contains" => format!("{text} LIKE {}", like("%", "%")),
            "doesn't contain" => format!("({text} NOT LIKE {} OR {c} IS NULL)", like("%", "%")),
            "starts with" => format!("{text} LIKE {}", like("", "%")),
            "ends with" => format!("{text} LIKE {}", like("%", "")),
            "matches regex" => format!("{text} REGEXP {}", sql::string(v)),
            "between" => {
                let lower = v.to_lowercase();
                let cut = [" and ", "..", ","].iter().find_map(|s| lower.find(s).map(|i| (i, s.len())));
                let (a, b) = cut.filter(|_| lower.len() == v.len()).map_or((v.as_str(), v.as_str()), |(i, n)| (&v[..i], &v[i + n..]));
                format!("{c} BETWEEN {} AND {}", lit(a.trim()), lit(b.trim()))
            }
            "in list" => format!("{c} IN ({})", v.split(',').map(|s| lit(s.trim())).collect::<Vec<_>>().join(", ")),
            "is empty" => format!("({c} IS NULL OR CONCAT({c}) = '')"),
            "is not empty" => format!("CONCAT({c}) <> ''"),
            "is NULL" => format!("{c} IS NULL"),
            "is not NULL" => format!("{c} IS NOT NULL"),
            _ => format!("{c} = {}", lit(v)),
        }
    }

    /// Understands what is typed in the search field as a condition, such as `id > 10`, `status = draft` or `meta_key: price`.
    pub fn typed(s: &str, columns: &[ColumnInfo]) -> Typed {
        let t = s.trim();
        // The longest name first, so that "post_id" wins over "post".
        let mut names: Vec<&str> = columns.iter().map(|c| c.name.as_str()).collect();
        names.sort_by_key(|n| std::cmp::Reverse(n.len()));
        for column in names {
            for name in [column.to_string(), format!("`{column}`")] {
                let Some(after) = t.get(name.len()..).filter(|_| t[..name.len()].to_lowercase() == name.to_lowercase()) else { continue };
                let rest = after.trim();
                let make = |op, value: &str| Typed::Condition(Filter { column: column.into(), op, value: value.into() });
                if after.starts_with(' ') {
                    let lower = rest.to_ascii_lowercase();
                    match lower.as_str() {
                        "is null" => return make("is NULL", ""),
                        "is not null" => return make("is not NULL", ""),
                        "is empty" => return make("is empty", ""),
                        "is not empty" => return make("is not empty", ""),
                        "is" | "is not" | "in" | "like" => return Typed::Unfinished,
                        _ => {}
                    }
                    for (word, op, trim) in [("in ", "in list", " ()"), ("like ", "contains", " %'\""), ("between ", "between", " ")] {
                        if lower.starts_with(word) {
                            let v = rest[word.len()..].trim_matches(|c| trim.contains(c));
                            return if v.is_empty() { Typed::Unfinished } else { make(op, v) };
                        }
                    }
                }
                for (mark, op) in [("!=", "≠"), ("<>", "≠"), (">=", "≥"), ("<=", "≤"), ("=", "="), (">", ">"), ("<", "<"), (":", "contains")] {
                    let Some(v) = rest.strip_prefix(mark).map(str::trim) else { continue };
                    if v.is_empty() {
                        return Typed::Unfinished;
                    }
                    let bare = ['\'', '"'].iter().find_map(|q| v.strip_prefix(*q)?.strip_suffix(*q)).unwrap_or(v);
                    return make(op, bare);
                }
            }
        }
        Typed::Text
    }
}

// Rows

/// Identifies one row: its key columns, each with its value written in SQL.
#[derive(Clone, Debug, PartialEq)]
pub struct Key(Vec<(String, String)>);

impl Key {
    fn sql(&self) -> String {
        self.0.iter().map(|(c, v)| format!("{} = {v}", sql::ident(c))).collect::<Vec<_>>().join(" AND ")
    }
}

/// What a change replaced, to undo it.
#[derive(Clone)]
pub struct Undo {
    pub column: usize,
    pub old: Option<String>,
    pub key: Key,
}

#[derive(Clone, Default)]
pub struct Request {
    pub db: String,
    pub table: String,
    pub shape: Shape,
    /// The search field. It always has to match.
    pub filter: Option<Filter>,
    pub conditions: Vec<Filter>,
    /// True if one of the conditions is enough.
    pub any: bool,
    /// The column and whether it goes up.
    pub sort: Option<(String, bool)>,
    pub page: usize,
}

impl Request {
    pub fn target(&self) -> String {
        format!("{}.{}", sql::ident(&self.db), sql::ident(&self.table))
    }

    /// Long values are cut only when the row has a key, so that the rest can be loaded later.
    pub fn is_cut(&self, c: &ColumnInfo) -> bool {
        !self.shape.key.is_empty() && sql::is_long(&c.kind)
    }

    fn condition(&self) -> String {
        let mut parts: Vec<_> = self.filter.iter().map(|f| f.sql(&self.shape.columns)).collect();
        let list: Vec<_> = self.conditions.iter().map(|f| f.sql(&self.shape.columns)).collect();
        if !list.is_empty() {
            parts.push(format!("({})", list.join(if self.any { " OR " } else { " AND " })));
        }
        if parts.is_empty() { String::new() } else { format!(" WHERE {}", parts.join(" AND ")) }
    }

    fn list(&self) -> String {
        let column = |c: &ColumnInfo| {
            let n = sql::ident(&c.name);
            if self.is_cut(c) { format!("LEFT(t.{n}, {}) AS {n}", LONG + 1) } else { format!("t.{n}") }
        };
        self.shape.columns.iter().map(column).collect::<Vec<_>>().join(", ")
    }

    /// One row, in the same form as the page.
    pub fn row(&self, c: &mut Connection, key: &Key) -> Result<Rows> {
        c.rows(&format!("SELECT {} FROM {} AS t WHERE {} LIMIT 1", self.list(), self.target(), key.sql()))
    }

    /// Asks for one row more than a page, to learn whether there is a next page.
    pub fn sql(&self) -> String {
        let down = if self.sort.as_ref().is_some_and(|s| !s.1) { " DESC" } else { "" };
        // The key makes the order complete, so no row shows up on two pages.
        let sorted = self.sort.as_ref().map(|s| &s.0);
        let order: Vec<_> = sorted.into_iter().chain(self.shape.key.iter().filter(|k| Some(*k) != sorted)).map(|n| format!("t.{}{down}", sql::ident(n))).collect();
        let order = if order.is_empty() { String::new() } else { format!(" ORDER BY {}", order.join(", ")) };
        format!("SELECT {} FROM {} AS t{}{order} LIMIT {} OFFSET {}", self.list(), self.target(), self.condition(), PAGE + 1, self.page * PAGE)
    }

    /// Gives up after two seconds.
    pub fn count_sql(&self) -> String {
        format!("SELECT /*+ MAX_EXECUTION_TIME(2000) */ COUNT(*) FROM {} AS t{}", self.target(), self.condition())
    }

    /// None if the table has no key.
    pub fn key(&self, rows: &Rows, row: usize) -> Option<Key> {
        if self.shape.key.is_empty() || row >= rows.len() {
            return None;
        }
        let part = |k: &String| {
            let i = self.shape.columns.iter().position(|c| c.name == *k && !self.is_cut(c))?;
            Some((k.clone(), rows.columns[i].literal(rows.get(row, i))))
        };
        self.shape.key.iter().map(part).collect::<Option<Vec<_>>>().map(Key)
    }

    /// One whole value.
    pub fn value(&self, c: &mut Connection, column: usize, key: &Key) -> Result<Option<String>> {
        let r = c.rows(&format!("SELECT {} FROM {} WHERE {} LIMIT 1", sql::ident(&self.shape.columns[column].name), self.target(), key.sql()))?;
        if r.len() == 1 { Ok(r.text(0, 0)) } else { Err(GONE.into()) }
    }

    /// Changes one cell. None is NULL.
    pub fn update(&self, c: &mut Connection, column: usize, value: Option<&str>, key: &Key) -> Result<Undo> {
        let info = &self.shape.columns[column];
        let old = self.value(c, column, key)?;
        let v = value.map_or("NULL".into(), |v| sql::typed(v, &info.kind));
        let done = c.query(&format!("UPDATE {} SET {} = {v} WHERE {} LIMIT 1", self.target(), sql::ident(&info.name), key.sql()))?;
        if done.affected != 1 {
            return Err(GONE.into());
        }
        let mut key = key.clone();
        key.0.iter_mut().filter(|k| k.0 == info.name).for_each(|k| k.1 = v.clone());
        Ok(Undo { column, old, key })
    }

    /// Columns that are left out get their default.
    pub fn insert(&self, c: &mut Connection, values: &[(usize, Option<String>)]) -> Result<u64> {
        let names: Vec<_> = values.iter().map(|(i, _)| sql::ident(&self.shape.columns[*i].name)).collect();
        let list: Vec<_> = values.iter().map(|(i, v)| v.as_ref().map_or("NULL".into(), |v| sql::typed(v, &self.shape.columns[*i].kind))).collect();
        c.query(&format!("INSERT INTO {} ({}) VALUES ({})", self.target(), names.join(", "), list.join(", "))).map(|o| o.insert_id)
    }

    /// All of them or none.
    pub fn delete(&self, c: &mut Connection, keys: &[Key]) -> Result<()> {
        c.query("START TRANSACTION")?;
        for key in keys {
            let done = c.query(&format!("DELETE FROM {} WHERE {} LIMIT 1", self.target(), key.sql()));
            if !matches!(&done, Ok(o) if o.affected == 1) {
                let _ = c.query("ROLLBACK");
                return Err(done.err().unwrap_or(GONE.into()));
            }
        }
        c.query("COMMIT").map(|_| ())
    }
}
