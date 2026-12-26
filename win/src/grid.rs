//! The rows: drawing them, changing cells in place, adding and deleting.

use crate::app::{current, send, set_text, text_of, App, Message};
use crate::core::mysql::Rows;
use crate::core::table::{Request, Undo, LONG, PAGE};
use crate::core::value;
use crate::draw;
use std::collections::HashMap;
use crate::tabs::View;
use windows::core::{w, HSTRING, PWSTR};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::DataExchange::*;
use windows::Win32::System::Memory::*;
use windows::Win32::UI::Controls::*;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::Shell::{DefSubclassProc, SetWindowSubclass};
use windows::Win32::UI::WindowsAndMessaging::*;

/// A new row that isn't saved yet. A column without a value gets its default; the inner None is NULL.
pub type Draft = Vec<Option<Option<String>>>;

/// What the grid shows.
#[derive(Default)]
pub struct Doc {
    /// None for the result of a statement, which can't be changed.
    pub request: Option<Request>,
    pub rows: Rows,
    /// Rows read again after a change.
    pub replaced: HashMap<usize, Rows>,
    pub draft: Option<Draft>,
    pub editing: Option<Editing>,
    pub has_next: bool,
    pub count: Option<String>,
}

pub struct Editing {
    row: usize,
    column: usize,
    /// The text the editor started with.
    start: String,
    /// The value has Windows line ends, so they are kept.
    keeps_returns: bool,
}

enum Shown {
    Null,
    Default,
    Text(String),
}

impl Doc {
    fn len(&self) -> usize {
        self.rows.len() + self.draft.is_some() as usize
    }

    /// Where a row is now.
    fn source(&self, row: usize) -> (&Rows, usize) {
        self.replaced.get(&row).map_or((&self.rows, row), |r| (r, 0))
    }

    fn is_draft(&self, row: usize) -> bool {
        self.draft.is_some() && row == self.rows.len()
    }

    fn shown(&self, row: usize, column: usize) -> Shown {
        if self.is_draft(row) {
            return match self.draft.as_ref().and_then(|d| d.get(column)) {
                Some(Some(Some(s))) => Shown::Text(s.chars().take(300).map(|c| if c.is_control() { ' ' } else { c }).collect()),
                Some(Some(None)) => Shown::Null,
                _ => Shown::Default,
            };
        }
        let (rows, i) = self.source(row);
        rows.preview(i, column).map_or(Shown::Null, Shown::Text)
    }

    /// True if only the start of the value was loaded.
    fn is_cut(&self, row: usize, column: usize) -> bool {
        let Some(q) = &self.request else { return false };
        let (rows, i) = self.source(row);
        let Some(info) = q.shape.columns.get(column).filter(|c| q.is_cut(c)) else { return false };
        let Some(v) = rows.get(i, column) else { return false };
        // LEFT counts bytes in a blob and characters in a text.
        (if info.kind.contains("blob") || info.kind.starts_with("geom") { v.len() } else { String::from_utf8_lossy(v).chars().count() }) > LONG
    }
}

pub unsafe fn start(app: &App) {
    let style = LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER;
    send(app.grid, LVM_SETEXTENDEDLISTVIEWSTYLE, style as usize, style as isize);
    let _ = SetWindowSubclass(app.grid, Some(grid_proc), 1, 0);
}

unsafe extern "system" fn grid_proc(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM, _: usize, _: usize) -> LRESULT {
    let default = || DefSubclassProc(window, message, wparam, lparam);
    let Some(app) = current() else { return default() };
    match message {
        WM_NOTIFY if (*(lparam.0 as *const NMHDR)).code == NM_CUSTOMDRAW => return app.draw_header(&*(lparam.0 as *const NMCUSTOMDRAW)),
        WM_COMMAND if HWND(lparam.0 as _) == app.editor => {
            if (wparam.0 >> 16) as u32 == EN_KILLFOCUS {
                app.commit();
            }
            return LRESULT(0);
        }
        WM_CTLCOLOREDIT => {
            let (dc, c) = (HDC(wparam.0 as _), app.colors.get());
            SetTextColor(dc, c.text);
            SetBkColor(dc, c.list);
            return LRESULT(draw::brush(dc, c.list).0 as isize);
        }
        WM_VSCROLL | WM_HSCROLL | WM_MOUSEWHEEL | WM_MOUSEHWHEEL => app.commit(),
        _ => {}
    }
    default()
}

impl App {
    // Showing

    pub unsafe fn show_page(&self, request: Request, mut rows: Rows) {
        // What is being typed is kept: a cell is saved, a new row moves to the new page.
        self.commit();
        let has_next = rows.len() > PAGE;
        rows.truncate(PAGE);
        let doc = self.doc.borrow();
        let old = doc.request.as_ref();
        // Refreshing keeps the place. Another page or condition starts at the top.
        let same_table = old.is_some_and(|o| o.db == request.db && o.table == request.table && names(o) == names(&request));
        let same_rows = same_table && old.is_some_and(|o| o.page == request.page && o.filter == request.filter && o.sort == request.sort);
        drop(doc);
        let draft = self.doc.borrow_mut().draft.take().filter(|_| same_table);
        let new_row = draft.is_some().then_some(rows.len());
        self.show_rows(Doc { request: Some(request), rows, has_next, draft, ..Default::default() }, !same_table);
        if let Some(row) = new_row {
            self.select(row);
            send(self.grid, LVM_ENSUREVISIBLE, row, 0);
        } else if !same_rows {
            self.select(0);
            send(self.grid, LVM_ENSUREVISIBLE, 0, 0);
        }
        self.show_status();
        self.show_detail();
    }

    pub unsafe fn show_rows(&self, doc: Doc, new_columns: bool) {
        let _ = ShowWindow(self.editor, SW_HIDE);
        let count = doc.len();
        *self.doc.borrow_mut() = doc;
        if new_columns {
            send(self.grid, WM_SETREDRAW, 0, 0);
            send(self.grid, LVM_SETITEMCOUNT, 0, 0);
            while send(self.grid, LVM_DELETECOLUMN, 0, 0) != 0 {}
            let widths = self.column_widths();
            for (i, (name, width)) in widths.into_iter().enumerate() {
                let name = HSTRING::from(name);
                let column = LVCOLUMNW { mask: LVCF_TEXT | LVCF_WIDTH, cx: width, pszText: PWSTR(name.as_ptr() as _), ..Default::default() };
                send(self.grid, LVM_INSERTCOLUMNW, i, &column as *const _ as isize);
            }
            self.column.set(0);
            send(self.grid, WM_SETREDRAW, 1, 0);
        }
        send(self.grid, LVM_SETITEMCOUNT, count, LVSICF_NOSCROLL as isize);
        let _ = InvalidateRect(Some(self.grid), None, true);
        self.set_detail("", "");
    }

    /// Wide enough for the name and for the first rows.
    unsafe fn column_widths(&self) -> Vec<(String, i32)> {
        let doc = self.doc.borrow();
        let dc = GetDC(Some(self.grid));
        let width = |s: &str| draw::text_width(dc, self.font.get(), &s.chars().take(60).collect::<String>()) + self.px(24);
        let all = doc.rows.columns.iter().enumerate().map(|(i, c)| {
            let values = (0..doc.rows.len().min(40)).filter_map(|r| doc.rows.preview(r, i)).map(|s| width(&s)).max().unwrap_or(0);
            (c.name.clone(), values.max(width(&c.name) + self.px(16)).clamp(self.px(64), self.px(320)))
        });
        let all = all.collect();
        ReleaseDC(Some(self.grid), dc);
        all
    }

    pub unsafe fn show_status(&self) {
        let doc = self.doc.borrow();
        let Some(q) = &doc.request else { return };
        let (n, first) = (doc.rows.len(), q.page * PAGE);
        let mut text = match (n, doc.has_next || q.page > 0) {
            (0, false) => "No rows".into(),
            (1, false) => "1 row".into(),
            (_, false) => format!("{n} rows"),
            _ => format!("Rows {}–{} of {}", first + 1, first + n, doc.count.as_deref().unwrap_or("many")),
        };
        if q.shape.key.is_empty() {
            text += " · No primary or unique key: rows can be added, but not changed or deleted";
        }
        drop(doc);
        self.set_status(text, false);
    }

    pub unsafe fn grid_notify(&self, lparam: LPARAM) -> LRESULT {
        let head = &*(lparam.0 as *const NMHDR);
        match head.code {
            LVN_GETDISPINFOW => {
                let item = &mut (*(lparam.0 as *mut NMLVDISPINFOW)).item;
                if item.mask.contains(LVIF_TEXT) && item.cchTextMax > 0 {
                    let text = match self.doc.borrow().shown(item.iItem as usize, item.iSubItem as usize) {
                        Shown::Text(s) => s,
                        Shown::Null => "NULL".into(),
                        Shown::Default => "DEFAULT".into(),
                    };
                    let out = std::slice::from_raw_parts_mut(item.pszText.0, item.cchTextMax as usize);
                    let units = text.encode_utf16().take(out.len() - 1).chain([0]);
                    out.iter_mut().zip(units).for_each(|(o, u)| *o = u);
                }
            }
            NM_CUSTOMDRAW => return self.draw_row(&*(lparam.0 as *const NMLVCUSTOMDRAW)),
            LVN_ITEMCHANGED => {
                let change = &*(lparam.0 as *const NMLISTVIEW);
                if change.uNewState & LVIS_FOCUSED.0 != 0 {
                    let left_draft = { let d = self.doc.borrow(); d.draft.is_some() && !d.is_draft(change.iItem as usize) };
                    if left_draft {
                        self.leave_draft();
                    }
                    self.show_detail();
                }
            }
            LVN_ODFINDITEMW => return LRESULT(-1), // no jumping to a row by typing
            LVN_COLUMNCLICK => self.sort((*(lparam.0 as *const NMLISTVIEW)).iSubItem as usize),
            NM_CLICK | NM_DBLCLK | NM_RCLICK => {
                let item = &*(lparam.0 as *const NMITEMACTIVATE);
                if item.iItem >= 0 && item.iSubItem >= 0 {
                    self.set_column(item.iSubItem as usize);
                    match head.code {
                        NM_DBLCLK => self.edit(),
                        NM_RCLICK => self.cell_menu(),
                        _ => {}
                    }
                }
            }
            _ => {}
        }
        LRESULT(0)
    }

    unsafe fn draw_row(&self, item: &NMLVCUSTOMDRAW) -> LRESULT {
        let stage = item.nmcd.dwDrawStage;
        if stage == CDDS_PREPAINT {
            return LRESULT(CDRF_NOTIFYITEMDRAW as isize);
        }
        if stage != CDDS_ITEMPREPAINT {
            return LRESULT(CDRF_DODEFAULT as isize);
        }
        let (row, dc, c) = (item.nmcd.dwItemSpec, item.nmcd.hdc, self.colors.get());
        let doc = self.doc.borrow();
        let mut line = RECT { left: LVIR_BOUNDS as i32, ..Default::default() };
        send(self.grid, LVM_GETITEMRECT, row, &mut line as *mut _ as isize);
        let selected = send(self.grid, LVM_GETITEMSTATE, row, LVIS_SELECTED.0 as isize) != 0;
        let focused = send(self.grid, LVM_GETNEXTITEM, usize::MAX, LVNI_FOCUSED as isize) == row as isize;
        let (back, text) = match (selected, c.is_high_contrast) {
            (true, true) => (c.accent, c.on_accent),
            (true, false) => (c.row_selected, c.text),
            _ => (c.list, c.text),
        };
        let mut client = RECT::default();
        let _ = GetClientRect(self.grid, &mut client);
        draw::fill(dc, RECT { left: client.left, right: client.right, ..line }, c.list);
        draw::fill(dc, line, back);
        let mut x = line.left;
        for i in 0..doc.rows.columns.len() {
            let cell = RECT { left: x, right: x + send(self.grid, LVM_GETCOLUMNWIDTH, i, 0) as i32, ..line };
            x = cell.right;
            if cell.right < client.left || cell.left > client.right {
                continue;
            }
            let inner = RECT { left: cell.left + self.px(8), right: cell.right - self.px(8), ..cell };
            let faint = if selected && c.is_high_contrast { text } else { c.faint };
            match doc.shown(row, i) {
                Shown::Text(s) => draw::text(dc, self.font.get(), &s, inner, text, if doc.rows.columns[i].is_number() { DT_RIGHT } else { DT_LEFT }),
                Shown::Null => draw::text(dc, self.font.get(), "NULL", inner, faint, DT_LEFT),
                Shown::Default => draw::text(dc, self.font.get(), "DEFAULT", inner, faint, DT_LEFT),
            }
            draw::fill(dc, RECT { left: cell.right - 1, ..cell }, c.line);
            if focused && i == self.column.get() {
                draw::outline(dc, RECT { right: cell.right - 1, bottom: cell.bottom - 1, ..cell }, self.px(3), if selected && c.is_high_contrast { text } else { c.accent }, self.px(2), false);
            }
        }
        draw::fill(dc, RECT { top: line.bottom - 1, ..line }, c.line);
        LRESULT(CDRF_SKIPDEFAULT as isize)
    }

    unsafe fn draw_header(&self, item: &NMCUSTOMDRAW) -> LRESULT {
        let (dc, c, r) = (item.hdc, self.colors.get(), item.rc);
        match item.dwDrawStage {
            CDDS_PREPAINT => {
                draw::fill(dc, r, c.panel);
                return LRESULT((CDRF_NOTIFYITEMDRAW | CDRF_NOTIFYPOSTPAINT) as isize);
            }
            CDDS_POSTPAINT => {
                // Windows draws the empty part after the last column in its own colors.
                let mut client = RECT::default();
                let _ = GetClientRect(item.hdr.hwndFrom, &mut client);
                let count = send(item.hdr.hwndFrom, HDM_GETITEMCOUNT, 0, 0);
                let mut last = RECT::default();
                if count > 0 {
                    send(item.hdr.hwndFrom, HDM_GETITEMRECT, count as usize - 1, &mut last as *mut _ as isize);
                }
                draw::fill(dc, RECT { left: last.right, ..client }, c.panel);
                draw::fill(dc, RECT { left: last.right, top: client.bottom - 1, ..client }, c.line);
            }
            CDDS_ITEMPREPAINT => {
                let doc = self.doc.borrow();
                let Some(column) = doc.rows.columns.get(item.dwItemSpec) else { return LRESULT(CDRF_DODEFAULT as isize) };
                let hot = item.uItemState.0 & (CDIS_HOT.0 | CDIS_SELECTED.0) != 0;
                draw::fill(dc, r, if hot { c.button_hot } else { c.panel });
                draw::fill(dc, RECT { left: r.right - 1, ..r }, c.line);
                draw::fill(dc, RECT { top: r.bottom - 1, ..r }, c.line);
                let sorted = doc.request.as_ref().and_then(|q| q.sort.as_ref()).filter(|s| s.0 == column.name).map(|s| s.1);
                let mut inner = RECT { left: r.left + self.px(8), right: r.right - self.px(8), ..r };
                if let Some(up) = sorted {
                    draw::text(dc, self.font.get(), if up { "▲" } else { "▼" }, inner, c.accent, DT_RIGHT);
                    inner.right -= self.px(16);
                }
                draw::text(dc, self.font.get(), &column.name, inner, c.gray, if column.is_number() { DT_RIGHT } else { DT_LEFT });
                return LRESULT(CDRF_SKIPDEFAULT as isize);
            }
            _ => {}
        }
        LRESULT(CDRF_DODEFAULT as isize)
    }

    // The current cell

    pub unsafe fn row(&self) -> Option<usize> {
        let row = usize::try_from(send(self.grid, LVM_GETNEXTITEM, usize::MAX, LVNI_FOCUSED as isize)).ok()?;
        (row < self.doc.borrow().len()).then_some(row)
    }

    pub unsafe fn select(&self, row: usize) {
        let both = LIST_VIEW_ITEM_STATE_FLAGS(LVIS_SELECTED.0 | LVIS_FOCUSED.0);
        let none = LVITEMW { stateMask: both, ..Default::default() };
        send(self.grid, LVM_SETITEMSTATE, usize::MAX, &none as *const _ as isize);
        let item = LVITEMW { state: both, stateMask: both, ..Default::default() };
        send(self.grid, LVM_SETITEMSTATE, row, &item as *const _ as isize);
    }

    pub unsafe fn set_column(&self, column: usize) {
        if column >= self.doc.borrow().rows.columns.len() {
            return;
        }
        self.column.set(column);
        // Bring the whole cell into view.
        let Some(row) = self.row() else { return };
        let (cell, mut client) = (self.cell_rect(row, column), RECT::default());
        let _ = GetClientRect(self.grid, &mut client);
        let by = if cell.left < 0 { cell.left } else { (cell.right - client.right).max(0).min(cell.left) };
        if by != 0 {
            send(self.grid, LVM_SCROLL, by as usize, 0);
        }
        let _ = InvalidateRect(Some(self.grid), None, false);
        self.show_detail();
    }

    unsafe fn cell_rect(&self, row: usize, column: usize) -> RECT {
        let mut r = RECT { left: LVIR_BOUNDS as i32, ..Default::default() };
        send(self.grid, LVM_GETITEMRECT, row, &mut r as *mut _ as isize);
        r.left += (0..column).map(|i| send(self.grid, LVM_GETCOLUMNWIDTH, i, 0) as i32).sum::<i32>();
        r.right = r.left + send(self.grid, LVM_GETCOLUMNWIDTH, column, 0) as i32;
        r
    }

    /// Reads a value whose start only was loaded.
    unsafe fn load_value(&self, row: usize, column: usize, edit: bool) {
        let doc = self.doc.borrow();
        let Some(q) = doc.request.clone() else { return };
        let (rows, i) = doc.source(row);
        let Some(key) = q.key(rows, i) else { return };
        drop(doc);
        let load = self.newest();
        self.work(move |c, post| post(Message::Value { load, row, column, edit, value: q.value(c, column, &key) }));
    }

    pub unsafe fn show_value(&self, row: usize, column: usize, edit: bool, value: Result<Option<String>, String>) {
        if self.row() != Some(row) || self.column.get() != column {
            return;
        }
        match value {
            Ok(v) if edit => self.open_editor(row, column, v),
            Ok(v) => self.write_detail(column, v),
            Err(e) => self.set_status(e, true),
        }
    }

    /// The whole value of the current cell, in a readable form.
    unsafe fn show_detail(&self) {
        // The panel holds the statement that makes the table.
        if matches!(self.view(), Some(View::Columns | View::Indexes)) {
            return;
        }
        let column = self.column.get();
        let row = self.row().filter(|r| !self.doc.borrow().is_draft(*r));
        let Some(row) = row else { return self.set_detail("", "") };
        if self.doc.borrow().is_cut(row, column) {
            return self.load_value(row, column, false);
        }
        let value = { let d = self.doc.borrow(); let (rows, i) = d.source(row); rows.text(i, column) };
        self.write_detail(column, value);
    }

    unsafe fn write_detail(&self, column: usize, value: Option<String>) {
        let name = self.doc.borrow().rows.columns.get(column).map(|c| c.name.clone()).unwrap_or_default();
        let Some(text) = value else { return self.set_detail(&format!("{name} · NULL"), "") };
        match value::decode(&text) {
            Some(d) => {
                let kind = match (d.is_php, d.broken) {
                    (false, _) => "JSON",
                    (_, false) => "PHP serialized",
                    _ => "PHP serialized, broken: a length is wrong",
                };
                self.set_detail(&format!("{name} · {kind}"), &d.text);
            }
            // An edit control ends at a zero character.
            None => self.set_detail(&name, &text.replace('\0', "␀")),
        }
    }

    // Changing a cell

    /// Why the current cell can't be changed.
    unsafe fn is_locked(&self, row: usize, column: usize) -> bool {
        let doc = self.doc.borrow();
        let reason = match &doc.request {
            None => "The result of a statement can’t be changed here. Open the table instead.",
            Some(q) if q.shape.columns.get(column).is_none_or(|c| c.generated) => "MySQL calculates this column.",
            Some(q) if q.shape.key.is_empty() && !doc.is_draft(row) => "This table has no primary or unique key, so this row can’t be told apart from others like it.",
            _ => return false,
        };
        drop(doc);
        self.set_status(reason, true);
        true
    }

    pub unsafe fn edit(&self) {
        if self.view() != Some(View::Data) && self.view() != Some(View::Query) {
            return self.edit_part();
        }
        let (Some(row), column) = (self.row(), self.column.get()) else { return };
        if self.is_locked(row, column) {
            return;
        }
        let doc = self.doc.borrow();
        if doc.is_cut(row, column) {
            drop(doc);
            return self.load_value(row, column, true);
        }
        let value = if doc.is_draft(row) {
            doc.draft.as_ref().and_then(|d| d.get(column).cloned().flatten()).flatten()
        } else {
            let (rows, i) = doc.source(row);
            rows.text(i, column)
        };
        drop(doc);
        self.open_editor(row, column, value);
    }

    unsafe fn open_editor(&self, row: usize, column: usize, value: Option<String>) {
        let value = value.unwrap_or_default();
        if value.contains(['\0', '\u{FFFD}']) {
            return self.set_status("This value holds bytes that aren’t text, so changing it here would damage it.", true);
        }
        send(self.grid, LVM_ENSUREVISIBLE, row, 0);
        let (cell, mut client) = (self.cell_rect(row, column), RECT::default());
        let _ = GetClientRect(self.grid, &mut client);
        let keeps_returns = value.contains("\r\n");
        let text = value.replace("\r\n", "\n").replace('\n', "\r\n");
        // A long value gets a larger box.
        let is_large = text.contains('\n') || text.chars().count() > 80;
        let width = (cell.right - cell.left - 1).max(self.px(if is_large { 380 } else { 120 })).min(client.right);
        let height = if is_large { self.px(150) } else { cell.bottom - cell.top - 1 };
        let (x, y) = (cell.left.min(client.right - width).max(0), cell.top.min(client.bottom - height).max(0));
        let _ = SetWindowPos(self.editor, Some(HWND_TOP), x, y, width, height, SWP_NOACTIVATE);
        let (side, top) = (self.px(8), if is_large { self.px(4) } else { (height - self.px(17)) / 2 });
        let inner = RECT { left: side, top, right: width - side, bottom: height - top.min(self.px(4)) };
        send(self.editor, EM_SETRECT, 0, &inner as *const _ as isize);
        let _ = ShowScrollBar(self.editor, SB_VERT, is_large);
        set_text(self.editor, &text);
        let start = text_of(self.editor);
        self.doc.borrow_mut().editing = Some(Editing { row, column, start, keeps_returns });
        let _ = ShowWindow(self.editor, SW_SHOW);
        let _ = SetFocus(Some(self.editor));
        send(self.editor, EM_SETSEL, 0, -1);
    }

    /// Hides the editor and gives back what it was for.
    unsafe fn close_editor(&self) -> Option<(Editing, String)> {
        // Taken out first: hiding the editor ends its focus, which comes here again.
        let editing = self.doc.borrow_mut().editing.take()?;
        let text = text_of(self.editor);
        let had_focus = GetFocus() == self.editor;
        let _ = ShowWindow(self.editor, SW_HIDE);
        if had_focus {
            let _ = SetFocus(Some(self.grid));
        }
        Some((editing, text))
    }

    /// Saves what was typed. Does nothing if no cell is open or nothing changed.
    pub unsafe fn commit(&self) {
        let Some((e, text)) = self.close_editor() else { return };
        if text != e.start {
            let text = if e.keeps_returns { text } else { text.replace("\r\n", "\n") };
            self.set_cell(e.row, e.column, Some(text));
        }
    }

    unsafe fn set_cell(&self, row: usize, column: usize, value: Option<String>) {
        if self.is_locked(row, column) {
            return;
        }
        let mut doc = self.doc.borrow_mut();
        if doc.is_draft(row) {
            if let Some(cell) = doc.draft.as_mut().and_then(|d| d.get_mut(column)) {
                *cell = Some(value);
            }
            drop(doc);
            let _ = InvalidateRect(Some(self.grid), None, false);
            return;
        }
        drop(doc);
        let doc = self.doc.borrow();
        let Some(q) = doc.request.clone() else { return };
        let (rows, i) = doc.source(row);
        let Some(key) = q.key(rows, i) else { return };
        drop(doc);
        let undo = Undo { column, old: value, key };
        self.save(q, row, undo, false);
    }

    /// Sends a change to MySQL, then reads the row again: MySQL may have rounded or completed the value.
    unsafe fn save(&self, q: Request, row: usize, change: Undo, is_undo: bool) {
        let load = self.newest();
        self.pin();
        self.saving.set(self.saving.get() + 1);
        self.work(move |c, post| {
            let result = q.update(c, change.column, change.old.as_deref(), &change.key).and_then(|undo| {
                let rows = q.row(c, &undo.key)?;
                Ok((undo, rows))
            });
            post(Message::Saved { load, row, column: change.column, typed: change.old, is_undo, result });
        });
    }

    pub unsafe fn saved(&self, is_new: bool, row: usize, column: usize, typed: Option<String>, is_undo: bool, result: Result<(Undo, Rows), String>) {
        self.saving.set(self.saving.get().saturating_sub(1));
        match result {
            Ok((undo, rows)) => {
                let request = self.doc.borrow().request.clone().filter(|_| is_new);
                let Some(q) = request else { return };
                if !is_undo {
                    self.undo.borrow_mut().push((q, undo));
                }
                if rows.len() == 1 && row < self.doc.borrow().rows.len() {
                    self.doc.borrow_mut().replaced.insert(row, rows);
                }
                let _ = InvalidateRect(Some(self.grid), None, false);
                self.set_status("Saved", false);
                self.show_detail();
            }
            Err(e) => {
                self.warn("The change was not saved", &e);
                // Give back what was typed.
                if let (true, false, Some(text)) = (is_new, is_undo, typed) {
                    if self.doc.borrow().editing.is_none() && row < self.doc.borrow().len() {
                        self.select(row);
                        self.set_column(column);
                        self.open_editor(row, column, Some(text));
                        if let Some(e) = &mut self.doc.borrow_mut().editing {
                            e.start = "\0".into(); // differs from any text, so it is saved again
                        }
                    }
                }
            }
        }
    }

    unsafe fn undo_last(&self) {
        let Some((q, change)) = self.undo.borrow_mut().pop() else { return self.set_status("Nothing to undo", false) };
        // The row can be somewhere else by now, so the page is loaded again.
        let doc = self.doc.borrow();
        let row = (0..doc.rows.len()).find(|r| {
            let (rows, i) = doc.source(*r);
            q.key(rows, i).as_ref() == Some(&change.key)
        });
        let same = doc.request.as_ref().is_some_and(|d| d.db == q.db && d.table == q.table);
        drop(doc);
        let row = row.filter(|_| same);
        if let Some(r) = row {
            self.select(r);
            self.set_column(change.column);
        }
        let table = q.table.clone();
        self.save(q, row.unwrap_or(usize::MAX), change, true);
        if !same {
            self.set_status(format!("Undid the last change in {table}"), false);
        }
    }

    pub unsafe fn editor_key(&self, key: VIRTUAL_KEY, control: bool, shift: bool) -> bool {
        match key {
            VK_ESCAPE => {
                self.close_editor();
            }
            // Shift+Enter and Ctrl+Enter start a new line.
            VK_RETURN if !control && !shift => self.commit(),
            VK_RETURN => {
                send(self.editor, EM_REPLACESEL, 1, w!("\r\n").as_ptr() as isize);
            }
            VK_TAB if !control => {
                self.commit();
                let (at, count) = (self.column.get(), self.doc.borrow().rows.columns.len());
                let next = if shift { at.checked_sub(1) } else { Some(at + 1).filter(|n| *n < count) };
                if let Some(next) = next {
                    self.set_column(next);
                    self.edit();
                }
            }
            VK_A if control => {
                send(self.editor, EM_SETSEL, 0, -1);
            }
            _ => return false,
        }
        true
    }

    pub unsafe fn grid_key(&self, key: VIRTUAL_KEY, control: bool) -> bool {
        match (key, control) {
            (VK_RETURN | VK_F2, false) => self.edit(),
            (VK_LEFT, false) => self.set_column(self.column.get().saturating_sub(1)),
            (VK_RIGHT, false) => self.set_column(self.column.get() + 1),
            (VK_DELETE, false) => self.delete_rows(),
            (VK_ESCAPE, _) => self.drop_draft(),
            (VK_C, true) => self.copy(),
            (VK_Z, true) => self.undo_last(),
            (VK_A, true) => {
                let state = LVITEMW { state: LVIS_SELECTED, stateMask: LVIS_SELECTED, ..Default::default() };
                send(self.grid, LVM_SETITEMSTATE, usize::MAX, &state as *const _ as isize);
            }
            _ => return false,
        }
        true
    }

    /// The column and value of the current cell, if all of it is loaded.
    pub unsafe fn cell_value(&self) -> Option<(String, Option<String>)> {
        let (row, column) = (self.row()?, self.column.get());
        let doc = self.doc.borrow();
        let name = doc.request.as_ref()?.shape.columns.get(column)?.name.clone();
        if doc.is_draft(row) {
            return None;
        }
        if doc.is_cut(row, column) {
            drop(doc);
            self.set_status("This value is too long to filter by.", true);
            return None;
        }
        let (rows, i) = doc.source(row);
        Some((name, rows.text(i, column)))
    }

    unsafe fn cell_menu(&self) {
        const EDIT: i32 = 1;
        const NULL: i32 = 2;
        const COPY: i32 = 3;
        const REMOVE: i32 = 4;
        const FILTER: i32 = 5;
        if matches!(self.view(), Some(View::Columns | View::Indexes)) {
            return;
        }
        let Some(row) = self.row() else { return };
        let column = self.column.get();
        let doc = self.doc.borrow();
        let info = doc.request.as_ref().and_then(|q| q.shape.columns.get(column));
        let can_edit = info.is_some_and(|c| !c.generated) && (doc.is_draft(row) || doc.request.as_ref().is_some_and(|q| !q.shape.key.is_empty()));
        let can_null = can_edit && info.is_some_and(|c| c.nullable);
        let can_delete = !doc.is_draft(row) && doc.request.as_ref().is_some_and(|q| !q.shape.key.is_empty());
        let can_filter = info.is_some() && !doc.is_draft(row);
        drop(doc);
        let Ok(menu) = CreatePopupMenu() else { return };
        for (id, text, on) in [(EDIT, w!("Edit\tEnter"), can_edit), (NULL, w!("Set NULL"), can_null), (COPY, w!("Copy\tCtrl+C"), true), (FILTER, w!("Filter by This Value\tCtrl+Shift+F"), can_filter), (REMOVE, w!("Delete Rows…\tDel"), can_delete)] {
            let _ = AppendMenuW(menu, if on { MF_STRING } else { MF_STRING | MF_GRAYED }, id as usize, text);
        }
        let mut at = POINT::default();
        let _ = GetCursorPos(&mut at);
        let picked = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, at.x, at.y, None, self.window, None).0;
        let _ = DestroyMenu(menu);
        match picked {
            EDIT => self.edit(),
            NULL => self.set_cell(row, column, None),
            COPY => self.copy(),
            FILTER => self.filter_by_cell(),
            REMOVE => self.delete_rows(),
            _ => {}
        }
    }

    /// Copies the current cell, or the selected rows with tabs between the cells.
    unsafe fn copy(&self) {
        let rows = self.selected();
        let doc = self.doc.borrow();
        let cell = |row: usize, column: usize| {
            let (r, i) = doc.source(row);
            r.text(i, column).unwrap_or_default()
        };
        let text = if rows.len() > 1 {
            let line = |r: &usize| (0..doc.rows.columns.len()).map(|c| cell(*r, c).replace(['\t', '\r', '\n'], " ")).collect::<Vec<_>>().join("\t");
            rows.iter().map(line).collect::<Vec<_>>().join("\r\n")
        } else if let Some(row) = self.row().filter(|r| !doc.is_draft(*r)) {
            // The whole value, once it is loaded, is in the detail panel. It can be formatted there, so only a cut text is taken from it.
            if doc.is_cut(row, self.column.get()) {
                drop(doc);
                return self.set_status("This value is long. Open the cell to copy all of it.", true);
            }
            cell(row, self.column.get())
        } else {
            return;
        };
        drop(doc);
        let units: Vec<u16> = text.encode_utf16().chain([0]).collect();
        if OpenClipboard(Some(self.window)).is_err() {
            return;
        }
        let _ = EmptyClipboard();
        if let Ok(memory) = GlobalAlloc(GMEM_MOVEABLE, units.len() * 2) {
            let to = GlobalLock(memory) as *mut u16;
            if !to.is_null() {
                std::ptr::copy_nonoverlapping(units.as_ptr(), to, units.len());
                let _ = GlobalUnlock(memory);
                let _ = SetClipboardData(13, Some(HANDLE(memory.0))); // CF_UNICODETEXT
            }
        }
        let _ = CloseClipboard();
    }

    // Adding and deleting rows

    pub unsafe fn add_row(&self) {
        self.settle();
        self.pin();
        let mut doc = self.doc.borrow_mut();
        let Some(q) = &doc.request else { return };
        let first = q.shape.columns.iter().position(|c| !c.generated && !q.shape.key.contains(&c.name)).unwrap_or(0);
        doc.draft = Some(vec![None; q.shape.columns.len()]);
        let row = doc.rows.len();
        drop(doc);
        send(self.grid, LVM_SETITEMCOUNT, row + 1, LVSICF_NOSCROLL as isize);
        self.select(row);
        send(self.grid, LVM_ENSUREVISIBLE, row, 0);
        let _ = SetFocus(Some(self.grid));
        self.set_column(first);
        self.set_status("New row: it is saved when you leave it. Esc drops it.", false);
        self.edit();
    }

    /// Saves the new row if anything was typed in it.
    pub unsafe fn leave_draft(&self) {
        let Some(draft) = self.take_draft() else { return };
        if draft.iter().all(|v| v.is_none()) {
            return;
        }
        let Some(q) = self.doc.borrow().request.clone() else { return };
        let load = self.newest();
        self.saving.set(self.saving.get() + 1);
        self.work(move |c, post| {
            let values: Vec<_> = draft.iter().enumerate().filter_map(|(i, v)| Some((i, v.clone()?))).collect();
            let result = q.insert(c, &values);
            post(Message::Inserted(load, draft, result));
        });
    }

    unsafe fn take_draft(&self) -> Option<Draft> {
        let draft = self.doc.borrow_mut().draft.take()?;
        let count = self.doc.borrow().rows.len();
        send(self.grid, LVM_SETITEMCOUNT, count, LVSICF_NOSCROLL as isize);
        Some(draft)
    }

    unsafe fn drop_draft(&self) {
        if self.take_draft().is_some() {
            self.show_status();
        }
    }

    pub unsafe fn inserted(&self, is_new: bool, draft: Draft, result: Result<u64, String>) {
        self.saving.set(self.saving.get().saturating_sub(1));
        match result {
            Ok(id) => {
                if is_new {
                    self.reload();
                }
                self.set_status(if id > 0 { format!("Row {id} added") } else { "Row added".into() }, false);
            }
            Err(e) => {
                self.warn("The row was not added", &e);
                if is_new && self.doc.borrow().draft.is_none() {
                    let row = self.doc.borrow().rows.len();
                    self.doc.borrow_mut().draft = Some(draft);
                    send(self.grid, LVM_SETITEMCOUNT, row + 1, LVSICF_NOSCROLL as isize);
                    self.select(row);
                    send(self.grid, LVM_ENSUREVISIBLE, row, 0);
                    let _ = SetFocus(Some(self.grid));
                }
            }
        }
    }

    unsafe fn selected(&self) -> Vec<usize> {
        let (mut rows, mut at) = (Vec::new(), usize::MAX);
        while let Ok(next) = usize::try_from(send(self.grid, LVM_GETNEXTITEM, at, LVNI_SELECTED as isize)) {
            rows.push(next);
            at = next;
        }
        let count = self.doc.borrow().rows.len();
        rows.retain(|r| *r < count);
        rows
    }

    pub unsafe fn delete_rows(&self) {
        self.commit();
        if self.view() != Some(View::Data) {
            return self.drop_part();
        }
        let rows = self.selected();
        let doc = self.doc.borrow();
        let Some(q) = doc.request.clone() else { return };
        let keys: Option<Vec<_>> = rows.iter().map(|r| { let (rows, i) = doc.source(*r); q.key(rows, i) }).collect();
        drop(doc);
        let Some(keys) = keys.filter(|k| !k.is_empty()) else { return };
        let what = if keys.len() == 1 { "this row".into() } else { format!("these {} rows", keys.len()) };
        if !self.ask(&format!("Delete {what} from {}?", q.table), "This can’t be undone.") {
            return;
        }
        let load = self.newest();
        self.work(move |c, post| {
            let result = q.delete(c, &keys).map(|_| keys.len());
            post(Message::Deleted(load, result));
        });
    }
}

fn names(q: &Request) -> Vec<&str> {
    q.shape.columns.iter().map(|c| c.name.as_str()).collect()
}
