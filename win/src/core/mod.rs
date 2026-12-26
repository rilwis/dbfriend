//! Everything that doesn't touch the window. It runs on any system, so it is tested against a real MySQL on the Mac too.

pub mod file;
pub mod mysql;
pub mod sql;
pub mod table;
#[cfg(test)]
mod tests;
pub mod value;
