<h1><img src="../docs/icon.webp" width="40" align="top" alt=""> DBFriend for Windows</h1>

One file, `DBFriend.exe`, for 64-bit Windows 10 and 11. It is written in Rust with Win32 controls and needs no installer.

![A WordPress options table in DBFriend for Windows](../docs/screenshot-windows.webp)

## Build

On Windows, with Rust installed:

```powershell
.\build.ps1        # builds ..\dist\DBFriend.exe
.\build.ps1 test   # runs the tests
```

`src/core` also runs on a Mac or on Linux. `cargo test` there tests everything but the window. The test with MySQL needs a **throwaway** server with `../shared/tests/seed.sql`, and its port in `DBFRIEND_TEST_PORT`. Without it, that test is skipped.

GitHub Actions builds the app, runs the tests, then runs the app with MySQL and takes screenshots: see `tests/smoke.ps1`.

## Files

| File | Contents |
|---|---|
| `src/core/mysql.rs` | The MySQL protocol |
| `src/core/table.rs` | Tables, conditions, changing rows |
| `src/core/sql.rs`, `value.rs` | Writing and splitting SQL; reading JSON and PHP values |
| `src/core/file.rs` | Import and export |
| `src/app.rs`, `tabs.rs`, `grid.rs`, `filters.rs` | The window, its tabs, the rows, the conditions |
| `src/actions.rs`, `form.rs` | Changing tables, import and export; the small windows for them |
| `src/connect.rs` | Saved connections and the thread that talks to MySQL |
| `build.rs` | The icon and version of the exe. The version comes from `../mac/Resources/Info.plist` |
| `sign.sh` | Signs a release. Installed copies refuse an exe that isn't signed |
