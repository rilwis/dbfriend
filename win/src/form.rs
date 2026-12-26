//! Small windows that ask for a few values, then do the work and stay open until it is done.

use crate::app::{is_down, send, set_text, text_of, App};
use crate::core::file::CANCELLED;
use crate::core::mysql::{self, Connection, Login};
use crate::draw;
use std::cell::{Cell, RefCell};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use windows::core::{w, HSTRING, PCWSTR, PWSTR};
use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::Dialogs::*;
use windows::Win32::UI::Controls::*;
use windows::Win32::UI::HiDpi::*;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;

pub enum Field {
    Text(String),
    /// A list, where something else can be typed too.
    Combo(&'static [&'static str], String),
    /// The value is the number of the choice.
    Choice(Vec<String>, usize),
    /// The value is "1" or "0".
    Check(bool),
    Note,
}

pub type Task = Box<dyn FnOnce(&Report) -> Result<String, String> + Send>;

/// How the work talks to the window. It runs in its own thread.
#[derive(Clone)]
pub struct Report {
    window: usize,
    text: Arc<Mutex<String>>,
    result: Arc<Mutex<Option<Result<String, String>>>>,
    pub cancel: Arc<AtomicBool>,
    thread: Arc<AtomicU32>,
}

impl Report {
    pub fn tell(&self, text: String) {
        if let Ok(mut t) = self.text.lock() {
            *t = text;
        }
        self.post(WM_TOLD);
    }
    fn post(&self, message: u32) {
        let _ = unsafe { PostMessageW(Some(HWND(self.window as _)), message, WPARAM(0), LPARAM(0)) };
    }
    /// A connection whose statement stops when Cancel is clicked.
    pub fn connect(&self, login: &Login, plain: bool) -> Result<Connection, String> {
        let c = if plain { Connection::open_plain(login) } else { Connection::open(login) }?;
        self.thread.store(c.thread, Ordering::Relaxed);
        Ok(c)
    }
}

const WM_TOLD: u32 = WM_APP + 2;
const WM_DONE: u32 = WM_APP + 3;
const FIRST: i32 = 200;
const OK: i32 = 1;
const CANCEL: i32 = 2;

struct Form<'a> {
    app: &'a App,
    window: Cell<HWND>,
    login: Login,
    /// The label, the box around the control if it has one, and the control.
    rows: RefCell<Vec<(String, RECT, HWND, bool)>>,
    message: RefCell<(String, bool)>,
    submit: &'a dyn Fn(HWND, &[String]) -> Result<Task, String>,
    report: RefCell<Option<Report>>,
    done: Cell<bool>,
    result: RefCell<Option<String>>,
}

thread_local! {
    static FORM: Cell<*const Form<'static>> = const { Cell::new(std::ptr::null()) };
}

/// Shows the window and returns what the work returned, or None if it was cancelled. `submit` gets the values and
/// returns the work to do. An empty error means that nothing happened yet.
pub unsafe fn ask(app: &App, login: Login, title: &str, ok: &str, fields: Vec<(&str, Field)>, submit: &dyn Fn(HWND, &[String]) -> Result<Task, String>) -> Option<String> {
    let instance: HINSTANCE = GetModuleHandleW(None).ok()?.into();
    let class = WNDCLASSEXW { cbSize: size_of::<WNDCLASSEXW>() as u32, lpfnWndProc: Some(form_proc), hInstance: instance, hCursor: LoadCursorW(None, IDC_ARROW).ok()?, lpszClassName: w!("DBFriendForm"), ..Default::default() };
    RegisterClassExW(&class); // fails quietly the second time
    let px = |n| app.px(n);
    let window = CreateWindowExW(WS_EX_DLGMODALFRAME, w!("DBFriendForm"), &HSTRING::from(title), WS_POPUP | WS_CAPTION | WS_SYSMENU | WS_CLIPCHILDREN, 0, 0, 100, 100, Some(app.window), None, Some(instance), None).ok()?;
    let form = Form { app, window: Cell::new(window), login, rows: RefCell::default(), message: RefCell::default(), submit, report: RefCell::default(), done: Cell::new(false), result: RefCell::default() };
    let add = |class: PCWSTR, id: i32, text: &str, style: i32, r: RECT| {
        let w = CreateWindowExW(WINDOW_EX_STYLE(0), class, &HSTRING::from(text), WS_CHILD | WS_VISIBLE | WS_TABSTOP | WINDOW_STYLE(style as u32), r.left, r.top, r.right - r.left, r.bottom - r.top, Some(window), Some(HMENU(id as usize as _)), Some(instance), None).unwrap_or_default();
        send(w, WM_SETFONT, app.font.get().0 as usize, 1);
        w
    };
    let (left, right) = (px(130), px(450));
    let mut y = px(18);
    let mut first = HWND::default();
    for (i, (label, field)) in fields.into_iter().enumerate() {
        let area = RECT { left, top: y, right, bottom: y + px(32) };
        let id = FIRST + i as i32;
        let list = |style: i32| add(w!("COMBOBOX"), id, "", style | CBS_AUTOHSCROLL | WS_VSCROLL.0 as i32, RECT { top: y + px(3), bottom: y + px(300), ..area });
        let mut has_box = false;
        let control = match &field {
            Field::Text(text) => {
                has_box = true;
                add(w!("EDIT"), id, text, ES_AUTOHSCROLL, RECT { left: left + px(10), top: y + px(8), right: right - px(10), bottom: y + px(25) })
            }
            Field::Combo(choices, text) => {
                let w = list(CBS_DROPDOWN);
                choices.iter().for_each(|c| { send(w, CB_ADDSTRING, 0, HSTRING::from(*c).as_ptr() as isize); });
                set_text(w, text);
                w
            }
            Field::Choice(choices, at) => {
                let w = list(CBS_DROPDOWNLIST);
                choices.iter().for_each(|c| { send(w, CB_ADDSTRING, 0, HSTRING::from(c).as_ptr() as isize); });
                send(w, CB_SETCURSEL, *at, 0);
                w
            }
            Field::Check(on) => {
                let w = add(w!("BUTTON"), id, label, BS_AUTOCHECKBOX, RECT { top: y + px(8), right: left + px(16), bottom: y + px(24), ..area });
                send(w, BM_SETCHECK, *on as usize, 0);
                w
            }
            Field::Note => HWND::default(),
        };
        let c = app.colors.get();
        let is_list = matches!(field, Field::Combo(..) | Field::Choice(..));
        let _ = SetWindowTheme(control, if is_list && c.is_dark { w!("DarkMode_CFD") } else { draw::theme(&c) }, None);
        if first.is_invalid() {
            first = control;
        }
        form.rows.borrow_mut().push((label.into(), area, control, has_box));
        y += px(42);
    }
    // Room for a message of a few lines.
    y += px(84);
    add(w!("BUTTON"), OK, ok, 0, RECT { left: right - px(204), top: y, right: right - px(108), bottom: y + px(32) });
    add(w!("BUTTON"), CANCEL, "Cancel", 0, RECT { left: right - px(96), top: y, right, bottom: y + px(32) });

    let mut size = RECT { left: 0, top: 0, right: right + px(20), bottom: y + px(50) };
    let _ = AdjustWindowRectExForDpi(&mut size, WS_POPUP | WS_CAPTION | WS_SYSMENU, false, WS_EX_DLGMODALFRAME, GetDpiForWindow(app.window));
    let (w, h) = (size.right - size.left, size.bottom - size.top);
    let mut owner = RECT::default();
    let _ = GetWindowRect(app.window, &mut owner);
    let _ = SetWindowPos(window, None, (owner.left + owner.right - w) / 2, (owner.top + (owner.bottom - owner.top - h) / 3).max(0), w, h, SWP_NOZORDER);
    app.colors.get().apply_to_title_bar(window);

    let before = FORM.replace(&form as *const Form as *const Form<'static>);
    let _ = EnableWindow(app.window, false);
    let _ = ShowWindow(window, SW_SHOW);
    let _ = SetFocus(Some(if first.is_invalid() { GetDlgItem(Some(window), CANCEL).unwrap_or_default() } else { first }));
    send(first, EM_SETSEL, 0, -1);
    let mut message = MSG::default();
    while !form.done.get() {
        if !GetMessageW(&mut message, None, 0, 0).as_bool() {
            PostQuitMessage(0);
            break;
        }
        let key = VIRTUAL_KEY(message.wParam.0 as u16);
        if message.message == WM_KEYDOWN && key == VK_RETURN && !is_down(VK_CONTROL) {
            // Return is the main button, also from a field, unless Cancel has the focus or a list is open.
            let is_open = send(message.hwnd, CB_GETDROPPEDSTATE, 0, 0) != 0 || send(GetParent(message.hwnd).unwrap_or_default(), CB_GETDROPPEDSTATE, 0, 0) != 0;
            if !is_open {
                let id = if GetDlgCtrlID(message.hwnd) == CANCEL { CANCEL } else { OK };
                send(GetDlgItem(Some(window), id).unwrap_or_default(), BM_CLICK, 0, 0);
                continue;
            }
        }
        if !IsDialogMessageW(window, &message).as_bool() {
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
    let _ = EnableWindow(app.window, true);
    FORM.set(before);
    let _ = DestroyWindow(window);
    let _ = SetForegroundWindow(app.window);
    let _ = SetFocus(Some(app.grid));
    form.result.take()
}

unsafe extern "system" fn form_proc(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    let default = || DefWindowProcW(window, message, wparam, lparam);
    let Some(form) = FORM.get().as_ref().filter(|f| f.window.get() == window) else { return default() };
    match message {
        WM_PAINT => {
            let mut paint = PAINTSTRUCT::default();
            let dc = BeginPaint(window, &mut paint);
            form.paint(dc);
            let _ = EndPaint(window, &paint);
        }
        WM_ERASEBKGND => return LRESULT(1),
        WM_CTLCOLOREDIT | WM_CTLCOLORSTATIC | WM_CTLCOLORLISTBOX | WM_CTLCOLORBTN => {
            let (dc, c) = (HDC(wparam.0 as _), form.app.colors.get());
            let is_check = send(HWND(lparam.0 as _), WM_GETDLGCODE, 0, 0) & DLGC_BUTTON as isize != 0;
            let back = if is_check { c.panel } else { c.list };
            SetTextColor(dc, c.text);
            SetBkColor(dc, back);
            return LRESULT(draw::brush(dc, back).0 as isize);
        }
        WM_NOTIFY => {
            let head = &*(lparam.0 as *const NMHDR);
            if [OK, CANCEL].contains(&(head.idFrom as i32)) {
                return form.app.notify(lparam);
            }
            return LRESULT(0);
        }
        WM_LBUTTONDOWN => {
            // The text next to a check box belongs to it.
            let (x, y) = (lparam.0 as i16 as i32, (lparam.0 >> 16) as i16 as i32);
            let hit = form.rows.borrow().iter().find(|(_, r, w, _)| y >= r.top && y < r.bottom && x >= r.left && send(*w, WM_GETDLGCODE, 0, 0) & DLGC_BUTTON as isize != 0).map(|r| r.2);
            if let Some(w) = hit {
                send(w, BM_CLICK, 0, 0);
            }
        }
        WM_COMMAND => match ((wparam.0 & 0xFFFF) as i32, (wparam.0 >> 16) as u32) {
            (OK, BN_CLICKED) => form.start(),
            (CANCEL, BN_CLICKED) => form.cancel(),
            (_, EN_SETFOCUS | EN_KILLFOCUS) => {
                let _ = InvalidateRect(Some(window), None, false);
            }
            _ => {}
        },
        WM_CLOSE => form.cancel(),
        WM_TOLD => {
            let text = form.report.borrow().as_ref().and_then(|r| r.text.lock().ok().map(|t| t.clone()));
            form.say(&text.unwrap_or_default(), false);
        }
        WM_DONE => form.finish(),
        _ => return default(),
    }
    LRESULT(0)
}

impl Form<'_> {
    unsafe fn say(&self, text: &str, is_error: bool) {
        *self.message.borrow_mut() = (text.into(), is_error);
        let _ = InvalidateRect(Some(self.window.get()), None, false);
    }

    unsafe fn focus(&self, id: i32) {
        let _ = SetFocus(GetDlgItem(Some(self.window.get()), id).ok());
    }

    unsafe fn enable(&self, on: bool) {
        for (_, _, w, _) in self.rows.borrow().iter() {
            let _ = EnableWindow(*w, on);
        }
        let _ = EnableWindow(GetDlgItem(Some(self.window.get()), OK).unwrap_or_default(), on);
    }

    unsafe fn start(&self) {
        if self.report.borrow().is_some() {
            return;
        }
        let value = |w: HWND| {
            let mut class = [0u16; 16];
            let n = GetClassNameW(w, &mut class);
            match String::from_utf16_lossy(&class[..n as usize]).to_uppercase().as_str() {
                "BUTTON" => send(w, BM_GETCHECK, 0, 0).to_string(),
                "COMBOBOX" if GetWindowLongW(w, GWL_STYLE) & 3 == CBS_DROPDOWNLIST => send(w, CB_GETCURSEL, 0, 0).to_string(),
                _ => text_of(w),
            }
        };
        let values: Vec<String> = self.rows.borrow().iter().map(|r| if r.2.is_invalid() { String::new() } else { value(r.2) }).collect();
        let window = self.window.get();
        match (self.submit)(window, &values) {
            Err(e) => self.say(&e, true),
            Ok(task) => {
                let report = Report { window: window.0 as usize, text: Arc::default(), result: Arc::default(), cancel: Arc::default(), thread: Arc::default() };
                *self.report.borrow_mut() = Some(report.clone());
                self.enable(false);
                self.focus(CANCEL);
                self.say("Working…", false);
                std::thread::spawn(move || {
                    let result = task(&report);
                    if let Ok(mut r) = report.result.lock() {
                        *r = Some(result);
                    }
                    report.post(WM_DONE);
                });
            }
        }
    }

    unsafe fn finish(&self) {
        let Some(report) = self.report.borrow_mut().take() else { return };
        let result = report.result.lock().ok().and_then(|mut r| r.take());
        match result {
            Some(Ok(text)) => {
                *self.result.borrow_mut() = Some(text);
                self.done.set(true);
            }
            Some(Err(e)) => {
                self.enable(true);
                self.focus(OK);
                self.say(if report.cancel.load(Ordering::Relaxed) { CANCELLED } else { &e }, true);
            }
            None => self.done.set(true),
        }
    }

    unsafe fn cancel(&self) {
        let Some(report) = self.report.borrow().clone() else { return self.done.set(true) };
        report.cancel.store(true, Ordering::Relaxed);
        self.say("Cancelling…", false);
        let (login, thread) = (self.login.clone(), report.thread.load(Ordering::Relaxed));
        if thread > 0 {
            std::thread::spawn(move || mysql::cancel(&login, thread));
        }
    }

    unsafe fn paint(&self, target: HDC) {
        let (app, mut r) = (self.app, RECT::default());
        let _ = GetClientRect(self.window.get(), &mut r);
        let (c, font, px) = (app.colors.get(), app.font.get(), |n| app.px(n));
        let dc = CreateCompatibleDC(Some(target));
        let bitmap = CreateCompatibleBitmap(target, r.right.max(1), r.bottom.max(1));
        let old = SelectObject(dc, bitmap.into());
        draw::fill(dc, r, c.panel);
        for (label, area, control, has_box) in self.rows.borrow().iter() {
            if control.is_invalid() {
                draw::text(dc, font, label, RECT { left: px(20), ..*area }, c.gray, DT_LEFT);
            } else if send(*control, WM_GETDLGCODE, 0, 0) & DLGC_BUTTON as isize != 0 {
                draw::text(dc, font, label, RECT { left: area.left + px(24), ..*area }, c.text, DT_LEFT);
            } else {
                draw::text(dc, font, label, RECT { left: px(20), right: area.left - px(8), ..*area }, c.gray, DT_LEFT);
            }
            if *has_box {
                draw::round(dc, *area, px(5), c.list);
                draw::outline(dc, *area, px(5), if GetFocus() == *control { c.accent } else { c.border }, px(1).max(1), false);
            }
        }
        let (text, is_error) = &*self.message.borrow();
        let mut text: Vec<u16> = text.encode_utf16().collect();
        if !text.is_empty() {
            let before = SelectObject(dc, font.into());
            SetTextColor(dc, if *is_error { c.red } else { c.gray });
            SetBkMode(dc, TRANSPARENT);
            DrawTextW(dc, &mut text, &mut RECT { left: px(20), top: r.bottom - px(134), right: r.right - px(20), bottom: r.bottom - px(56) }, DT_WORDBREAK | DT_NOPREFIX | DT_END_ELLIPSIS);
            SelectObject(dc, before);
        }
        let _ = BitBlt(target, 0, 0, r.right, r.bottom, Some(dc), 0, 0, SRCCOPY);
        SelectObject(dc, old);
        let _ = DeleteObject(bitmap.into());
        let _ = DeleteDC(dc);
    }
}

/// Asks for a file to open or to save. `kinds` is like "SQL files\0*.sql\0".
pub unsafe fn pick_file(owner: HWND, save: bool, name: &str, kinds: &str, extension: PCWSTR) -> Option<PathBuf> {
    // Windows refuses these in a file name.
    let name: String = name.chars().map(|c| if "\\/:*?\"<>|".contains(c) || c.is_control() { '-' } else { c }).collect();
    let mut path = vec![0u16; 32768];
    name.encode_utf16().take(200).enumerate().for_each(|(i, c)| path[i] = c);
    let kinds: Vec<u16> = format!("{kinds}All files\0*.*\0\0").encode_utf16().collect();
    let mut dialog = OPENFILENAMEW {
        lStructSize: size_of::<OPENFILENAMEW>() as u32,
        hwndOwner: owner,
        lpstrFilter: PCWSTR(kinds.as_ptr()),
        lpstrFile: PWSTR(path.as_mut_ptr()),
        nMaxFile: path.len() as u32,
        lpstrDefExt: extension,
        Flags: OFN_EXPLORER | OFN_NOCHANGEDIR | OFN_HIDEREADONLY | if save { OFN_OVERWRITEPROMPT | OFN_PATHMUSTEXIST } else { OFN_FILEMUSTEXIST },
        ..Default::default()
    };
    let picked = if save { GetSaveFileNameW(&mut dialog) } else { GetOpenFileNameW(&mut dialog) };
    let end = path.iter().position(|c| *c == 0)?;
    picked.as_bool().then(|| PathBuf::from(String::from_utf16_lossy(&path[..end])))
}

/// Work that only runs statements.
pub fn statements(login: Login, list: Vec<String>) -> Task {
    Box::new(move |report| {
        let mut c = report.connect(&login, false)?;
        list.iter().try_for_each(|s| c.query(s).map(|_| ())).map(|_| String::new())
    })
}
