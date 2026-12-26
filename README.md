<h1><img src="docs/icon.webp" width="40" align="top" alt=""> DBFriend</h1>

A tiny MySQL manager for macOS and Windows. Browse, search and edit the databases on your own computer.

![A WordPress options table in DBFriend, with a PHP serialized value shown as JSON](docs/screenshot.webp)

**Download:** [macOS](https://github.com/rilwis/dbfriend/releases/latest/download/DBFriend.dmg) · [Windows](https://github.com/rilwis/dbfriend/releases/latest/download/DBFriend.exe)

## Why DBFriend

- **Really light.** Each app is less than 1 MB. Both are native: Swift and AppKit on macOS, Rust and Win32 on Windows, with no Electron.
- **Search as you type.** Type any text, or a condition such as `status = draft`. Add more conditions when you need them.
- **Edit in place.** Double-click a cell, type, and click elsewhere. The change is saved, and you can undo it.
- **Made for WordPress too.** PHP serialized values and JSON are shown in a form you can read.
- **Files of any size.** Import runs a `.sql` file straight from the disk, so a large file doesn't fill the memory.

## Install

### macOS

You need macOS 14 or later on a Mac with Apple silicon.

1. Download [**DBFriend.dmg**](https://github.com/rilwis/dbfriend/releases/latest/download/DBFriend.dmg) and open it.
2. Drag **DBFriend** onto **Applications**, then open it from there.
3. DBFriend is not notarized by Apple, so macOS blocks it the first time. Click **Done**, go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to DBFriend. You only do this once.

### Windows

You need 64-bit Windows 10 or 11.

1. Download [**DBFriend.exe**](https://github.com/rilwis/dbfriend/releases/latest/download/DBFriend.exe). There is nothing to install.
2. Move it to a folder of your own, such as **Documents**, so it can update itself, and open it.
3. The app has no paid certificate, so Windows may show a blue warning the first time. Click **More info**, then **Run anyway**.

### Updates

DBFriend keeps itself up to date. It checks GitHub for a new version when it starts and then once a day, downloads it in the background and checks its signature. The new version is installed when you quit, or after the app has been left unused for 30 minutes with no database open.

## Use

1. Enter the host, port, user and password of your MySQL server and connect. DBFriend remembers the connection.
2. Click a table to look at it. Double-click it to keep it in its own tab.
3. Double-click a cell to change it. Click elsewhere to save, or press <kbd>Esc</kbd> to cancel.

Right-click a table to rename, empty, drop or export it. Right-click a cell to set it to NULL or to filter by its value.

### Search and filter

Type in the field above the rows:

| Type | To find |
|---|---|
| `anna` | Rows with this text in any column |
| `name: anna` | Rows whose name contains this text |
| `id > 100`, `status != draft` | Rows that match the condition |
| `id in 1,2,3`, `id between 1 and 9` | Rows with one of these values |
| `note is null` | Rows with no value |

Add conditions below the field to combine several of them. You can turn each one on or off, or write your own as SQL. In tables of about 300,000 rows or more, the search waits for <kbd>Return</kbd>.

### Shortcuts

On Windows, use <kbd>Ctrl</kbd> instead of <kbd>⌘</kbd>, <kbd>Alt</kbd> instead of <kbd>⌥</kbd> and <kbd>Enter</kbd> instead of <kbd>Return</kbd>.

| Key | Action |
|---|---|
| <kbd>⌘</kbd><kbd>F</kbd> | Search |
| <kbd>⌘</kbd><kbd>⌥</kbd><kbd>F</kbd> | Add a condition |
| <kbd>⌘</kbd><kbd>⇧</kbd><kbd>F</kbd> | Filter by the value of the cell |
| <kbd>Return</kbd> | Change the cell |
| <kbd>⌘</kbd><kbd>Z</kbd> | Undo |
| <kbd>⌘</kbd><kbd>I</kbd> | Add a row |
| <kbd>Delete</kbd> | Delete the selected rows. It always asks first |
| <kbd>⌘</kbd><kbd>R</kbd> | Refresh |
| <kbd>⌘</kbd><kbd>T</kbd> | New SQL tab |
| <kbd>⌘</kbd><kbd>W</kbd> | Close the tab |
| <kbd>⌘</kbd><kbd>Return</kbd> | Run the statement at the cursor |
| <kbd>⌘</kbd><kbd>⇧</kbd><kbd>Return</kbd> | Run all statements |
| <kbd>⌘</kbd><kbd>⇧</kbd><kbd>I</kbd> | Import a `.sql` file |
| <kbd>⌘</kbd><kbd>⇧</kbd><kbd>E</kbd> | Export SQL or CSV |

Only on macOS: <kbd>⌘</kbd><kbd>⇧</kbd><kbd>Z</kbd> to redo, and <kbd>Space</kbd> to open JSON or a PHP serialized value as a tree.

### Good to know

- Connections are not encrypted, so use DBFriend only with MySQL on your own computer. It has not been tested with MariaDB.
- A table needs a primary key, or a unique key without NULL, before you can change or delete its rows. Without one, you can view and add rows.
- Import stops at the first error, and what ran before stays. Unpack `.gz` and `.zip` files first. CSV files can't be imported.
- Exported SQL has no triggers, procedures, functions or events.

To build DBFriend yourself, see [mac/](mac/README.md) and [win/](win/README.md).

## License

DBFriend is free software under the [GNU General Public License v3.0](LICENSE).
