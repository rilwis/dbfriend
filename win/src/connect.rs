//! Saved connections, and the thread that talks to MySQL.

use crate::core::mysql::{self, Connection, Login};
use crate::Message;
use std::ptr::null_mut;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::Arc;
use std::thread::JoinHandle;
use windows::core::{w, HSTRING, PCWSTR, PWSTR};
use windows::Win32::Foundation::*;
use windows::Win32::Security::Cryptography::*;
use windows::Win32::System::Registry::*;

const KEY: PCWSTR = w!("Software\\DBFriend\\Connections");

// Each connection is one registry value. Its name is user@host:port, its data the password, which only this
// Windows account can read.

pub fn name(l: &Login) -> String {
    format!("{}@{}:{}", l.user, l.host, l.port)
}

pub fn saved() -> Vec<String> {
    let mut out = Vec::new();
    unsafe {
        let mut key = HKEY::default();
        if RegOpenKeyExW(HKEY_CURRENT_USER, KEY, None, KEY_READ, &mut key).is_err() {
            return out;
        }
        loop {
            let (mut name, mut len) = ([0u16; 1024], 1024);
            if RegEnumValueW(key, out.len() as u32, Some(PWSTR(name.as_mut_ptr())), &mut len, None, None, None, None).is_err() {
                break;
            }
            out.push(String::from_utf16_lossy(&name[..len as usize]));
        }
        let _ = RegCloseKey(key);
    }
    out.sort_by_key(|n| n.to_lowercase());
    out
}

pub fn read(name: &str) -> Option<Login> {
    let (user, rest) = name.rsplit_once('@')?;
    let (host, port) = rest.rsplit_once(':')?;
    let (mut data, mut len) = (vec![0u8; 4096], 4096u32);
    let found = unsafe { RegGetValueW(HKEY_CURRENT_USER, KEY, &HSTRING::from(name), RRF_RT_REG_BINARY, None, Some(data.as_mut_ptr() as _), Some(&mut len)) };
    data.truncate(if found.is_ok() { len as usize } else { 0 });
    let password = seal(&data, false).and_then(|p| String::from_utf8(p).ok()).unwrap_or_default();
    Some(Login { host: host.into(), port: port.parse().ok()?, user: user.into(), password, database: String::new() })
}

pub fn save(l: &Login) {
    if let Some(data) = seal(l.password.as_bytes(), true) {
        unsafe {
            let _ = RegSetKeyValueW(HKEY_CURRENT_USER, KEY, &HSTRING::from(name(l)), REG_BINARY.0, Some(data.as_ptr() as _), data.len() as u32);
        }
    }
}

pub fn remove(name: &str) {
    unsafe {
        let _ = RegDeleteKeyValueW(HKEY_CURRENT_USER, KEY, &HSTRING::from(name));
    }
}

/// Encrypts or decrypts with the key of the Windows account.
fn seal(data: &[u8], encrypt: bool) -> Option<Vec<u8>> {
    let input = CRYPT_INTEGER_BLOB { cbData: data.len() as u32, pbData: data.as_ptr() as _ };
    let mut out = CRYPT_INTEGER_BLOB { cbData: 0, pbData: null_mut() };
    unsafe {
        let done = if encrypt {
            CryptProtectData(&input, None, None, None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        } else {
            CryptUnprotectData(&input, None, None, None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        };
        done.ok()?;
        let result = if out.cbData == 0 { vec![] } else { std::slice::from_raw_parts(out.pbData, out.cbData as usize).to_vec() };
        LocalFree(Some(HLOCAL(out.pbData as _)));
        Some(result)
    }
}

type Job = Box<dyn FnOnce(&mut Connection, &dyn Fn(Message)) + Send>;

/// Runs jobs one after the other. The thread ends when this is dropped.
pub struct Worker {
    jobs: Sender<Job>,
    login: Login,
    thread: Arc<AtomicU32>,
    handle: JoinHandle<()>,
}

impl Worker {
    /// `started` runs first, with the new connection or the reason why there is none.
    pub fn start(login: Login, post: impl Fn(Message) + Send + 'static, started: impl FnOnce(Result<&mut Connection, String>) -> Message + Send + 'static) -> Worker {
        let (jobs, queue) = channel::<Job>();
        let thread = Arc::new(AtomicU32::new(0));
        let (own_login, own_thread) = (login.clone(), thread.clone());
        let handle = std::thread::spawn(move || {
            let mut c = match Connection::open(&login) {
                Ok(c) => c,
                Err(e) => return post(started(Err(e))),
            };
            thread.store(c.thread, Ordering::Relaxed);
            post(started(Ok(&mut c)));
            for job in queue {
                // MySQL restarted, or closed a connection that was idle for hours.
                if c.broken || c.is_closed() {
                    let login = c.login().clone();
                    if let Ok(new) = Connection::open(&login) {
                        c = new;
                        thread.store(c.thread, Ordering::Relaxed);
                    }
                }
                job(&mut c, &post);
            }
        });
        Worker { jobs, login: own_login, thread: own_thread, handle }
    }

    pub fn run(&self, job: impl FnOnce(&mut Connection, &dyn Fn(Message)) + Send + 'static) {
        let _ = self.jobs.send(Box::new(job));
    }

    /// False if it could not connect.
    pub fn is_alive(&self) -> bool {
        !self.handle.is_finished()
    }

    /// Stops the statement that is running.
    pub fn cancel(&self) {
        let (login, thread) = (self.login.clone(), self.thread.load(Ordering::Relaxed));
        std::thread::spawn(move || mysql::cancel(&login, thread));
    }
}
