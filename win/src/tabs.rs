//! Tabs: a table (its rows, columns or indexes) or a page of SQL. The tab in front lives in the controls and in `App`;
//! the others are parked in `Tab`.

use crate::app::*;
use crate::connect::Worker;
use crate::core::mysql::{Login, Rows};
use crate::core::sql;
use crate::core::table::{self, Filter, Request, TableInfo, Typed, PAGE};
use crate::filters::Condition;
use crate::grid::Doc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Instant;
use windows::Win32::Graphics::Gdi::InvalidateRect;
use windows::Win32::UI::Controls::*;
use windows::Win32::UI::WindowsAndMessaging::*;

/// The SQL tab shows at most this many rows.
const RESULT_ROWS: usize = 10_000;
/// From this size on, a search waits for Return.
const BIG: u64 = 300_000;

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum View {
    Data,
    Columns,
    Indexes,
    Query,
}

pub struct Tab {
    pub title: String,
    pub db: String,
    pub is_view: bool,
    pub view: View,
    /// Opened with one click: the next table takes its place.
    pub is_preview: bool,
    pub is_running: bool,
    /// The number of its newest load. Jobs and answers for an older one are ignored.
    load: Arc<AtomicUsize>,
    /// Each page of SQL has its own connection, so a long statement holds up nothing else.
    worker: Option<Worker>,
    /// Something changed while it was in the back.
    is_old: bool,
    /// Answers that came while it was in the back.
    waiting: Vec<Message>,
    doc: Doc,
    base: Option<Request>,
    column: usize,
    row: Option<usize>,
    search: String,
    conditions: Vec<Condition>,
    any: bool,
    query: String,
    status: (String, bool),
}

impl Tab {
    fn new(title: &str, db: &str, view: View) -> Tab {
        Tab {
            title: title.into(),
            db: db.into(),
            is_view: false,
            view,
            is_preview: false,
            is_running: false,
            load: Arc::default(),
            worker: None,
            is_old: false,
            waiting: vec![],
            doc: Doc::default(),
            base: None,
            column: 0,
            row: None,
            search: String::new(),
            conditions: vec![],
            any: false,
            query: String::new(),
            status: Default::default(),
        }
    }

    fn load(&self) -> usize {
        self.load.load(Ordering::Relaxed)
    }
}

impl App {
    /// The tab in front.
    pub fn tab<R>(&self, f: impl FnOnce(&mut Tab) -> R) -> Option<R> {
        self.tabs.borrow_mut().get_mut(self.active.get()).map(f)
    }

    fn front<R>(&self, f: impl FnOnce(&Tab) -> R) -> Option<R> {
        self.tabs.borrow().get(self.active.get()).map(f)
    }

    pub fn view(&self) -> Option<View> {
        self.front(|t| t.view)
    }

    pub fn is_running(&self) -> bool {
        self.front(|t| t.is_running).unwrap_or(false)
    }

    pub fn newest(&self) -> usize {
        self.front(|t| t.load()).unwrap_or(0)
    }

    pub fn new_load(&self) -> usize {
        self.counter.set(self.counter.get() + 1);
        let n = self.counter.get();
        self.tab(|t| t.load.store(n, Ordering::Relaxed));
        n
    }

    pub unsafe fn request(&self) -> Option<Request> {
        if self.view() == Some(View::Data) { self.base.borrow().clone() } else { None }
    }

    /// Saves what is being typed in the rows.
    pub unsafe fn settle(&self) {
        self.commit();
        self.leave_draft();
    }

    /// A tab that is worked in stays open.
    pub unsafe fn pin(&self) {
        if self.tab(|t| std::mem::replace(&mut t.is_preview, false)) == Some(true) {
            let _ = InvalidateRect(Some(self.window), None, false);
        }
    }

    unsafe fn park(&self) {
        let _ = KillTimer(Some(self.window), SEARCH_TIMER);
        let (search, query, row) = (self.text(SEARCH), self.text(QUERY), self.row());
        let conditions = self.conditions();
        self.tab(|t| {
            t.doc = self.doc.take();
            t.base = self.base.take();
            t.column = self.column.get();
            t.row = row;
            t.search = search;
            t.query = query;
            t.conditions = conditions;
            t.any = self.any.get();
            t.status = self.status.borrow().clone();
        });
    }

    /// Fills the controls from the tab that is now in front.
    unsafe fn unpark(&self) {
        let parked = self.tab(|t| {
            let doc = std::mem::take(&mut t.doc);
            *self.base.borrow_mut() = t.base.take();
            self.any.set(t.any);
            (doc, t.column, t.row, std::mem::take(&mut t.search), std::mem::take(&mut t.query), std::mem::take(&mut t.conditions), std::mem::take(&mut t.status), std::mem::take(&mut t.waiting), std::mem::replace(&mut t.is_old, false) || matches!(t.view, View::Columns | View::Indexes))
        });
        self.is_filling.set(true);
        let Some((doc, column, row, search, query, conditions, status, waiting, is_old)) = parked else {
            *self.base.borrow_mut() = None;
            self.set_conditions(&[]);
            set_text(self.get(SEARCH), "");
            self.is_filling.set(false);
            self.show_rows(Doc::default(), true);
            self.set_status("", false);
            self.show_controls();
            return self.mark_table();
        };
        set_text(self.get(SEARCH), &search);
        set_text(self.get(QUERY), &query);
        self.set_conditions(&conditions);
        self.is_filling.set(false);
        self.show_rows(doc, true);
        *self.status.borrow_mut() = status;
        self.show_controls();
        if let Some(row) = row {
            self.select(row);
            send(self.grid, LVM_ENSUREVISIBLE, row, 0);
            self.set_column(column);
        }
        self.mark_table();
        if is_old {
            self.reload();
        } else {
            waiting.into_iter().for_each(|m| self.handle(m));
        }
    }

    pub unsafe fn activate(&self, i: usize) {
        if i == self.active.get() || i >= self.tabs.borrow().len() {
            return;
        }
        self.settle();
        self.park();
        self.active.set(i);
        self.unpark();
        self.focus(if self.view() == Some(View::Query) { QUERY } else { GRID });
    }

    pub unsafe fn next_tab(&self, back: bool) {
        let n = self.tabs.borrow().len();
        if n > 1 {
            self.activate((self.active.get() + if back { n - 1 } else { 1 }) % n);
        }
    }

    unsafe fn add_tab(&self, tab: Tab) {
        self.settle();
        self.park();
        let mut tabs = self.tabs.borrow_mut();
        let at = if tabs.is_empty() { 0 } else { self.active.get() + 1 };
        tabs.insert(at, tab);
        drop(tabs);
        self.active.set(at);
        self.unpark();
    }

    pub unsafe fn close_tab(&self, i: usize) {
        if i >= self.tabs.borrow().len() {
            return;
        }
        let is_front = i == self.active.get();
        let has_text = {
            let tabs = self.tabs.borrow();
            tabs[i].view == View::Query && !(if is_front { self.text(QUERY) } else { tabs[i].query.clone() }).trim().is_empty()
        };
        if has_text && !self.ask("Close this SQL tab?", "Its text is not saved.") {
            return;
        }
        if is_front {
            self.settle();
            self.park();
        }
        let tab = self.tabs.borrow_mut().remove(i);
        if let (true, Some(w)) = (tab.is_running, &tab.worker) {
            w.cancel();
        }
        let active = self.active.get();
        let last = self.tabs.borrow().len().saturating_sub(1);
        self.active.set(if i < active { active - 1 } else { active.min(last) });
        if is_front {
            self.unpark();
        }
        let _ = InvalidateRect(Some(self.window), None, false);
    }

    /// Closes the tabs of tables that are gone, without saving anything in them.
    pub unsafe fn forget(&self, db: &str, table: Option<&str>) {
        loop {
            let found = self.tabs.borrow().iter().position(|t| t.view != View::Query && t.db == db && table.is_none_or(|n| n == t.title));
            let Some(i) = found else { break };
            if i == self.active.get() {
                self.show_rows(Doc::default(), true);
            }
            self.close_tab(i);
        }
    }

    pub unsafe fn close_all(&self) {
        self.settle();
        for t in self.tabs.borrow_mut().drain(..) {
            if let (true, Some(w)) = (t.is_running, &t.worker) {
                w.cancel();
            }
        }
        self.active.set(0);
        self.doc.take();
        self.unpark();
    }

    pub fn stop_all(&self) {
        for t in self.tabs.borrow().iter().filter(|t| t.is_running) {
            if let Some(w) = &t.worker {
                w.cancel();
            }
        }
    }

    // Tables

    /// The table that is selected in the list.
    pub unsafe fn listed_table(&self) -> Option<TableInfo> {
        let i = usize::try_from(send(self.get(TABLES), LB_GETCURSEL, 0, 0)).ok()?;
        self.listed.borrow().get(i).cloned()
    }

    /// Selects the open table in the list.
    pub unsafe fn mark_table(&self) {
        let open = self.tab(|t| (t.view != View::Query && t.db == *self.database.borrow()).then(|| t.title.clone())).flatten();
        let at = self.listed.borrow().iter().position(|t| Some(&t.name) == open.as_ref());
        send(self.get(TABLES), LB_SETCURSEL, at.unwrap_or(usize::MAX), 0);
    }

    pub unsafe fn open_table(&self, table: &TableInfo, is_preview: bool, view: View) {
        // First, because saving a change keeps a tab that was only looked at.
        self.settle();
        let db = self.database.borrow().clone();
        let is_it = |t: &Tab| t.view != View::Query && t.db == db && t.title == table.name;
        let found = self.tabs.borrow().iter().position(is_it);
        if let Some(i) = found {
            self.activate(i);
            if !is_preview {
                self.pin();
            }
            if view != View::Data {
                self.set_view(view);
            }
            return;
        }
        let mut tab = Tab::new(&table.name, &db, view);
        tab.is_view = table.is_view;
        tab.is_preview = is_preview;
        tab.base = Some(Request { db, table: table.name.clone(), ..Default::default() });
        tab.is_old = true;
        let preview = self.tabs.borrow().iter().position(|t| t.is_preview).filter(|_| is_preview);
        if let Some(i) = preview {
            // Takes the place of the table that was only looked at.
            if i == self.active.get() {
                self.park();
                self.tabs.borrow_mut()[i] = tab;
                return self.unpark();
            }
            self.tabs.borrow_mut().remove(i);
            if i < self.active.get() {
                self.active.set(self.active.get() - 1);
            }
        }
        self.add_tab(tab);
    }

    pub unsafe fn set_view(&self, view: View) {
        if [None, Some(View::Query), Some(view)].contains(&self.view()) {
            return;
        }
        self.settle();
        self.tab(|t| t.view = view);
        self.show_rows(Doc::default(), true);
        self.show_controls();
        self.reload();
    }

    /// Loads what the tab shows again.
    pub unsafe fn reload(&self) {
        let Some(q) = self.base.borrow().clone() else { return };
        let is_view = self.tab(|t| t.is_view).unwrap_or(false);
        match self.view() {
            Some(View::Data) => self.open(q),
            Some(View::Columns | View::Indexes) => {
                let load = self.new_load();
                self.work(move |c, post| {
                    let info = TableInfo { name: q.table.clone(), is_view };
                    let result = table::shape(c, &q.db, &q.table).and_then(|shape| Ok((Request { shape, ..q.clone() }, table::create_statement(c, &q.db, &info)?)));
                    post(Message::Shape(load, result));
                });
            }
            _ => {}
        }
    }

    /// Loads one page. The shape of the table is read again each time, so a change made elsewhere shows up.
    pub unsafe fn open(&self, mut q: Request) {
        let load = self.new_load();
        let Some(newest) = self.tab(|t| t.load.clone()) else { return };
        self.set_status(format!("Loading {}…", q.table), false);
        self.work(move |c, post| {
            if newest.load(Ordering::Relaxed) != load {
                return;
            }
            let result = table::shape(c, &q.db, &q.table).and_then(|shape| {
                q.shape = shape;
                // A column that was sorted or searched may be gone.
                let has = |name: &str| name.is_empty() || q.shape.columns.iter().any(|c| c.name == name);
                q.sort = q.sort.take().filter(|s| has(&s.0));
                q.filter = q.filter.take().filter(|f| has(&f.column));
                q.conditions = std::mem::take(&mut q.conditions).into_iter().filter(|f| f.op == table::CUSTOM || has(&f.column)).collect();
                c.rows(&q.sql())
            });
            let count = result.as_ref().is_ok_and(|r| r.len() > PAGE || q.page > 0).then(|| q.count_sql());
            post(Message::Page(load, result.map(|r| (q, r))));
            if let Some(sql) = count {
                post(Message::Count(load, c.rows(&sql).ok().and_then(|r| r.text(0, 0))));
            }
        });
    }

    pub unsafe fn refresh(&self) {
        self.settle();
        self.load_tables();
        self.reload();
    }

    pub unsafe fn turn_page(&self, forward: bool) {
        self.settle();
        if let Some(mut q) = self.request() {
            q.page = if forward { q.page + 1 } else { q.page.saturating_sub(1) };
            self.open(q);
        }
    }

    pub unsafe fn sort(&self, column: usize) {
        self.settle();
        let Some(mut q) = self.request() else { return };
        let Some(name) = q.shape.columns.get(column).map(|c| c.name.clone()) else { return };
        q.sort = match q.sort {
            Some((n, true)) if n == name => Some((name, false)),
            Some((n, false)) if n == name => None,
            _ => Some((name, true)),
        };
        q.page = 0;
        self.open(q);
    }

    /// After a short rest in typing.
    pub unsafe fn search_typed(&self) {
        let _ = KillTimer(Some(self.window), SEARCH_TIMER);
        if self.base.borrow().as_ref().is_some_and(|q| q.shape.rows >= BIG) {
            return self.set_status("Press Enter to search this large table", false);
        }
        self.search(false);
    }

    /// Runs the search field and the conditions. `now` is false while the person still types.
    pub unsafe fn search(&self, now: bool) {
        let _ = KillTimer(Some(self.window), SEARCH_TIMER);
        let Some(mut q) = self.request() else { return };
        let text = self.text(SEARCH);
        let filter = match Filter::typed(&text, &q.shape.columns) {
            _ if text.trim().is_empty() => None,
            Typed::Condition(f) => Some(f),
            Typed::Unfinished if !now => return,
            _ => Some(Filter::text(text.trim())),
        };
        let conditions: Vec<Filter> = self.conditions().into_iter().filter(|c| c.on && c.filter.is_complete()).map(|c| c.filter).collect();
        let any = self.any.get() && conditions.len() > 1;
        if now || filter != q.filter || conditions != q.conditions || any != q.any {
            self.settle();
            (q.filter, q.conditions, q.any, q.page) = (filter, conditions, any, 0);
            self.pin();
            self.open(q);
        }
    }

    /// Shows a table again after it was emptied.
    pub unsafe fn reload_table(&self, table: &str) {
        let db = self.database.borrow().clone();
        let found = self.tabs.borrow().iter().position(|t| t.view != View::Query && t.db == db && t.title == table);
        match found {
            Some(i) if i == self.active.get() => self.reload(),
            Some(i) => self.tabs.borrow_mut()[i].is_old = true,
            None => {}
        }
    }

    // SQL

    pub unsafe fn new_query(&self) {
        let start = self.base.borrow().as_ref().filter(|_| self.view() != Some(View::Query)).map(|q| format!("SELECT * FROM {} LIMIT 100;", if q.db == *self.database.borrow() { sql::ident(&q.table) } else { q.target() }));
        let mut tab = Tab::new("SQL", &self.database.borrow(), View::Query);
        tab.query = start.unwrap_or_default();
        tab.status.0 = "Ctrl+Enter runs the statement at the cursor, Ctrl+Shift+Enter runs all of them".into();
        self.add_tab(tab);
        self.focus(QUERY);
    }

    pub unsafe fn stop(&self) {
        self.tab(|t| t.worker.as_ref().map(|w| w.cancel()));
    }

    pub unsafe fn run_sql(&self, all: bool) {
        let text = self.text(QUERY);
        let (mut start, mut end) = (0u32, 0u32);
        send(self.get(QUERY), EM_GETSEL, &mut start as *mut _ as usize, &mut end as *mut _ as isize);
        let (start, end) = (sql::offset(&text, start as usize), sql::offset(&text, end as usize));
        let list: Vec<String> = if all {
            sql::split(&text).into_iter().map(|r| text[r].into()).collect()
        } else if start < end {
            sql::split(&text[start..end]).into_iter().map(|r| text[start..end][r].into()).collect()
        } else {
            sql::statement_at(start, &text).into_iter().map(|r| text[r].into()).collect()
        };
        let Some(login) = self.login.borrow().clone().filter(|_| !list.is_empty() && self.view() == Some(View::Query)) else { return };
        let load = self.new_load();
        let post = self.poster();
        self.show_rows(Doc::default(), true);
        self.set_status("Running…", false);
        self.tab(|t| {
            t.is_running = true;
            let worker = t.worker.take().filter(|w| w.is_alive()).unwrap_or_else(|| {
                Worker::start(Login { database: t.db.clone(), ..login }, post, move |c| match c {
                    Ok(_) => Message::Ready,
                    Err(e) => Message::Ran(load, Err(e)),
                })
            });
            worker.run(move |c, post| {
                let start = Instant::now();
                let mut last = (Rows::default(), 0);
                let count = list.len();
                let changes = list.iter().any(|s| ["CREATE", "DROP", "ALTER", "RENAME"].contains(&sql::first_word(s).to_uppercase().as_str()));
                for (i, s) in list.into_iter().enumerate() {
                    match c.query_bytes(s.as_bytes(), RESULT_ROWS) {
                        Ok(o) => last = (o.rows, last.1 + o.affected),
                        Err(e) => {
                            let place = if count > 1 { format!("Statement {} of {count}: ", i + 1) } else { String::new() };
                            return post(Message::Ran(load, Err(place + &e)));
                        }
                    }
                }
                post(Message::Ran(load, Ok(Ran { rows: last.0, affected: last.1, ms: start.elapsed().as_millis(), changes })));
            });
            t.worker = Some(worker);
        });
        self.show_controls();
    }

    // News

    pub unsafe fn receive(&self) {
        while let Ok(message) = self.messages.try_recv() {
            let load = match &message {
                Message::Page(n, _) | Message::Shape(n, _) | Message::Count(n, _) | Message::Ran(n, _) | Message::Value { load: n, .. } => Some(*n),
                Message::Saved { load: n, .. } | Message::Inserted(n, ..) | Message::Deleted(n, _) => {
                    // The tab that this belongs to shows it when it is in front again.
                    let front = self.active.get();
                    self.tabs.borrow_mut().iter_mut().enumerate().filter(|(i, t)| *i != front && t.load() == *n).for_each(|(_, t)| t.is_old = true);
                    None
                }
                _ => None,
            };
            let Some(load) = load else { self.handle(message); continue };
            let at = self.tabs.borrow().iter().position(|t| t.load() == load);
            let Some(i) = at else { continue };
            if matches!(message, Message::Ran(..)) {
                self.tabs.borrow_mut()[i].is_running = false;
            }
            if i == self.active.get() {
                self.handle(message);
            } else {
                self.tabs.borrow_mut()[i].waiting.push(message);
                let _ = InvalidateRect(Some(self.window), None, false);
            }
        }
    }

    unsafe fn handle(&self, message: Message) {
        let is_new = |load: usize| load == self.newest();
        match message {
            Message::Connected(session, r) if session == self.session.get() => self.connected(r),
            Message::Tables(session, r) if session == self.session.get() => match r {
                Ok(t) => {
                    *self.tables.borrow_mut() = t;
                    self.list_tables();
                }
                Err(e) => self.set_status(e, true),
            },
            Message::Databases(session, wanted, r) if session == self.session.get() => self.databases_loaded(wanted, r),
            Message::Page(_, r) => match r {
                Ok((request, rows)) => {
                    *self.base.borrow_mut() = Some(request.clone());
                    self.fill_columns();
                    self.show_page(request, rows);
                    self.show_controls();
                }
                Err(e) => self.set_status(e, true),
            },
            Message::Shape(_, r) => match r {
                Ok((request, create)) => {
                    let is_columns = self.view() == Some(View::Columns);
                    let rows = if is_columns { request.shape.column_list() } else { request.shape.index_list() };
                    let text = format!("{} {}", rows.len(), if is_columns { "columns" } else { "indexes" });
                    *self.base.borrow_mut() = Some(request);
                    self.show_rows(Doc { rows, ..Default::default() }, true);
                    self.set_detail("SQL", &create);
                    self.set_status(text, false);
                    self.show_controls();
                }
                Err(e) => self.set_status(e, true),
            },
            Message::Count(_, count) => {
                self.doc.borrow_mut().count = count;
                self.show_status();
            }
            Message::Value { row, column, edit, value, .. } => self.show_value(row, column, edit, value),
            Message::Saved { load, row, column, typed, is_undo, result } => {
                self.saved(is_new(load), row, column, typed, is_undo, result);
                self.finish_closing();
            }
            Message::Inserted(load, draft, r) => {
                self.inserted(is_new(load), draft, r);
                self.finish_closing();
            }
            Message::Deleted(load, r) => match r {
                Ok(n) => {
                    if is_new(load) {
                        self.reload();
                    }
                    self.set_status(if n == 1 { "1 row deleted".into() } else { format!("{n} rows deleted") }, false);
                }
                Err(e) => self.warn("Nothing was deleted", &e),
            },
            Message::Ran(_, r) => {
                match r {
                    Ok(r) => {
                        let (rows, ms) = (r.rows, r.ms);
                        let text = match (rows.columns.is_empty(), rows.cut) {
                            (true, _) => format!("{} rows changed · {ms} ms", r.affected),
                            (_, true) => format!("First {} rows · {ms} ms", rows.len()),
                            _ => format!("{} rows · {ms} ms", rows.len()),
                        };
                        self.show_rows(Doc { rows, ..Default::default() }, true);
                        self.set_status(text, false);
                        if r.changes {
                            self.load_tables();
                        }
                    }
                    Err(e) => self.set_status(e, true),
                }
                self.show_controls();
            }
            Message::UpdateChecked => self.show_controls(),
            Message::UpdateReady(result) => self.update_ready(result),
            _ => {}
        }
    }
}
