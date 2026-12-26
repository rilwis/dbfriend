# DBFriend for Windows

One file, `DBFriend.exe`, for 64-bit Windows 10 and 11. It is written in Rust with Win32 controls and needs no installer.

![A WordPress options table in DBFriend for Windows](../docs/screenshot-windows.webp)

**This is a first version.** Automated tests drive its window on Windows Server with MySQL 8.4.

## What it does

- Remembers connections. Windows encrypts the passwords for your account.
- Lists databases and tables. Right-click a table, or click **More…**, to make, rename, empty, drop, import or export.
- Opens tables and SQL in tabs. One click shows a table in a gray tab that the next table replaces. Double-click to keep it.
- Shows 1000 rows a page. Click a column name to sort.
- Searches as you type. A condition works too: `id > 10`, `status = draft`, `name: anna`, `id in 1,2,3`, `note is null`. In tables of 300,000 rows or more it waits for Enter.
- **Filter** adds a condition below the search field, up to 8. Click **Match all** to switch to **Match any**. The operator **SQL** takes a condition you write yourself.
- Changes a cell in place. Enter, Tab or a click elsewhere saves it, Esc cancels it.
- Adds and deletes rows. It always asks before it deletes.
- Shows long values, JSON and PHP serialized values in a panel on the right.
- **Columns** and **Indexes** show the structure of a table and change it. Double-click a column to edit it.
- Runs SQL, one statement or all of them. Each SQL tab has its own connection.
- Imports `.sql` files of any size. Exports SQL and CSV.
- Updates itself.

Only the Mac app has these: redo, recent searches, a list of values to choose from in a condition, and the window that shows a value as a tree.

## Keys

| Key | Does |
|---|---|
| Enter, F2, double-click | Change the cell |
| Shift+Enter | New line in the cell |
| Ctrl+Z | Undo the last change of a cell |
| Ctrl+I | Add a row |
| Delete | Delete the selected rows |
| Ctrl+F | Search |
| Ctrl+Alt+F | Add a condition |
| Ctrl+Shift+F | Filter by the value of the cell |
| Ctrl+R, F5 | Refresh |
| Ctrl+T | New SQL tab |
| Ctrl+Tab, Ctrl+Shift+Tab | Next, previous tab |
| Ctrl+W, middle click | Close the tab |
| Ctrl+Enter | Run the statement at the cursor |
| Ctrl+Shift+Enter | Run all statements |
| Ctrl+Shift+I, Ctrl+Shift+E | Import, export |

Right-click a cell to set it to NULL. About is in the menu of the title bar: right-click the title bar.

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
