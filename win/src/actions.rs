//! Tables, databases, columns and indexes: making, changing and removing them. Import and export.

use crate::app::*;
use crate::core::file::{self, Content};
use crate::core::mysql::Login;
use crate::core::sql::{ident, is_shape};
use crate::core::table::{index_columns, ColumnDraft, DefaultKind, Filter, TableInfo};
use crate::form::{self, pick_file, statements, Field, Task};
use crate::tabs::View;
use windows::core::{w, HSTRING, PCWSTR};
use windows::Win32::Foundation::*;
use windows::Win32::UI::WindowsAndMessaging::*;

const TYPES: [&str; 20] = [
    "int", "int unsigned", "bigint", "bigint unsigned", "tinyint(1)", "decimal(10,2)", "double", "varchar(255)", "varchar(100)", "char(36)", "text", "longtext", "date", "datetime", "timestamp", "time", "json",
    "blob", "longblob", "enum('a','b')",
];
const SQL_FILES: &str = "SQL files\0*.sql\0";
const CSV_FILES: &str = "CSV files\0*.csv\0";

fn text(s: &str) -> Field {
    Field::Text(s.into())
}

fn choice(list: &[&str], at: usize) -> Field {
    Field::Choice(list.iter().map(|s| s.to_string()).collect(), at)
}

fn given(s: &str) -> Result<&str, String> {
    let s = s.trim();
    if s.is_empty() { Err("Enter a name.".into()) } else { Ok(s) }
}

impl App {
    fn own_login(&self) -> Login {
        Login { database: self.database.borrow().clone(), ..self.login.borrow().clone().unwrap_or_default() }
    }

    unsafe fn form(&self, title: &str, ok: &str, fields: Vec<(&str, Field)>, submit: &dyn Fn(HWND, &[String]) -> Result<Task, String>) -> Option<String> {
        self.settle();
        form::ask(self, self.own_login(), title, ok, fields, submit)
    }

    /// Asks first, then runs statements that remove something.
    unsafe fn run_after_asking(&self, heading: &str, warning: &str, button: &str, list: Vec<String>) -> bool {
        let login = self.own_login();
        self.form(heading, button, vec![(warning, Field::Note), ("You can’t undo this.", Field::Note)], &|_, _| Ok(statements(login.clone(), list.clone()))).is_some()
    }

    /// The menu of the list of tables.
    pub unsafe fn table_menu(&self, table: Option<TableInfo>) {
        const ITEMS: [(usize, PCWSTR, bool); 13] = [
            (1, w!("Open in New Tab"), true),
            (2, w!("Structure"), true),
            (3, w!("Export Table…"), true),
            (4, w!("Rename Table…"), true),
            (5, w!("Empty Table…"), true),
            (6, w!("Drop Table…"), true),
            (0, w!(""), true),
            (7, w!("New Table…"), false),
            (8, w!("Import SQL File…\tCtrl+Shift+I"), false),
            (9, w!("Export Database…"), false),
            (0, w!(""), false),
            (10, w!("New Database…"), false),
            (11, w!("Drop Database…"), false),
        ];
        let Ok(menu) = CreatePopupMenu() else { return };
        for (id, name, needs_table) in ITEMS {
            let is_view = table.as_ref().is_some_and(|t| t.is_view);
            if needs_table && table.is_none() {
                continue;
            }
            let grayed = is_view && [4, 5].contains(&id) || self.database.borrow().is_empty() && id != 10;
            let _ = AppendMenuW(menu, if id == 0 { MF_SEPARATOR } else if grayed { MF_STRING | MF_GRAYED } else { MF_STRING }, id, name);
        }
        let mut at = POINT::default();
        let _ = GetCursorPos(&mut at);
        let picked = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, at.x, at.y, None, self.window, None).0;
        let _ = DestroyMenu(menu);
        match (picked, table) {
            (1, Some(t)) => self.open_table(&t, false, View::Data),
            (2, Some(t)) => self.open_table(&t, false, View::Columns),
            (3, Some(t)) => self.export(vec![t]),
            (4, Some(t)) => self.rename_table(&t),
            (5, Some(t)) => self.empty_table(&t),
            (6, Some(t)) => self.drop_table(&t),
            (7, _) => self.new_table(),
            (8, _) => self.import(),
            (9, _) => self.export(self.tables.borrow().clone()),
            (10, _) => self.new_database(),
            (11, _) => self.drop_database(),
            _ => {}
        }
    }

    unsafe fn new_table(&self) {
        let login = self.own_login();
        let name = std::cell::RefCell::new(String::new());
        let fields = vec![("Name", text("")), ("It starts with an auto-increment id. Add columns next.", Field::Note)];
        let made = self.form("New Table", "Create", fields, &|_, v| {
            *name.borrow_mut() = given(&v[0])?.into();
            Ok(statements(login.clone(), vec![format!("CREATE TABLE {} (id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY)", ident(&name.borrow()))]))
        });
        if made.is_some() {
            self.load_tables();
            self.open_table(&TableInfo { name: name.take(), is_view: false }, false, View::Columns);
        }
    }

    unsafe fn rename_table(&self, t: &TableInfo) {
        let login = self.own_login();
        let done = self.form(&format!("Rename {}", t.name), "Rename", vec![("New name", text(&t.name))], &|_, v| {
            let name = given(&v[0])?;
            let list = if name == t.name { vec![] } else { vec![format!("RENAME TABLE {} TO {}", ident(&t.name), ident(name))] };
            Ok(statements(login.clone(), list))
        });
        if done.is_some() {
            self.forget(&login.database, Some(&t.name));
            self.load_tables();
        }
    }

    unsafe fn empty_table(&self, t: &TableInfo) {
        if self.run_after_asking(&format!("Empty {}?", t.name), "Every row in the table is deleted.", "Empty Table", vec![format!("TRUNCATE TABLE {}", ident(&t.name))]) {
            self.reload_table(&t.name);
        }
    }

    unsafe fn drop_table(&self, t: &TableInfo) {
        let db = self.database.borrow().clone();
        let kind = if t.is_view { "VIEW" } else { "TABLE" };
        if self.run_after_asking(&format!("Drop {}?", t.name), "Its structure and all its rows are deleted.", "Drop", vec![format!("DROP {kind} {}", ident(&t.name))]) {
            self.forget(&db, Some(&t.name));
            self.load_tables();
        }
    }

    unsafe fn new_database(&self) {
        let login = Login { database: String::new(), ..self.own_login() };
        let name = std::cell::RefCell::new(String::new());
        let made = self.form("New Database", "Create", vec![("Name", text("")), ("Uses utf8mb4 text.", Field::Note)], &|_, v| {
            *name.borrow_mut() = given(&v[0])?.into();
            Ok(statements(login.clone(), vec![format!("CREATE DATABASE {} CHARACTER SET utf8mb4", ident(&name.borrow()))]))
        });
        if made.is_some() {
            self.load_databases(Some(name.take()));
        }
    }

    unsafe fn drop_database(&self) {
        let login = Login { database: String::new(), ..self.own_login() };
        let db = self.database.borrow().clone();
        let warning = format!("All {} tables and their rows are deleted. You can’t undo this.", self.tables.borrow().len());
        let done = self.form(&format!("Drop the database {db}?"), "Drop", vec![(&warning, Field::Note), ("Type its name", text(""))], &|_, v| {
            if v[1] != db {
                return Err("The name doesn’t match.".into());
            }
            Ok(statements(login.clone(), vec![format!("DROP DATABASE {}", ident(&db))]))
        });
        if done.is_some() {
            self.forget(&db, None);
            self.load_databases(None);
        }
    }

    // Columns and indexes

    unsafe fn alter(&self, title: &str, ok: &str, fields: Vec<(&str, Field)>, change: &dyn Fn(&[String]) -> Result<Option<String>, String>) {
        let Some(target) = self.base.borrow().as_ref().map(|q| q.target()) else { return };
        let login = self.own_login();
        let done = self.form(title, ok, fields, &|_, v| {
            let list = change(v)?.into_iter().map(|c| format!("ALTER TABLE {target} {c}")).collect();
            Ok(statements(login.clone(), list))
        });
        if done.is_some() {
            self.reload();
        }
    }

    pub unsafe fn add_part(&self) {
        if self.tab(|t| t.is_view) == Some(true) {
            return self.set_status("A view has no columns or indexes of its own. Change it with SQL.", true);
        }
        match self.view() {
            Some(View::Columns) => self.column_form(None),
            Some(View::Indexes) => {
                let columns = self.base.borrow().as_ref().map(|q| q.shape.columns.clone()).unwrap_or_default();
                const KINDS: [&str; 4] = ["INDEX", "UNIQUE INDEX", "FULLTEXT INDEX", "PRIMARY KEY"];
                let fields = vec![("Type", choice(&KINDS, 0)), ("Columns", text("")), ("Name", text("")), ("Columns are written like: email, name(20). The name is optional.", Field::Note)];
                self.alter("Add Index", "Add", fields, &|v| {
                    let list = index_columns(&v[1], &columns);
                    if list.is_empty() {
                        return Err("Enter at least one column.".into());
                    }
                    let kind = KINDS[v[0].parse().unwrap_or(0).min(3)];
                    let name = v[2].trim();
                    let name = if kind == "PRIMARY KEY" || name.is_empty() { String::new() } else { format!("{} ", ident(name)) };
                    Ok(Some(format!("ADD {kind} {name}({list})")))
                });
            }
            _ => {}
        }
    }

    /// Changes the selected column. An index can only be dropped and added again.
    pub unsafe fn edit_part(&self) {
        if self.view() != Some(View::Columns) || self.tab(|t| t.is_view) == Some(true) {
            return;
        }
        let Some(row) = self.row() else { return };
        let Some(c) = self.base.borrow().as_ref().and_then(|q| q.shape.columns.get(row).cloned()) else { return };
        // Rewriting these would lose parts that MySQL doesn't report here.
        if c.generated || is_shape(&c.kind) {
            return self.warn("This column can’t be edited here", &format!("Change {} columns with ALTER TABLE in a SQL tab.", if c.generated { "generated" } else { "spatial" }));
        }
        self.column_form(Some(row));
    }

    unsafe fn column_form(&self, row: Option<usize>) {
        let Some(shape) = self.base.borrow().as_ref().map(|q| q.shape.clone()) else { return };
        let old = row.and_then(|r| shape.columns.get(r));
        let start = old.map_or(ColumnDraft { kind: "varchar(255)".into(), nullable: true, ..Default::default() }, |c| ColumnDraft::of(c, &shape.collation));
        let others: Vec<String> = shape.columns.iter().map(|c| c.name.clone()).filter(|n| old.is_none_or(|o| o.name != *n)).collect();
        let places = [if old.is_none() { "Last" } else { "Keep position" }.to_string(), "First".into()].into_iter().chain(others.iter().map(|n| format!("After {n}"))).collect();
        let fields = vec![
            ("Name", text(&start.name)),
            ("Type", Field::Combo(&TYPES, start.kind.clone())),
            ("Allow NULL", Field::Check(start.nullable)),
            ("Default", choice(&["No default", "NULL", "Text or number", "Expression"], start.default as usize)),
            ("Value", text(&start.value)),
            ("Auto increment", Field::Check(start.auto_increment)),
            ("Position", Field::Choice(places, 0)),
            ("Comment", text(&start.comment)),
        ];
        self.alter(if old.is_none() { "Add Column" } else { "Edit Column" }, if old.is_none() { "Add" } else { "Save" }, fields, &|v| {
            let mut d = start.clone();
            d.name = v[0].trim().into();
            d.set_kind(v[1].trim());
            d.nullable = v[2] == "1";
            d.default = [DefaultKind::None, DefaultKind::Null, DefaultKind::Value, DefaultKind::Expression][v[3].parse().unwrap_or(0).min(3)];
            d.value = v[4].clone();
            d.auto_increment = v[5] == "1";
            d.comment = v[7].clone();
            if d.name.is_empty() || d.kind.is_empty() {
                return Err("A column needs a name and a type.".into());
            }
            let place: usize = v[6].parse().unwrap_or(0);
            if old.is_some() && d == start && place == 0 {
                return Ok(None);
            }
            let position = match place {
                0 => String::new(),
                1 => " FIRST".into(),
                n => others.get(n - 2).map_or(String::new(), |o| format!(" AFTER {}", ident(o))),
            };
            let verb = old.map_or("ADD COLUMN".into(), |o| format!("CHANGE COLUMN {}", ident(&o.name)));
            Ok(Some(format!("{verb} {}{position}", d.sql())))
        });
    }

    pub unsafe fn drop_part(&self) {
        let (Some(row), Some(q)) = (self.row(), self.base.borrow().clone()) else { return };
        if self.tab(|t| t.is_view) == Some(true) {
            return;
        }
        let (heading, warning, button, change) = match self.view() {
            Some(View::Columns) => {
                let Some(c) = q.shape.columns.get(row) else { return };
                (format!("Drop the column {}?", c.name), format!("Its values in every row of {} are deleted.", q.table), "Drop Column", format!("DROP COLUMN {}", ident(&c.name)))
            }
            Some(View::Indexes) => {
                let Some(i) = q.shape.indexes.get(row) else { return };
                let change = if i.name == "PRIMARY" { "DROP PRIMARY KEY".into() } else { format!("DROP INDEX {}", ident(&i.name)) };
                (format!("Drop the index {}?", i.name), "The rows stay. Queries that used it may become slower.".into(), "Drop Index", change)
            }
            _ => return,
        };
        if self.run_after_asking(&heading, &warning, button, vec![format!("ALTER TABLE {} {change}", q.target())]) {
            self.reload();
        }
    }

    // Conditions

    /// Shows only rows with the value of the current cell.
    pub unsafe fn filter_by_cell(&self) {
        let Some((column, value)) = self.cell_value() else { return };
        self.add_condition(Some(match value {
            Some(value) => Filter { column, op: "=", value },
            None => Filter { column, op: "is NULL", value: String::new() },
        }));
    }

    // Import and export

    pub unsafe fn export_current(&self) {
        match self.view() {
            Some(View::Query) => self.export_result(),
            Some(_) if self.tab(|t| t.db == *self.database.borrow()) == Some(true) => {
                let table = self.tab(|t| TableInfo { name: t.title.clone(), is_view: t.is_view });
                self.export(table.into_iter().collect());
            }
            _ => self.export(self.tables.borrow().clone()),
        }
    }

    unsafe fn export(&self, tables: Vec<TableInfo>) {
        let (login, db) = (self.own_login(), self.database.borrow().clone());
        if db.is_empty() || tables.is_empty() {
            return;
        }
        let one = (tables.len() == 1).then(|| tables[0].name.clone());
        let title = one.as_ref().map_or(format!("Export {db}"), |n| format!("Export {n}"));
        let formats: &[&str] = if one.is_some() { &["SQL", "CSV"] } else { &["SQL"] };
        let fields = vec![("Format", choice(formats, 0)), ("Content", choice(&["Structure and data", "Structure only", "Data only"], 0)), ("Replace tables that already exist", Field::Check(true)), ("CSV holds the rows only.", Field::Note)];
        let saved = self.form(&title, "Export…", fields, &|window, v| {
            let is_csv = v[0] == "1";
            let name = one.clone().unwrap_or(db.clone());
            let (kinds, end) = if is_csv { (CSV_FILES, w!("csv")) } else { (SQL_FILES, w!("sql")) };
            let Some(path) = pick_file(window, true, &format!("{name}{}", if is_csv { ".csv" } else { ".sql" }), kinds, end) else { return Err(String::new()) };
            let what = Content { structure: v[1] != "2", data: v[1] != "1", drop: v[2] == "1" };
            let (login, db, tables) = (login.clone(), db.clone(), tables.clone());
            Ok(Box::new(move |report| {
                let mut c = report.connect(&login, false)?;
                let tell = |n: u64| report.tell(format!("Exporting… {n} rows"));
                if is_csv {
                    file::export_csv(&mut c, &db, &name, &path, &report.cancel, &tell)?;
                } else {
                    file::export_sql(&mut c, &db, &tables, what, &path, &report.cancel, &tell)?;
                }
                Ok(path.display().to_string())
            }))
        });
        if let Some(path) = saved {
            self.set_status(format!("Exported to {path}"), false);
        }
    }

    /// The rows that a statement returned, as CSV.
    unsafe fn export_result(&self) {
        if self.doc.borrow().rows.columns.is_empty() {
            return self.set_status("Run a statement that returns rows first.", true);
        }
        let Some(path) = pick_file(self.window, true, "result.csv", CSV_FILES, w!("csv")) else { return };
        let result = file::save_csv(&self.doc.borrow().rows, &path);
        match result {
            Ok(()) => self.set_status(format!("Exported to {}", path.display()), false),
            Err(e) => self.set_status(e, true),
        }
    }

    pub unsafe fn import(&self) {
        self.settle();
        let Some(path) = pick_file(self.window, false, "", SQL_FILES, w!("sql")) else { return };
        let size = std::fs::metadata(&path).map_or(0, |m| m.len());
        let name = path.file_name().unwrap_or_default().to_string_lossy().into_owned();
        let databases = self.databases.borrow().clone();
        let at = databases.iter().position(|d| *d == *self.database.borrow()).unwrap_or(0);
        let about = format!("{name}, {:.1} MB", size as f64 / 1e6);
        let login = self.own_login();
        let done = self.form("Import SQL File", "Import", vec![(&about, Field::Note), ("Database", Field::Choice(databases.clone(), at)), ("It stops at the first error. What ran before stays.", Field::Note)], &|_, v| {
            let database = v[1].parse::<usize>().ok().and_then(|i| databases.get(i).cloned()).ok_or("Choose a database.")?;
            let (login, path) = (Login { database, ..login.clone() }, path.clone());
            Ok(Box::new(move |report| {
                let mut c = report.connect(&login, true)?;
                let tell = |n: u64| report.tell(format!("Importing… {}%", n * 100 / size.max(1)));
                file::import(&mut c, &path, &report.cancel, &tell).map(|n| n.to_string())
            }))
        });
        // Also after an error: a part of the file may have run.
        self.load_databases(Some(self.database.borrow().clone()));
        self.reload();
        if let Some(n) = done {
            shell_note(self, &format!("Imported {name}"), &format!("{n} statements ran."));
        }
    }
}

unsafe fn shell_note(app: &App, heading: &str, text: &str) {
    let _ = MessageBoxW(Some(app.window), &HSTRING::from(format!("{heading}\n\n{text}")), w!("DBFriend"), MB_OK | MB_ICONINFORMATION);
}
