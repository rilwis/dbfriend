//! The conditions under the search field.

use crate::app::*;
use crate::core::table::{Filter, CUSTOM, OPERATORS};
use crate::tabs::View;
use windows::core::{w, Result, HSTRING};
use windows::Win32::Foundation::*;
use windows::Win32::UI::Input::KeyboardAndMouse::SetFocus;
use windows::Win32::UI::WindowsAndMessaging::*;

pub const MOST: usize = 8;
const FIRST: i32 = 100;
const ON: i32 = 0;
const COLUMN: i32 = 1;
const OP: i32 = 2;
const VALUE: i32 = 3;
const REMOVE: i32 = 4;

#[derive(Clone, PartialEq)]
pub struct Condition {
    pub on: bool,
    pub filter: Filter,
}

fn id(row: usize, part: i32) -> i32 {
    FIRST + row as i32 * 10 + part
}

/// Makes the controls of all rows once. They are hidden until they are needed.
pub unsafe fn create(window: HWND, instance: HINSTANCE) -> Result<()> {
    for row in 0..MOST {
        let list = CBS_DROPDOWNLIST | WS_VSCROLL.0 as i32;
        for (part, class, text, style) in [(ON, w!("BUTTON"), w!("Use this condition"), BS_AUTOCHECKBOX), (COLUMN, w!("COMBOBOX"), w!(""), list), (OP, w!("COMBOBOX"), w!(""), list), (VALUE, w!("EDIT"), w!(""), ES_AUTOHSCROLL), (REMOVE, w!("BUTTON"), w!("×"), 0)] {
            let style = WS_CHILD | WS_TABSTOP | WS_CLIPSIBLINGS | WINDOW_STYLE(style as u32);
            let control = CreateWindowExW(WINDOW_EX_STYLE(0), class, text, style, 0, 0, 0, 0, Some(window), Some(HMENU(id(row, part) as usize as _)), Some(instance), None)?;
            if part == OP {
                for op in OPERATORS {
                    send(control, CB_ADDSTRING, 0, HSTRING::from(op).as_ptr() as isize);
                }
            }
        }
    }
    Ok(())
}

pub fn is_check(id: i32) -> bool {
    (FIRST..FIRST + MOST as i32 * 10).contains(&id) && id % 10 == ON
}

pub fn is_list(id: i32) -> bool {
    (FIRST..FIRST + MOST as i32 * 10).contains(&id) && [COLUMN, OP].contains(&(id % 10))
}

impl App {
    fn condition_control(&self, row: usize, part: i32) -> HWND {
        self.get(id(row, part))
    }

    unsafe fn op(&self, row: usize) -> &'static str {
        OPERATORS.get(send(self.condition_control(row, OP), CB_GETCURSEL, 0, 0) as usize).unwrap_or(&"=")
    }

    pub unsafe fn conditions(&self) -> Vec<Condition> {
        (0..self.condition_count.get())
            .map(|i| {
                let filter = Filter { column: text_of(self.condition_control(i, COLUMN)), op: self.op(i), value: text_of(self.condition_control(i, VALUE)) };
                Condition { on: send(self.condition_control(i, ON), BM_GETCHECK, 0, 0) != 0, filter }
            })
            .collect()
    }

    pub unsafe fn set_conditions(&self, list: &[Condition]) {
        let was = self.is_filling.replace(true);
        self.condition_count.set(list.len().min(MOST));
        for (i, c) in list.iter().take(MOST).enumerate() {
            self.fill_row(i, &c.filter.column);
            send(self.condition_control(i, ON), BM_SETCHECK, c.on as usize, 0);
            send(self.condition_control(i, OP), CB_SETCURSEL, OPERATORS.iter().position(|o| *o == c.filter.op).unwrap_or(0), 0);
            set_text(self.condition_control(i, VALUE), &c.filter.value);
        }
        self.is_filling.set(was);
    }

    unsafe fn fill_row(&self, row: usize, column: &str) {
        let list = self.condition_control(row, COLUMN);
        send(list, CB_RESETCONTENT, 0, 0);
        let base = self.base.borrow();
        let mut names: Vec<&str> = base.iter().flat_map(|q| &q.shape.columns).map(|c| c.name.as_str()).collect();
        // Before the table is loaded, the column is kept as it was.
        if names.is_empty() && !column.is_empty() {
            names.push(column);
        }
        for n in &names {
            send(list, CB_ADDSTRING, 0, HSTRING::from(*n).as_ptr() as isize);
        }
        send(list, CB_SETCURSEL, names.iter().position(|n| *n == column).unwrap_or(0), 0);
        send(list, CB_SETDROPPEDWIDTH, self.px(260) as usize, 0);
    }

    /// The columns of the table may have changed.
    pub unsafe fn fill_columns(&self) {
        let was = self.is_filling.replace(true);
        for i in 0..self.condition_count.get() {
            let list = self.condition_control(i, COLUMN);
            let count = self.base.borrow().as_ref().map_or(0, |q| q.shape.columns.len());
            if send(list, CB_GETCOUNT, 0, 0) != count as isize {
                self.fill_row(i, &text_of(list));
            }
        }
        self.is_filling.set(was);
    }

    pub unsafe fn add_condition(&self, filter: Option<Filter>) {
        if self.view() != Some(View::Data) {
            return;
        }
        let mut list = self.conditions();
        if list.len() == MOST {
            return self.set_status(format!("There is room for {MOST} conditions. Write more of them as one SQL condition."), true);
        }
        let current = self.base.borrow().as_ref().and_then(|q| q.shape.columns.get(self.column.get()).map(|c| c.name.clone())).unwrap_or_default();
        let is_ready = filter.is_some();
        list.push(Condition { on: true, filter: filter.unwrap_or(Filter { column: current, op: "contains", value: String::new() }) });
        self.set_conditions(&list);
        self.pin();
        self.show_controls();
        if is_ready {
            self.search(true);
        } else {
            let _ = SetFocus(Some(self.condition_control(list.len() - 1, VALUE)));
        }
    }

    /// Returns true if the message came from one of the rows.
    pub unsafe fn condition_command(&self, control: i32, code: u32) -> bool {
        if control < FIRST || control >= FIRST + MOST as i32 * 10 {
            return false;
        }
        let (row, part) = ((control - FIRST) as usize / 10, control % 10);
        match (part, code) {
            _ if self.is_filling.get() => {}
            (REMOVE, BN_CLICKED) => {
                let mut list = self.conditions();
                if row < list.len() {
                    list.remove(row);
                }
                self.set_conditions(&list);
                self.show_controls();
                self.focus(SEARCH);
                self.search(false);
            }
            (ON, BN_CLICKED) | (COLUMN, CBN_SELCHANGE) => self.search(false),
            (OP, CBN_SELCHANGE) => {
                self.show_controls();
                self.search(false);
            }
            (VALUE, EN_CHANGE) => {
                SetTimer(Some(self.window), SEARCH_TIMER, 250, None);
            }
            _ => return false,
        }
        true
    }

    pub fn is_condition(&self, control: HWND) -> bool {
        (0..self.condition_count.get()).any(|i| [ON, COLUMN, OP, VALUE].iter().any(|p| self.condition_control(i, *p) == control))
    }

    /// Shows the rows that are in use. The value goes away for conditions such as "is NULL".
    pub unsafe fn show_conditions(&self, on: bool) {
        for i in 0..MOST {
            let shown = on && i < self.condition_count.get();
            let op = self.op(i);
            for (part, needed) in [(ON, true), (COLUMN, op != CUSTOM), (OP, true), (VALUE, Filter::takes_value(op)), (REMOVE, true)] {
                let _ = ShowWindow(self.condition_control(i, part), if shown && needed { SW_SHOWNA } else { SW_HIDE });
            }
        }
    }

    /// Where the controls of a row go. The value is a field with a box.
    pub unsafe fn place_condition(&self, row: usize, area: RECT, place: &dyn Fn(i32, i32, i32, i32, i32), field: &mut dyn FnMut(i32, i32, i32, i32)) {
        let px = |n| self.px(n);
        let (x, y) = (area.left, area.top);
        let right = area.right - px(40);
        place(id(row, ON), x + px(2), y + px(8), px(16), px(16));
        let is_custom = self.op(row) == CUSTOM;
        let op = if is_custom { x + px(26) } else { x + px(212) };
        place(id(row, COLUMN), x + px(26), y + px(3), px(178), px(300));
        place(id(row, OP), op, y + px(3), px(140), px(420));
        field(id(row, VALUE), op + px(148), y, right - op - px(148));
        place(id(row, REMOVE), area.right - px(32), y, px(32), px(32));
    }
}
