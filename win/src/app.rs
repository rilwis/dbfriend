//! The window: connecting, the list of tables, the search field and the SQL editor. The rows are in grid.rs.

use crate::connect::{self, Worker};
use crate::core::mysql::{Connection, Login, Rows};
use crate::core::table::{self, Request, TableInfo, Undo};
use crate::draw::{self, Palette};
use crate::grid::{self, Doc, Draft};
use crate::tabs::{Tab, View};
use crate::{filters, shell, updater};
use std::cell::{Cell, RefCell};
use std::sync::mpsc::{channel, Receiver, Sender};
use std::time::Instant;
use windows::core::{w, Result, HSTRING, PCWSTR};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::*;
use windows::Win32::UI::HiDpi::*;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;

// The ids of the controls. The smoke test uses them too.
pub const UPDATE: i32 = 5;
pub const HOST: i32 = 10;
pub const PORT: i32 = 11;
pub const USER: i32 = 12;
pub const PASSWORD: i32 = 13;
pub const CONNECT: i32 = 14;
pub const SAVED: i32 = 15;
pub const REMOVE: i32 = 16;
pub const DATABASES: i32 = 20;
pub const TABLE_FILTER: i32 = 21;
pub const TABLES: i32 = 22;
pub const CONNECTIONS: i32 = 23;
pub const MORE: i32 = 24;
pub const SEARCH: i32 = 30;
pub const ADD: i32 = 31;
pub const DELETE: i32 = 32;
pub const REFRESH: i32 = 33;
pub const MODE: i32 = 34;
pub const FILTER: i32 = 37;
pub const ANY: i32 = 38;
pub const EDIT: i32 = 39;
pub const PREVIOUS: i32 = 35;
pub const NEXT: i32 = 36;
pub const QUERY: i32 = 40;
pub const RUN: i32 = 41;
pub const RUN_ALL: i32 = 42;
pub const EXPORT: i32 = 43;
pub const VIEW_DATA: i32 = 44;
pub const VIEW_COLUMNS: i32 = 45;
pub const VIEW_INDEXES: i32 = 46;
pub const GRID: i32 = 50;
pub const DETAIL: i32 = 51;

pub const ABOUT: usize = 0x10; // system menu ids below 0xF000 are free, the low 4 bits are not
/// Results are waiting in `messages`.
const WM_NEWS: u32 = WM_APP + 1;
/// The height of the row of tabs.
const TABS: i32 = 36;
pub const MINUTE_TIMER: usize = 1;
pub const SEARCH_TIMER: usize = 2;

type Outcome<T> = std::result::Result<T, String>;

/// News from another thread. The first number says which load it belongs to, so that late answers are ignored.
pub enum Message {
    Connected(usize, Outcome<(Vec<String>, String)>),
    Tables(usize, Outcome<Vec<TableInfo>>),
    Page(usize, Outcome<(Request, Rows)>),
    Count(usize, Option<String>),
    Value { load: usize, row: usize, column: usize, edit: bool, value: Outcome<Option<String>> },
    Saved { load: usize, row: usize, column: usize, typed: Option<String>, is_undo: bool, result: Outcome<(Undo, Rows)> },
    Inserted(usize, Draft, Outcome<u64>),
    Deleted(usize, Outcome<usize>),
    /// The shape of the table and the statement that makes it.
    Shape(usize, Outcome<(Request, String)>),
    Ran(usize, Outcome<Ran>),
    Databases(usize, Option<String>, Outcome<Vec<String>>),
    Ready,
    UpdateChecked,
    UpdateReady(Outcome<()>),
}

/// What statements returned.
pub struct Ran {
    pub rows: Rows,
    pub affected: u64,
    pub ms: u128,
    /// Tables may have been made or removed.
    pub changes: bool,
}

pub struct App {
    pub window: HWND,
    pub grid: HWND,
    pub editor: HWND,
    pub detail: HWND,
    pub colors: Cell<Palette>,
    pub font: Cell<HFONT>,
    pub mono: Cell<HFONT>,
    pub doc: RefCell<Doc>,
    /// The column of the current cell.
    pub column: Cell<usize>,
    pub status: RefCell<(String, bool)>,
    pub worker: RefCell<Option<Worker>>,
    pub tabs: RefCell<Vec<Tab>>,
    /// The number of the tab in front.
    pub active: Cell<usize>,
    /// The last number given to a load.
    pub counter: Cell<usize>,
    /// The table of the tab in front, with its search and order.
    pub base: RefCell<Option<Request>>,
    /// Any of the conditions is enough.
    pub any: Cell<bool>,
    pub condition_count: Cell<usize>,
    pub login: RefCell<Option<Login>>,
    pub databases: RefCell<Vec<String>>,
    /// Changes on their way to MySQL.
    pub saving: Cell<usize>,
    pub undo: RefCell<Vec<(Request, Undo)>>,
    is_closing: Cell<bool>,
    pub session: Cell<usize>,
    connecting: RefCell<Option<Login>>,
    is_connected: Cell<bool>,
    pub database: RefCell<String>,
    pub tables: RefCell<Vec<TableInfo>>,
    /// The tables that match the filter, as they are listed.
    pub listed: RefCell<Vec<TableInfo>>,
    /// The rounded boxes around the fields.
    boxes: RefCell<Vec<(RECT, i32)>>,
    tab_boxes: RefCell<Vec<RECT>>,
    detail_title: RefCell<String>,
    detail_box: Cell<RECT>,
    /// Where the content under the search field starts.
    top: Cell<i32>,
    /// Text set by the app itself doesn't start a search.
    pub is_filling: Cell<bool>,
    sender: Sender<Message>,
    pub messages: Receiver<Message>,
    last_used: Cell<Instant>,
    is_updating: Cell<bool>,
}

thread_local! {
    /// Set once, when the window has all its controls. Never freed.
    static APP: Cell<Option<&'static App>> = const { Cell::new(None) };
}

pub fn current() -> Option<&'static App> {
    APP.get()
}

pub fn run() -> Result<()> {
    updater::clean_up();
    let background = std::env::args_os().any(|a| a == updater::BACKGROUND);
    unsafe {
        draw::start();
        let _ = InitCommonControlsEx(&INITCOMMONCONTROLSEX { dwSize: size_of::<INITCOMMONCONTROLSEX>() as u32, dwICC: ICC_LISTVIEW_CLASSES | ICC_STANDARD_CLASSES });
        let instance: HINSTANCE = GetModuleHandleW(None)?.into();
        let class = WNDCLASSEXW {
            cbSize: size_of::<WNDCLASSEXW>() as u32,
            style: CS_DBLCLKS,
            lpfnWndProc: Some(window_proc),
            hInstance: instance,
            hIcon: LoadIconW(Some(instance), PCWSTR(1 as _))?,
            hCursor: LoadCursorW(None, IDC_ARROW)?,
            lpszClassName: w!("DBFriend"),
            ..Default::default()
        };
        RegisterClassExW(&class);
        let window = CreateWindowExW(WINDOW_EX_STYLE(0), class.lpszClassName, w!("DBFriend"), WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN, CW_USEDEFAULT, CW_USEDEFAULT, 100, 100, None, None, Some(instance), None)?;
        let app: &'static App = Box::leak(Box::new(App::new(window, instance)?));
        APP.set(Some(app));
        grid::start(app);
        app.fit_window();
        app.show_saved();
        app.show_controls();
        if background {
            let _ = SetWindowPos(window, Some(HWND_BOTTOM), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
        } else {
            let _ = ShowWindow(window, SW_SHOWDEFAULT);
            // Focus would also bring a window in the background to the front.
            app.focus(CONNECT);
        }
        SetTimer(Some(window), MINUTE_TIMER, if updater::unused_time().as_secs() < 60 { 1000 } else { 60_000 }, None);
        app.every_minute();

        let mut message = MSG::default();
        while GetMessageW(&mut message, None, 0, 0).as_bool() {
            if message.message == WM_KEYDOWN && app.key(message.hwnd, VIRTUAL_KEY(message.wParam.0 as u16)) {
                continue;
            }
            // The editors use Tab, Return and Esc themselves.
            let own_keys = message.hwnd == app.editor || message.hwnd == app.get(QUERY);
            if own_keys || !IsDialogMessageW(window, &message).as_bool() {
                let _ = TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
        // Quitting also installs a new version that is ready.
        let _ = updater::replace_app();
    }
    Ok(())
}

unsafe extern "system" fn window_proc(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    let default = || DefWindowProcW(window, message, wparam, lparam);
    let Some(app) = APP.get() else { return default() };
    let id = (wparam.0 & 0xFFFF) as i32;
    let code = (wparam.0 >> 16 & 0xFFFF) as u32;
    match message {
        WM_PAINT => {
            let mut paint = PAINTSTRUCT::default();
            let dc = BeginPaint(window, &mut paint);
            app.paint(dc);
            let _ = EndPaint(window, &paint);
        }
        WM_ERASEBKGND => return LRESULT(1),
        WM_SIZE => app.layout(),
        WM_GETMINMAXINFO => (*(lparam.0 as *mut MINMAXINFO)).ptMinTrackSize = POINT { x: app.px(860), y: app.px(500) },
        WM_DPICHANGED => {
            let r = *(lparam.0 as *const RECT);
            app.set_font();
            let _ = SetWindowPos(window, None, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE);
            app.layout();
        }
        WM_SETTINGCHANGE | WM_SYSCOLORCHANGE => app.set_colors(),
        WM_CTLCOLOREDIT | WM_CTLCOLORSTATIC | WM_CTLCOLORLISTBOX | WM_CTLCOLORBTN => return app.color(HDC(wparam.0 as _), HWND(lparam.0 as _)),
        WM_DRAWITEM => app.draw_item(&*(lparam.0 as *const DRAWITEMSTRUCT)),
        WM_NOTIFY => return app.notify(lparam),
        WM_COMMAND => app.command(id, code),
        WM_SYSCOMMAND if wparam.0 & 0xFFF0 == ABOUT => app.about(),
        WM_LBUTTONDOWN | WM_LBUTTONDBLCLK | WM_MBUTTONDOWN => app.click_tab(message, POINT { x: lparam.0 as i16 as i32, y: (lparam.0 >> 16) as i16 as i32 }),
        WM_CONTEXTMENU if HWND(wparam.0 as _) == app.get(TABLES) => app.show_table_menu(lparam),
        WM_NEWS => app.receive(),
        WM_TIMER if wparam.0 == SEARCH_TIMER => app.search_typed(),
        WM_TIMER => app.every_minute(),
        WM_CLOSE => app.close(),
        WM_DESTROY => PostQuitMessage(0),
        _ => return default(),
    }
    LRESULT(0)
}

pub unsafe fn send(window: HWND, message: u32, w: usize, l: isize) -> isize {
    SendMessageW(window, message, Some(WPARAM(w)), Some(LPARAM(l))).0
}

pub unsafe fn text_of(window: HWND) -> String {
    let mut text = vec![0u16; GetWindowTextLengthW(window) as usize + 1];
    let len = GetWindowTextW(window, &mut text);
    String::from_utf16_lossy(&text[..len as usize])
}

pub unsafe fn set_text(window: HWND, text: &str) {
    let _ = SetWindowTextW(window, &HSTRING::from(text));
}

pub fn is_down(key: VIRTUAL_KEY) -> bool {
    unsafe { GetKeyState(key.0 as i32) < 0 }
}

impl App {
    unsafe fn new(window: HWND, instance: HINSTANCE) -> Result<App> {
        let add = |class: PCWSTR, id: i32, text: PCWSTR, style: i32| {
            CreateWindowExW(WINDOW_EX_STYLE(0), class, text, WS_CHILD | WS_TABSTOP | WS_CLIPSIBLINGS | WINDOW_STYLE(style as u32), 0, 0, 0, 0, Some(window), Some(HMENU(id as usize as _)), Some(instance), None)
        };
        let (button, edit, list) = (w!("BUTTON"), w!("EDIT"), w!("LISTBOX"));
        let scroll = WS_VSCROLL.0 as i32;
        let list_style = LBS_NOTIFY | LBS_OWNERDRAWFIXED | LBS_HASSTRINGS | LBS_NOINTEGRALHEIGHT | scroll;
        // The order is the order of the Tab key.
        add(list, SAVED, w!("Saved connections"), list_style)?;
        for (id, name) in [(HOST, w!("127.0.0.1")), (PORT, w!("3306")), (USER, w!("root"))] {
            add(edit, id, name, ES_AUTOHSCROLL)?;
        }
        add(edit, PASSWORD, w!(""), ES_AUTOHSCROLL | ES_PASSWORD)?;
        add(button, CONNECT, w!("Connect"), 0)?;
        add(button, REMOVE, w!("Remove"), 0)?;
        add(w!("COMBOBOX"), DATABASES, w!(""), CBS_DROPDOWNLIST | CBS_HASSTRINGS | scroll)?;
        add(edit, TABLE_FILTER, w!(""), ES_AUTOHSCROLL)?;
        add(list, TABLES, w!("Tables"), list_style)?;
        add(button, CONNECTIONS, w!("Connections"), 0)?;
        add(button, MORE, w!("More…"), 0)?;
        add(edit, SEARCH, w!(""), ES_AUTOHSCROLL)?;
        for (id, name) in [(ANY, w!("")), (FILTER, w!("Filter")), (RUN, w!("Run")), (RUN_ALL, w!("Run All")), (EXPORT, w!("Export CSV")), (ADD, w!("Add Row")), (EDIT, w!("Edit")), (DELETE, w!("Delete")), (REFRESH, w!("Refresh")), (MODE, w!("New SQL"))] {
            add(button, id, name, 0)?;
        }
        filters::create(window, instance)?;
        add(edit, QUERY, w!(""), ES_MULTILINE | ES_WANTRETURN | ES_NOHIDESEL | ES_AUTOVSCROLL | scroll)?;
        let grid = add(w!("SysListView32"), GRID, w!("Rows"), (LVS_REPORT | LVS_OWNERDATA | LVS_SHOWSELALWAYS | WS_CLIPCHILDREN.0) as i32)?;
        let detail = add(edit, DETAIL, w!(""), ES_MULTILINE | ES_READONLY | scroll)?;
        for (id, name) in [(VIEW_DATA, w!("Data")), (VIEW_COLUMNS, w!("Columns")), (VIEW_INDEXES, w!("Indexes")), (PREVIOUS, w!("Previous")), (NEXT, w!("Next")), (UPDATE, w!(""))] {
            add(button, id, name, 0)?;
        }
        let editor = CreateWindowExW(WINDOW_EX_STYLE(0), edit, None, WS_CHILD | WINDOW_STYLE((ES_MULTILINE | ES_AUTOVSCROLL | ES_AUTOHSCROLL) as u32), 0, 0, 0, 0, Some(grid), Some(HMENU(1 as _)), Some(instance), None)?;

        let menu = GetSystemMenu(window, false);
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, None);
        let _ = AppendMenuW(menu, MF_STRING, ABOUT, w!("About DBFriend"));
        let (sender, messages) = channel();
        let app = App {
            window, grid, editor, detail, sender, messages,
            colors: Cell::default(),
            font: Cell::default(),
            mono: Cell::default(),
            doc: RefCell::default(),
            column: Cell::new(0),
            status: RefCell::default(),
            worker: RefCell::default(),
            tabs: RefCell::default(),
            active: Cell::new(0),
            counter: Cell::new(0),
            base: RefCell::default(),
            any: Cell::new(false),
            condition_count: Cell::new(0),
            login: RefCell::default(),
            databases: RefCell::default(),
            tab_boxes: RefCell::default(),
            saving: Cell::new(0),
            undo: RefCell::default(),
            is_closing: Cell::new(false),
            session: Cell::new(0),
            connecting: RefCell::default(),
            is_connected: Cell::new(false),
            database: RefCell::default(),
            tables: RefCell::default(),
            listed: RefCell::default(),
            boxes: RefCell::default(),
            detail_title: RefCell::default(),
            detail_box: Cell::default(),
            top: Cell::new(0),
            is_filling: Cell::new(false),
            last_used: Cell::new(Instant::now()),
            is_updating: Cell::new(false),
        };
        for (id, hint) in [(PASSWORD, w!("Password")), (TABLE_FILTER, w!("Filter tables")), (SEARCH, w!("Search, or id > 10, status = draft, name: anna"))] {
            send(app.get(id), EM_SETCUEBANNER, 1, hint.as_ptr() as isize);
        }
        for w in [app.get(QUERY), detail, editor] {
            send(w, EM_SETLIMITTEXT, 0, 0); // no limit
        }
        app.set_font();
        app.set_colors();
        Ok(app)
    }

    pub fn get(&self, id: i32) -> HWND {
        unsafe { GetDlgItem(Some(self.window), id) }.unwrap_or_default()
    }

    pub unsafe fn focus(&self, id: i32) {
        let _ = SetFocus(Some(self.get(id)));
    }

    pub unsafe fn text(&self, id: i32) -> String {
        text_of(self.get(id))
    }

    pub fn px(&self, n: i32) -> i32 {
        n * unsafe { GetDpiForWindow(self.window) } as i32 / 96
    }

    /// Gives the window its first size, inside the screen's work area.
    unsafe fn fit_window(&self) {
        let mut info = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
        let _ = GetMonitorInfoW(MonitorFromWindow(self.window, MONITOR_DEFAULTTONEAREST), &mut info);
        let area = info.rcWork;
        let (w, h) = (self.px(1180).min(area.right - area.left), self.px(740).min(area.bottom - area.top));
        let _ = SetWindowPos(self.window, None, (area.left + area.right - w) / 2, (area.top + area.bottom - h) / 2, w, h, SWP_NOZORDER | SWP_NOACTIVATE);
    }

    unsafe fn children(&self) -> Vec<HWND> {
        let mut all = Vec::new();
        let mut next = GetWindow(self.window, GW_CHILD);
        while let Ok(w) = next {
            all.push(w);
            next = GetWindow(w, GW_HWNDNEXT);
        }
        all
    }

    unsafe fn set_font(&self) {
        let mut metrics = NONCLIENTMETRICSW { cbSize: size_of::<NONCLIENTMETRICSW>() as u32, ..Default::default() };
        let _ = SystemParametersInfoForDpi(SPI_GETNONCLIENTMETRICS.0, metrics.cbSize, Some(&mut metrics as *mut _ as _), 0, GetDpiForWindow(self.window));
        let mut font = metrics.lfMessageFont;
        let ui = CreateFontIndirectW(&font);
        font.lfFaceName = [0; 32];
        "Consolas".encode_utf16().enumerate().for_each(|(i, c)| font.lfFaceName[i] = c);
        font.lfHeight = font.lfHeight * 13 / 12;
        let mono = CreateFontIndirectW(&font);
        for w in self.children() {
            let font = if w == self.detail || w == self.get(QUERY) { mono } else { ui };
            send(w, WM_SETFONT, font.0 as usize, 1);
        }
        send(self.editor, WM_SETFONT, ui.0 as usize, 1);
        for id in [SAVED, TABLES] {
            send(self.get(id), LB_SETITEMHEIGHT, 0, self.px(26) as isize);
        }
        // An empty image is the only way to set the height of the rows.
        let images = ImageList_Create(1, self.px(26), ILC_COLOR, 1, 0);
        let old = send(self.grid, LVM_SETIMAGELIST, LVSIL_SMALL as usize, images.0);
        if old != 0 {
            let _ = ImageList_Destroy(Some(HIMAGELIST(old)));
        }
        let _ = DeleteObject(self.font.replace(ui).into());
        let _ = DeleteObject(self.mono.replace(mono).into());
    }

    unsafe fn set_colors(&self) {
        let colors = Palette::current();
        self.colors.set(colors);
        colors.apply_to_title_bar(self.window);
        for w in self.children().into_iter().chain([self.editor]) {
            let _ = SetWindowTheme(w, draw::theme(&colors), None);
        }
        for w in self.children() {
            let id = GetDlgCtrlID(w);
            if colors.is_dark && (id == DATABASES || filters::is_list(id)) {
                let _ = SetWindowTheme(w, w!("DarkMode_CFD"), None);
            }
        }
        let header = HWND(send(self.grid, LVM_GETHEADER, 0, 0) as _);
        let _ = SetWindowTheme(header, if colors.is_dark { w!("DarkMode_ItemsView") } else { w!("ItemsView") }, None);
        send(self.grid, LVM_SETBKCOLOR, 0, colors.list.0 as isize);
        let _ = RedrawWindow(Some(self.window), None, None, RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN);
    }

    unsafe fn color(&self, dc: HDC, control: HWND) -> LRESULT {
        let c = self.colors.get();
        let back = if [self.get(TABLES), self.get(SAVED)].contains(&control) || filters::is_check(GetDlgCtrlID(control)) { c.panel } else { c.list };
        SetTextColor(dc, c.text);
        SetBkColor(dc, back);
        LRESULT(draw::brush(dc, back).0 as isize)
    }

    unsafe fn client(&self) -> RECT {
        let mut client = RECT::default();
        let _ = GetClientRect(self.window, &mut client);
        client
    }

    // What is on screen

    pub unsafe fn show_controls(&self) {
        let on = self.is_connected.get();
        let view = self.view().filter(|_| on);
        let base = self.base.borrow();
        // Before its columns are known, a table can't be searched or changed.
        let request = base.as_ref().filter(|r| !r.shape.columns.is_empty());
        let page = request.map_or(0, |r| r.page);
        let has_key = request.is_some_and(|r| !r.shape.key.is_empty());
        let is_loaded = request.is_some();
        drop(base);
        let has_next = self.doc.borrow().has_next;
        let failed = updater::failed();
        let busy = self.connecting.borrow().is_some();
        let (is_data, is_query, is_columns) = (view == Some(View::Data), view == Some(View::Query), view == Some(View::Columns));
        let is_table = view.is_some() && !is_query;
        for (ids, shown) in [
            (&[SAVED, HOST, PORT, USER, PASSWORD, CONNECT, REMOVE][..], !on),
            (&[DATABASES, TABLE_FILTER, TABLES, CONNECTIONS, MORE, MODE], on),
            (&[GRID, DETAIL], view.is_some()),
            (&[SEARCH, FILTER], is_data),
            (&[ANY], is_data && self.condition_count.get() > 1),
            (&[ADD, DELETE, REFRESH, VIEW_DATA, VIEW_COLUMNS, VIEW_INDEXES], is_table),
            (&[EDIT], is_columns),
            (&[QUERY, RUN, RUN_ALL, EXPORT], is_query),
            (&[PREVIOUS, NEXT], is_data && (page > 0 || has_next)),
            (&[UPDATE], failed.is_some()),
        ] {
            for id in ids {
                let _ = ShowWindow(self.get(*id), if shown { SW_SHOWNA } else { SW_HIDE });
            }
        }
        self.show_conditions(is_data);
        let is_running = self.is_running();
        for (id, enabled) in [
            (CONNECT, !busy),
            (REMOVE, send(self.get(SAVED), LB_GETCURSEL, 0, 0) >= 0),
            (SEARCH, is_loaded),
            (FILTER, is_loaded),
            (ADD, is_loaded),
            (DELETE, is_loaded && (has_key || !is_data)),
            (PREVIOUS, page > 0),
            (NEXT, has_next),
            (RUN_ALL, !is_running),
            (UPDATE, !self.is_updating.get()),
        ] {
            let _ = EnableWindow(self.get(id), enabled);
        }
        set_text(self.get(CONNECT), if busy { "Connecting…" } else { "Connect" });
        set_text(self.get(ADD), match view { Some(View::Columns) => "Add Column", Some(View::Indexes) => "Add Index", _ => "Add Row" });
        set_text(self.get(ANY), if self.any.get() { "Match any" } else { "Match all" });
        set_text(self.get(RUN), if is_running { "Stop" } else { "Run" });
        set_text(self.get(UPDATE), &if self.is_updating.get() { "Updating…".into() } else { format!("Update to {}", failed.unwrap_or_default()) });
        self.layout();
        for id in [VIEW_DATA, VIEW_COLUMNS, VIEW_INDEXES] {
            let _ = InvalidateRect(Some(self.get(id)), None, false);
        }
    }

    pub unsafe fn set_status(&self, text: impl Into<String>, is_error: bool) {
        *self.status.borrow_mut() = (text.into().replace(['\r', '\n'], " "), is_error);
        let _ = InvalidateRect(Some(self.window), None, false);
    }

    pub unsafe fn set_detail(&self, title: &str, text: &str) {
        *self.detail_title.borrow_mut() = title.into();
        set_text(self.detail, &text.replace("\r\n", "\n").replace('\n', "\r\n"));
        let _ = InvalidateRect(Some(self.window), Some(&self.detail_box.get()), false);
    }

    unsafe fn layout(&self) {
        let r = self.client();
        let px = |n| self.px(n);
        let mut boxes = Vec::new();
        let place = |id: i32, x: i32, y: i32, w: i32, h: i32| {
            let _ = SetWindowPos(self.get(id), None, x, y, w.max(0), h.max(0), SWP_NOZORDER | SWP_NOACTIVATE);
        };
        // A one-line field sits in the middle of its box.
        let line = px(17);
        let mut field = |id: i32, x: i32, y: i32, w: i32| {
            let h = px(32);
            boxes.push((RECT { left: x, top: y, right: x + w, bottom: y + h }, id));
            place(id, x + px(10), y + (h - line) / 2, w - px(20), line);
        };
        let (gap, side, bar) = (px(8), px(230), px(48));
        let bottom = r.bottom - px(40);
        place(UPDATE, r.right - gap - px(130), bottom + px(4), px(130), px(32));

        // Connecting
        let (x, top) = (r.right / 2 + px(20), px(110));
        place(SAVED, r.right / 2 - px(320), top, px(290), px(236));
        place(REMOVE, r.right / 2 - px(320), top + px(250), px(90), px(32));
        field(HOST, x, top, px(210));
        field(PORT, x + px(218), top, px(82));
        field(USER, x, top + px(60), px(300));
        field(PASSWORD, x, top + px(120), px(300));
        place(CONNECT, x, top + px(174), px(300), px(34));

        // Tables
        place(DATABASES, gap, px(10), side - 2 * gap, px(300));
        field(TABLE_FILTER, gap, bar, side - 2 * gap);
        place(TABLES, 0, bar + px(40), side, bottom - bar - px(40));
        place(CONNECTIONS, gap, bottom + px(4), px(110), px(32));

        place(MORE, gap + px(116), bottom + px(4), px(80), px(32));

        // The tabs
        let left = side + 1;
        let strip = px(TABS);
        place(MODE, r.right - gap - px(84), px(3), px(84), px(30));
        let count = self.tabs.borrow().len() as i32;
        let width = ((r.right - gap * 2 - px(90) - left) / count.max(1)).min(px(190));
        *self.tab_boxes.borrow_mut() = (0..count).map(|i| RECT { left: left + i * width, top: 0, right: left + (i + 1) * width, bottom: strip }).collect();

        // The rows
        let view = self.view();
        let is_query = view == Some(View::Query);
        let (mut right, y) = (r.right - gap, strip + gap);
        let buttons: &[(i32, i32)] = match view {
            Some(View::Data) => &[(REFRESH, 74), (DELETE, 68), (ADD, 80), (FILTER, 62)],
            Some(View::Columns) => &[(REFRESH, 74), (DELETE, 68), (EDIT, 60), (ADD, 102)],
            _ => &[(REFRESH, 74), (DELETE, 68), (ADD, 102)],
        };
        for (id, w) in buttons {
            right -= px(*w);
            place(*id, right, y, px(*w), px(32));
            right -= px(6);
        }
        let mut top = strip + bar;
        if view == Some(View::Data) {
            let conditions = self.condition_count.get();
            if conditions > 1 {
                right -= px(86);
                place(ANY, right, y, px(86), px(32));
                right -= px(6);
            }
            field(SEARCH, left + gap, y, right - left - gap);
            for i in 0..conditions {
                self.place_condition(i, RECT { left: left + gap, top: top - px(2), right: r.right - gap, bottom: top + px(30) }, &place, &mut field);
                top += px(38);
            }
        }
        place(RUN, left + gap, y, px(80), px(32));
        place(RUN_ALL, left + gap + px(86), y, px(80), px(32));
        place(EXPORT, left + gap + px(172), y, px(94), px(32));
        for (i, id) in [VIEW_DATA, VIEW_COLUMNS, VIEW_INDEXES].into_iter().enumerate() {
            place(id, left + gap + i as i32 * px(76), bottom + px(4), px(72), px(32));
        }
        self.top.set(top);
        if is_query {
            let h = (bottom - top) * 2 / 5;
            place(QUERY, left + px(10), top + px(6), r.right - left - px(12), h - px(10));
            top += h + 1;
        }
        let detail = if r.right >= px(960) { px(310) } else { 0 };
        place(GRID, left, top, r.right - left - detail, bottom - top);
        place(DETAIL, r.right - detail + px(12), top + px(34), detail - px(12), bottom - top - px(34));
        self.detail_box.set(RECT { left: r.right - detail, top, right: r.right, bottom });
        place(NEXT, r.right - gap - px(76), bottom + px(4), px(76), px(32));
        place(PREVIOUS, r.right - gap - px(160), bottom + px(4), px(78), px(32));
        if IsWindowVisible(self.get(UPDATE)).as_bool() {
            place(NEXT, r.right - gap * 2 - px(206), bottom + px(4), px(76), px(32));
            place(PREVIOUS, r.right - gap * 2 - px(290), bottom + px(4), px(78), px(32));
        }
        *self.boxes.borrow_mut() = boxes;
        let _ = InvalidateRect(Some(self.window), None, false);
    }

    unsafe fn paint(&self, target: HDC) {
        let (c, r, px) = (self.colors.get(), self.client(), |n| self.px(n));
        // Drawn in memory first, so that nothing flickers.
        let dc = CreateCompatibleDC(Some(target));
        let bitmap = CreateCompatibleBitmap(target, r.right.max(1), r.bottom.max(1));
        let old = SelectObject(dc, bitmap.into());
        let font = self.font.get();
        draw::fill(dc, r, c.panel);
        let bottom = r.bottom - px(40);
        let (status, is_error) = self.status.borrow().clone();
        let color = if is_error { c.red } else { c.gray };
        if self.is_connected.get() {
            let (left, view) = (px(230), self.view());
            let bar = self.top.get();
            draw::fill(dc, RECT { left: left + 1, top: bar, right: r.right, bottom }, c.list);
            draw::fill(dc, RECT { left, right: left + 1, ..r }, c.line);
            self.paint_tabs(dc);
            let d = self.detail_box.get();
            for y in [px(TABS) - 1, bar - 1, d.top - 1, bottom] {
                draw::fill(dc, RECT { left, top: y, right: r.right, bottom: y + 1 }, c.line);
            }
            if view.is_none() {
                draw::text(dc, font, "Choose a table on the left", RECT { left, top: bar, right: r.right, bottom }, c.faint, DT_CENTER);
            } else if d.right > d.left {
                draw::fill(dc, RECT { right: d.left + 1, ..d }, c.line);
                draw::text(dc, font, &self.detail_title.borrow(), RECT { left: d.left + px(12), top: d.top, right: d.right - px(8), bottom: d.top + px(34) }, c.gray, DT_LEFT);
            }
            draw::text(dc, font, &status, RECT { left: left + if matches!(view, None | Some(View::Query)) { px(12) } else { px(244) }, top: bottom, right: r.right - px(180), bottom: r.bottom }, color, DT_LEFT);
        } else {
            let (x, top) = (r.right / 2 + px(20), px(110));
            let label = |text: &str, x: i32, y: i32| draw::text(dc, font, text, RECT { left: x, top: y - px(22), right: x + px(300), bottom: y - px(2) }, c.gray, DT_LEFT);
            label("Saved connections", r.right / 2 - px(320), top);
            label("Host", x, top);
            label("Port", x + px(218), top);
            label("User", x, top + px(60));
            label("Password", x, top + px(120));
            let mut text: Vec<u16> = status.encode_utf16().collect();
            if !text.is_empty() {
                let before = SelectObject(dc, font.into());
                SetTextColor(dc, color);
                SetBkMode(dc, TRANSPARENT);
                DrawTextW(dc, &mut text, &mut RECT { left: x, top: top + px(222), right: x + px(300), bottom }, DT_WORDBREAK | DT_NOPREFIX);
                SelectObject(dc, before);
            }
        }
        for (rect, id) in self.boxes.borrow().iter() {
            let field = self.get(*id);
            if IsWindowVisible(field).as_bool() {
                let focused = GetFocus() == field;
                draw::round(dc, *rect, px(5), c.list);
                draw::outline(dc, *rect, px(5), if focused { c.accent } else { c.border }, px(1).max(1), false);
            }
        }
        let _ = BitBlt(target, 0, 0, r.right, r.bottom, Some(dc), 0, 0, SRCCOPY);
        SelectObject(dc, old);
        let _ = DeleteObject(bitmap.into());
        let _ = DeleteDC(dc);
    }

    unsafe fn paint_tabs(&self, dc: HDC) {
        let (c, px) = (self.colors.get(), |n| self.px(n));
        let tabs = self.tabs.borrow();
        for (i, (r, t)) in self.tab_boxes.borrow().iter().zip(tabs.iter()).enumerate() {
            let is_front = i == self.active.get();
            if is_front {
                draw::fill(dc, *r, c.list);
                draw::fill(dc, RECT { bottom: r.top + px(2), ..*r }, c.accent);
            }
            draw::fill(dc, RECT { left: r.right - 1, ..*r }, c.line);
            let title = if t.is_running { format!("{} …", t.title) } else { t.title.clone() };
            // A tab that the next table replaces is gray.
            let color = if t.is_preview { c.gray } else { c.text };
            draw::text(dc, self.font.get(), &title, RECT { left: r.left + px(12), right: r.right - px(28), ..*r }, color, DT_LEFT);
            draw::text(dc, self.font.get(), "×", RECT { left: r.right - px(28), right: r.right - px(6), ..*r }, c.gray, DT_CENTER);
        }
    }

    unsafe fn click_tab(&self, message: u32, at: POINT) {
        let hit = self.tab_boxes.borrow().iter().position(|r| PtInRect(r, at).as_bool());
        let Some(i) = hit.filter(|_| self.is_connected.get()) else { return };
        let is_cross = at.x > self.tab_boxes.borrow()[i].right - self.px(28);
        if message == WM_MBUTTONDOWN || is_cross {
            // The second half of a double click must not close the next tab too.
            if message != WM_LBUTTONDBLCLK {
                self.close_tab(i);
            }
        } else {
            self.activate(i);
            if message == WM_LBUTTONDBLCLK {
                self.pin();
            }
        }
    }

    unsafe fn show_table_menu(&self, lparam: LPARAM) {
        let list = self.get(TABLES);
        // With the keyboard there is no point, and the menu is for the selected table.
        if lparam.0 != -1 {
            let mut at = POINT { x: lparam.0 as i16 as i32, y: (lparam.0 >> 16) as i16 as i32 };
            let _ = ScreenToClient(list, &mut at);
            let hit = send(list, LB_ITEMFROMPOINT, 0, (at.y as isize) << 16 | (at.x as isize & 0xFFFF));
            if hit >> 16 & 1 != 0 || self.listed.borrow().is_empty() {
                return self.table_menu(None);
            }
            send(list, LB_SETCURSEL, (hit & 0xFFFF) as usize, 0);
        }
        self.table_menu(self.listed_table());
        self.mark_table();
    }

    /// A row of the saved connections or of the tables.
    unsafe fn draw_item(&self, item: &DRAWITEMSTRUCT) {
        let (c, dc, r) = (self.colors.get(), item.hDC, item.rcItem);
        draw::fill(dc, r, c.panel);
        if item.itemID == u32::MAX {
            return;
        }
        let is_table = item.CtlID == TABLES as u32;
        let (name, is_view) = if is_table {
            self.listed.borrow().get(item.itemID as usize).map(|t| (t.name.clone(), t.is_view)).unwrap_or_default()
        } else {
            let mut name = vec![0u16; send(item.hwndItem, LB_GETTEXTLEN, item.itemID as usize, 0).max(0) as usize + 1];
            let len = send(item.hwndItem, LB_GETTEXT, item.itemID as usize, name.as_mut_ptr() as isize).max(0);
            (String::from_utf16_lossy(&name[..len as usize]), false)
        };
        let selected = item.itemState.0 & ODS_SELECTED.0 != 0;
        let mut color = if is_view { c.gray } else { c.text };
        if selected {
            draw::round(dc, RECT { left: r.left + self.px(6), right: r.right - self.px(6), ..r }, self.px(5), if c.is_high_contrast { c.accent } else { c.row_selected });
            color = if c.is_high_contrast { c.on_accent } else { c.text };
        }
        draw::text(dc, self.font.get(), &name, RECT { left: r.left + self.px(14), right: r.right - self.px(10), ..r }, color, DT_LEFT);
    }

    pub unsafe fn notify(&self, lparam: LPARAM) -> LRESULT {
        let head = &*(lparam.0 as *const NMHDR);
        if head.hwndFrom == self.grid {
            return self.grid_notify(lparam);
        }
        if head.code != NM_CUSTOMDRAW {
            return LRESULT(0);
        }
        // A button
        let item = &*(lparam.0 as *const NMCUSTOMDRAW);
        if item.dwDrawStage != CDDS_PREPAINT {
            return LRESULT(CDRF_DODEFAULT as isize);
        }
        let (c, dc, r) = (self.colors.get(), item.hdc, item.rc);
        let is = |flag: NMCUSTOMDRAW_DRAW_STATE_FLAGS| item.uItemState.0 & flag.0 != 0;
        let id = head.idFrom as i32;
        if head.hwndFrom == self.get(id) && filters::is_check(id) {
            return LRESULT(CDRF_DODEFAULT as isize);
        }
        // 1 is the main button of a form.
        let main = [CONNECT, RUN, UPDATE, 1].contains(&id);
        let is_view = match id {
            VIEW_DATA => self.view() == Some(View::Data),
            VIEW_COLUMNS => self.view() == Some(View::Columns),
            VIEW_INDEXES => self.view() == Some(View::Indexes),
            _ => false,
        };
        let (back, text) = match () {
            _ if is(CDIS_DISABLED) => (c.panel, c.faint),
            _ if main => (if is(CDIS_HOT) { c.accent_hot } else { c.accent }, c.on_accent),
            _ if is_view && !c.is_high_contrast => (c.row_selected, c.text),
            _ if is(CDIS_SELECTED) => (c.button_pressed, c.text),
            _ if is(CDIS_HOT) => (c.button_hot, c.text),
            _ => (c.button, c.text),
        };
        draw::fill(dc, r, c.panel);
        draw::round(dc, r, self.px(5), back);
        if !main || is(CDIS_DISABLED) {
            draw::outline(dc, r, self.px(5), c.border, 1, false);
        }
        draw::text(dc, self.font.get(), &text_of(head.hwndFrom), r, text, DT_CENTER);
        if is(CDIS_FOCUS) && send(head.hwndFrom, WM_QUERYUISTATE, 0, 0) & UISF_HIDEFOCUS as isize == 0 {
            draw::outline(dc, draw::inset(r, self.px(2)), self.px(4), text, 1, false);
        }
        LRESULT(CDRF_SKIPDEFAULT as isize)
    }

    unsafe fn command(&self, id: i32, code: u32) {
        if self.condition_command(id, code) {
            return;
        }
        match (id, code) {
            (CONNECT, BN_CLICKED) => self.connect(),
            (SAVED, LBN_SELCHANGE) => self.pick_saved(),
            (SAVED, LBN_DBLCLK) => self.connect(),
            (REMOVE, BN_CLICKED) => self.remove_saved(),
            (CONNECTIONS, BN_CLICKED) => self.disconnect(),
            (DATABASES, CBN_SELCHANGE) => self.pick_database(),
            (TABLE_FILTER, EN_CHANGE) => self.list_tables(),
            (TABLES, LBN_SELCHANGE | LBN_DBLCLK) => {
                if let Some(t) = self.listed_table() {
                    self.open_table(&t, code == LBN_SELCHANGE, View::Data);
                    self.focus(TABLES);
                }
            }
            (MORE, BN_CLICKED) => self.table_menu(self.listed_table()),
            (VIEW_DATA, BN_CLICKED) => self.set_view(View::Data),
            (VIEW_COLUMNS, BN_CLICKED) => self.set_view(View::Columns),
            (VIEW_INDEXES, BN_CLICKED) => self.set_view(View::Indexes),
            (FILTER, BN_CLICKED) => self.add_condition(None),
            (ANY, BN_CLICKED) => {
                self.any.set(!self.any.get());
                self.show_controls();
                self.search(false);
            }
            (EXPORT, BN_CLICKED) => self.export_current(),
            (EDIT, BN_CLICKED) => self.edit_part(),
            (ADD, BN_CLICKED) if self.view() != Some(View::Data) => self.add_part(),
            (DELETE, BN_CLICKED) if self.view() != Some(View::Data) => self.drop_part(),
            (SEARCH, EN_CHANGE) if !self.is_filling.get() => {
                SetTimer(Some(self.window), SEARCH_TIMER, 250, None);
            }
            (ADD, BN_CLICKED) => self.add_row(),
            (DELETE, BN_CLICKED) => self.delete_rows(),
            (REFRESH, BN_CLICKED) => self.refresh(),
            (PREVIOUS, BN_CLICKED) => self.turn_page(false),
            (NEXT, BN_CLICKED) => self.turn_page(true),
            (MODE, BN_CLICKED) => self.new_query(),
            (RUN, BN_CLICKED) if self.is_running() => self.stop(),
            (RUN, BN_CLICKED) => self.run_sql(false),
            (RUN_ALL, BN_CLICKED) => self.run_sql(true),
            (UPDATE, BN_CLICKED) => self.update_now(),
            (_, EN_SETFOCUS | EN_KILLFOCUS) if id < GRID || id >= 100 => {
                let _ = InvalidateRect(Some(self.window), None, false);
            }
            _ => {}
        }
    }

    /// Returns true if the key did something here.
    unsafe fn key(&self, target: HWND, key: VIRTUAL_KEY) -> bool {
        let (control, shift) = (is_down(VK_CONTROL), is_down(VK_SHIFT));
        if is_down(VK_MENU) {
            let is_filter = control && key == VK_F && self.is_connected.get();
            if is_filter {
                self.add_condition(None);
            }
            return is_filter;
        }
        if target == self.editor {
            return self.editor_key(key, control, shift);
        }
        // Return presses the button that has the focus.
        if key == VK_RETURN && send(target, WM_GETDLGCODE, 0, 0) & DLGC_BUTTON as isize != 0 {
            send(target, BM_CLICK, 0, 0);
            return true;
        }
        if !self.is_connected.get() {
            if key == VK_RETURN {
                self.connect();
                return true;
            }
            return false;
        }
        let view = self.view();
        let (is_sql, is_data) = (view == Some(View::Query), view == Some(View::Data));
        match (key, control) {
            (VK_T, true) => self.new_query(),
            (VK_W, true) => self.close_tab(self.active.get()),
            (VK_TAB, true) => self.next_tab(shift),
            (VK_I, true) if shift => self.import(),
            (VK_E, true) if shift => self.export_current(),
            (VK_F, true) if shift && is_data => self.filter_by_cell(),
            (VK_F, true) if is_data => {
                self.focus(SEARCH);
                send(self.get(SEARCH), EM_SETSEL, 0, -1);
            }
            (VK_F5, _) | (VK_R, true) if !is_sql => self.refresh(),
            (VK_F5, _) | (VK_RETURN, true) if is_sql => {
                if !self.is_running() {
                    self.run_sql(shift);
                }
            }
            (VK_I, true) if is_data => self.add_row(),
            (VK_I, true) if !is_sql => self.add_part(),
            (VK_A, true) if target == self.get(QUERY) || target == self.detail => {
                send(target, EM_SETSEL, 0, -1);
            }
            (VK_RETURN, _) if target == self.get(SEARCH) || self.is_condition(target) => self.search(true),
            (VK_DOWN, _) if target == self.get(SEARCH) => {
                let _ = SetFocus(Some(self.grid));
            }
            (VK_ESCAPE, _) if target == self.get(SEARCH) => {
                set_text(target, "");
                self.search(false);
            }
            // Else Windows would close the window.
            (VK_ESCAPE, _) if target == self.detail => {}
            (VK_DOWN, _) if target == self.get(TABLE_FILTER) => self.focus(TABLES),
            _ if target == self.grid => return self.grid_key(key, control),
            _ => return false,
        }
        true
    }

    // Connecting

    unsafe fn show_saved(&self) {
        let list = self.get(SAVED);
        send(list, LB_RESETCONTENT, 0, 0);
        for name in connect::saved() {
            send(list, LB_ADDSTRING, 0, HSTRING::from(name).as_ptr() as isize);
        }
        if send(list, LB_GETCOUNT, 0, 0) > 0 {
            send(list, LB_SETCURSEL, 0, 0);
            self.pick_saved();
        }
    }

    unsafe fn saved_name(&self) -> Option<String> {
        let list = self.get(SAVED);
        let i = usize::try_from(send(list, LB_GETCURSEL, 0, 0)).ok()?;
        let mut name = vec![0u16; send(list, LB_GETTEXTLEN, i, 0).max(0) as usize + 1];
        let len = send(list, LB_GETTEXT, i, name.as_mut_ptr() as isize).max(0);
        Some(String::from_utf16_lossy(&name[..len as usize]))
    }

    unsafe fn pick_saved(&self) {
        if let Some(l) = self.saved_name().and_then(|n| connect::read(&n)) {
            for (id, text) in [(HOST, &l.host), (PORT, &l.port.to_string()), (USER, &l.user), (PASSWORD, &l.password)] {
                set_text(self.get(id), text);
            }
        }
        let _ = EnableWindow(self.get(REMOVE), true);
    }

    unsafe fn remove_saved(&self) {
        let Some(name) = self.saved_name() else { return };
        if self.ask(&format!("Remove the saved connection {name}?"), "The databases are not touched.") {
            connect::remove(&name);
            self.show_saved();
            self.show_controls();
        }
    }

    unsafe fn connect(&self) {
        if self.connecting.borrow().is_some() {
            return;
        }
        let Ok(port) = self.text(PORT).trim().parse() else { return self.set_status("The port must be a number, usually 3306.", true) };
        let login = Login { host: self.text(HOST).trim().into(), port, user: self.text(USER).trim().into(), password: self.text(PASSWORD), database: String::new() };
        *self.connecting.borrow_mut() = Some(login.clone());
        self.set_status("", false);
        self.session.set(self.session.get() + 1);
        let session = self.session.get();
        let worker = Worker::start(login, self.poster(), move |c| {
            Message::Connected(session, c.and_then(|c| Ok((table::databases(c)?, c.version.clone()))))
        });
        *self.worker.borrow_mut() = Some(worker);
        self.show_controls();
    }

    pub unsafe fn connected(&self, result: Outcome<(Vec<String>, String)>) {
        let login = self.connecting.borrow_mut().take();
        let (databases, version) = match result {
            Ok(r) => r,
            Err(e) => {
                *self.worker.borrow_mut() = None;
                self.show_controls();
                return self.set_status(e, true);
            }
        };
        *self.login.borrow_mut() = login.clone();
        if let Some(l) = &login {
            connect::save(l);
            set_text(self.window, &format!("{} – DBFriend", connect::name(l)));
        }
        self.is_connected.set(true);
        self.list_databases(databases, None);
        self.set_status(format!("MySQL {version}"), false);
        self.show_controls();
        self.pick_database();
        self.focus(TABLE_FILTER);
    }

    unsafe fn disconnect(&self) {
        self.close_all();
        // The thread finishes the changes it already has, then ends.
        *self.worker.borrow_mut() = None;
        *self.login.borrow_mut() = None;
        self.session.set(self.session.get() + 1);
        self.is_connected.set(false);
        self.undo.borrow_mut().clear();
        self.set_status("", false);
        set_text(self.window, "DBFriend");
        self.show_saved();
        self.show_controls();
        self.focus(CONNECT);
    }

    // Databases and tables

    unsafe fn list_databases(&self, all: Vec<String>, wanted: Option<&str>) {
        let list = self.get(DATABASES);
        send(list, CB_RESETCONTENT, 0, 0);
        for d in &all {
            send(list, CB_ADDSTRING, 0, HSTRING::from(d).as_ptr() as isize);
        }
        send(list, CB_SETCURSEL, all.iter().position(|d| Some(d.as_str()) == wanted).unwrap_or(0), 0);
        *self.databases.borrow_mut() = all;
    }

    pub unsafe fn databases_loaded(&self, wanted: Option<String>, result: Outcome<Vec<String>>) {
        match result {
            Ok(all) => {
                self.list_databases(all, wanted.as_deref());
                self.pick_database();
            }
            Err(e) => self.set_status(e, true),
        }
    }

    pub unsafe fn load_databases(&self, wanted: Option<String>) {
        let session = self.session.get();
        self.work(move |c, post| post(Message::Databases(session, wanted, table::databases(c))));
    }

    /// Open tabs of other databases stay open.
    unsafe fn pick_database(&self) {
        let db = self.text(DATABASES);
        if self.database.replace(db.clone()) != db {
            self.tables.borrow_mut().clear();
            set_text(self.get(TABLE_FILTER), "");
        }
        self.list_tables();
        self.load_tables();
    }

    pub unsafe fn load_tables(&self) {
        let (db, session) = (self.database.borrow().clone(), self.session.get());
        if db.is_empty() {
            return;
        }
        self.work(move |c, post| {
            let result = c.use_database(&db).and_then(|_| table::tables(c, &db));
            post(Message::Tables(session, result));
        });
    }

    pub unsafe fn list_tables(&self) {
        let filter = self.text(TABLE_FILTER).trim().to_lowercase();
        let listed: Vec<TableInfo> = self.tables.borrow().iter().filter(|t| t.name.to_lowercase().contains(&filter)).cloned().collect();
        *self.listed.borrow_mut() = listed.clone();
        let list = self.get(TABLES);
        send(list, WM_SETREDRAW, 0, 0);
        send(list, LB_RESETCONTENT, 0, 0);
        for t in &listed {
            send(list, LB_ADDSTRING, 0, HSTRING::from(&t.name).as_ptr() as isize);
        }
        self.mark_table();
        send(list, WM_SETREDRAW, 1, 0);
        let _ = InvalidateRect(Some(list), None, true);
    }

    pub unsafe fn work(&self, job: impl FnOnce(&mut Connection, &dyn Fn(Message)) + Send + 'static) {
        if let Some(w) = &*self.worker.borrow() {
            w.run(job);
        }
    }

    /// Changes that are being saved are finished first. If one fails, the window stays open to show why.
    unsafe fn close(&self) {
        self.commit();
        self.leave_draft();
        self.is_closing.set(true);
        self.finish_closing();
    }

    pub unsafe fn finish_closing(&self) {
        if self.is_closing.get() && self.saving.get() == 0 {
            self.stop_all();
            let _ = DestroyWindow(self.window);
        }
    }

    // Dialogs

    pub unsafe fn ask(&self, heading: &str, text: &str) -> bool {
        shell::show(self.window, w!("DBFriend"), heading, text, TDCBF_YES_BUTTON | TDCBF_NO_BUTTON, IDNO) == IDYES
    }

    pub unsafe fn warn(&self, heading: &str, text: &str) {
        self.is_closing.set(false);
        // The text of the dialog can hold links, so a message from MySQL must not look like one.
        shell::show(self.window, w!("DBFriend"), heading, &text.replace('<', "‹").replace('>', "›"), TDCBF_OK_BUTTON, IDOK);
    }

    unsafe fn about(&self) {
        shell::show(self.window, w!("About DBFriend"), &format!("DBFriend {}", updater::VERSION), &shell::copyright(), TDCBF_OK_BUTTON, IDOK);
    }

    // Updates

    unsafe fn every_minute(&self) {
        let post = self.poster();
        updater::check_if_due(move || post(Message::UpdateChecked));
        // A disabled window has a dialog open. An open database is never interrupted: the update then waits for the app to quit.
        if GetForegroundWindow() == self.window || self.is_updating.get() || !IsWindowEnabled(self.window).as_bool() || self.worker.borrow().is_some() {
            self.last_used.set(Instant::now());
        }
        if updater::is_ready() && self.last_used.get().elapsed() > updater::unused_time() {
            self.restart(true);
        }
    }

    /// Replaces the exe before quitting: if that fails, keep running instead of restarting over and over.
    unsafe fn restart(&self, background: bool) {
        let exe = std::env::current_exe();
        match (updater::replace_app(), exe) {
            (Ok(true), Ok(exe)) => {
                updater::reopen(&exe, background);
                self.close();
            }
            (Err(e), _) => {
                self.show_controls();
                if !background {
                    self.update_failed(&e);
                }
            }
            _ => {}
        }
    }

    pub unsafe fn update_ready(&self, result: Outcome<()>) {
        self.is_updating.set(false);
        match result {
            Ok(()) => self.restart(false),
            Err(e) => {
                self.show_controls();
                self.update_failed(&e);
            }
        }
    }

    pub fn poster(&self) -> impl Fn(Message) + Clone + Send + 'static {
        poster(self.window, self.sender.clone())
    }

    unsafe fn update_now(&self) {
        self.is_updating.set(true);
        self.show_controls();
        let post = self.poster();
        std::thread::spawn(move || post(Message::UpdateReady(updater::check())));
    }

    unsafe fn update_failed(&self, reason: &str) {
        let text = format!("Couldn’t update DBFriend\n\n{reason}\n\nYou can download the new version and replace the app yourself. Open the download page?");
        if MessageBoxW(Some(self.window), &HSTRING::from(text), w!("DBFriend"), MB_YESNO | MB_ICONWARNING) == IDYES {
            shell::open(updater::PAGE);
        }
    }
}

/// Sends a message to the window from any thread.
fn poster(window: HWND, sender: Sender<Message>) -> impl Fn(Message) + Clone + Send + 'static {
    let window = window.0 as usize;
    move |message| {
        if sender.send(message).is_ok() {
            let _ = unsafe { PostMessageW(Some(HWND(window as _)), WM_NEWS, WPARAM(0), LPARAM(0)) };
        }
    }
}
