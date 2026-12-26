# DBFriend for Mac

Written in Swift and AppKit, with no third-party libraries. It needs macOS 14 or later.

## Use

| To | Do this |
|---|---|
| Look at a table | Click it in the sidebar |
| Keep the table in its own tab | Double-click it |
| Edit a cell | Double-click it, or press `Return` |
| Save the cell | Click elsewhere, or press `Return` or `Tab` |
| Cancel the edit | `Esc` |
| Add a line break in a cell | `Option+Return` |
| Undo, redo | `Cmd+Z`, `Cmd+Shift+Z` |
| Add a row | `Cmd+I`. The row is saved when you leave it |
| Delete rows | `Delete`. It always asks first |
| Set NULL | Right-click the cell |
| View JSON or PHP serialized data | `Space`, or click `{ }` in the cell |
| Search and filter | `Cmd+F` (see below) |
| Show the details on the right | `Cmd+Option+I` |
| Open a new SQL tab | `Cmd+T` |
| Run the statement at the cursor, run all | `Cmd+Return`, `Cmd+Shift+Return` |
| Stop | `Cmd+.` |
| Import a `.sql` file | `Cmd+Shift+I`, or right-click the empty part of the sidebar |
| Export SQL or CSV | `Cmd+Shift+E`, or right-click a table |

### Search and filter

The search field is always above the rows and filters as you type. In tables of about 300,000 rows or more, it waits for `Return`.

- Type any text to search every column. Choose a column on the left to search only that one.
- Type a condition: `post_id = 5`, `ID > 100`, `status != draft`, `meta_key: price` (contains), `post_id in 1,2,3`, `ID between 1 and 9`, `note is null`.
- `Cmd+Option+F` adds a condition row. Join rows with and/or, and turn each one on or off. **Custom SQL** takes a condition you write yourself.
- `Cmd+Shift+F` filters by the value of the selected cell. Right-click a cell or a column name for more.
- `Esc` clears the field, and again goes back to the rows. The down arrow goes to the rows. `Cmd+Option+Delete` removes every condition.
- The magnifying glass keeps the recent searches of each table.

### Import SQL files

Import runs the file straight from the disk without showing it, so its size doesn't matter: an 831 MB file needs about 110 MB of memory.

- The file runs in the database you choose. If the file has `USE` or names another database, MySQL follows the file.
- It stops at the first error and shows the line number. What ran before stays, as with the `mysql` command. The same goes for Cancel.
- Unpack `.gz` and `.zip` files first.

### View JSON and PHP serialized data

`Space` opens a window that shows the value as a tree, as JSON or as it is stored. It follows the selected cell. Right-click the tree to copy a value or a path like `['a'][0]`.

If a length inside serialized data is wrong, often after a search and replace in the database, the window tells you that PHP can't read it. Serialized data can be edited only as it is stored.

### Limits

- Connections are not encrypted (no TLS or SSH), so use it only with MySQL on this Mac.
- In a table with no primary key, and no unique key on NOT NULL columns, you can view and add rows but not change them.
- An SQL tab shows at most 100,000 rows per statement.
- Exported SQL has no triggers, procedures, functions or events.
- CSV files can't be imported.
- A statement in an imported file can't be larger than MySQL's `max_allowed_packet`.
- It hasn't been tested with MariaDB.

## Build

You need the Command Line Tools, not Xcode.

```bash
./build.sh
```

This makes `../dist/DBFriend.app`.

The first build makes a self-signed certificate in `../.signing`, which stays out of git. **Keep a private copy of that folder.** Without it, installed apps refuse every later update.

- `Sources/Core`: the MySQL protocol, results, table structure, import and export.
- `Sources/App`: the interface and the updater.
- `Resources`: the icon, `Info.plist` and the layout of the DMG window.

## Test

The tests need a **throwaway** MySQL server. They create accounts, delete the databases `dbf_shop`, `dbf_tmp` and `dbf_copy`, and change some server settings. Load `../shared/tests/seed.sql` as root, then:

```bash
DBFRIEND_TEST_PORT=33999 ./build.sh test
```

```bash
DBFRIEND_TEST_PORT=33999 ./build.sh uitest
```

The second one runs a separate copy in the background, and clicks and types in it.

## Release

1. In `Resources/Info.plist`, raise `CFBundleShortVersionString` and add 1 to `CFBundleVersion`.
2. Run the tests, commit and push.
3. Build the app and the DMG:

   ```bash
   ./build.sh dmg
   ```

4. Write the notes in a file: what changed and how to install.
5. Publish. The tag must be the version, without a `v`:

   ```bash
   gh release create 1.0.1 .build/DBFriend.dmg --title "DBFriend 1.0.1" --notes-file notes.md
   ```

The app updates itself from the DMG. The repository must stay public, or the app can't see new versions.
