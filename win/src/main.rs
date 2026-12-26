#![cfg_attr(windows, windows_subsystem = "windows")]
#![cfg_attr(not(windows), allow(dead_code))]

mod core;

#[cfg(windows)]
mod actions;
#[cfg(windows)]
mod app;
#[cfg(windows)]
mod connect;
#[cfg(windows)]
mod draw;
#[cfg(windows)]
mod filters;
#[cfg(windows)]
mod form;
#[cfg(windows)]
mod grid;
#[cfg(windows)]
mod shell;
#[cfg(windows)]
mod tabs;
#[cfg(all(test, windows))]
mod tests;
#[cfg(windows)]
mod updater;

#[cfg(windows)]
use app::Message;

fn main() {
    #[cfg(windows)]
    app::run().unwrap();
    #[cfg(not(windows))]
    println!("This is the Windows app. On a Mac, only `cargo test` is useful.");
}
