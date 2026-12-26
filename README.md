# DBFriend

A small, fast MySQL manager for Mac, with a first version for Windows. Both are native apps of less than 1 MB, for MySQL on your own computer.

![A WordPress options table in DBFriend, with a PHP serialized value shown as JSON](docs/screenshot.webp)

**Download:** [DBFriend for Mac](https://github.com/rilwis/dbfriend/releases/latest/download/DBFriend.dmg) (Apple silicon, macOS 14 or later)

## Features

- Browse, search and filter tables as you type
- Edit cells in place, add and delete rows, undo
- Read JSON and PHP serialized values as a tree, which helps with WordPress
- Run SQL, import `.sql` files of any size, export SQL and CSV
- Update itself

## Install

You need macOS 14 or later on a Mac with Apple silicon.

1. Download [**DBFriend.dmg**](https://github.com/rilwis/dbfriend/releases/latest/download/DBFriend.dmg) and open it.
2. Drag **DBFriend** onto **Applications**, then open it from there.
3. DBFriend is not notarized by Apple, so macOS blocks it the first time. Click **Done**, go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to DBFriend. You only do this once.

### Updates

DBFriend keeps itself up to date. It checks GitHub for a new version when it starts and then once a day, downloads it in the background and checks its signature. The new version is installed when you quit, or after 30 minutes in the background with no database open. To update right away, choose **Update to…** in the DBFriend menu.

## Source code

| Folder | Contents |
|---|---|
| [mac/](mac/README.md) | The Mac app, in Swift and AppKit: how to use, build and release it |
| [win/](win/README.md) | The Windows app, in Rust and Win32. It has no release yet |
| `shared/tests/seed.sql` | Sample MySQL data for the tests |
| `shared/tests/cases/` | Input and expected results for filters, JSON and PHP serialized values. Every version must pass them |
| `shared/icon/` | Code that draws the icon |

## License

DBFriend is free software under the [GNU General Public License v3.0](LICENSE).
