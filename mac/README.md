<h1><img src="../docs/icon.webp" width="40" align="top" alt=""> DBFriend for Mac</h1>

Written in Swift and AppKit, with no third-party libraries. It needs macOS 14 or later.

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

4. Download `DBFriend.exe` from the GitHub Actions run of that commit into `.build`, then sign it:

   ```bash
   ../win/sign.sh 1.1.1 .build/DBFriend.exe
   ```

5. Write the notes in a file: what changed and how to install.
6. Publish both files. The tag must be the version, without a `v`:

   ```bash
   gh release create 1.1.1 .build/DBFriend.dmg .build/DBFriend.exe --title "DBFriend 1.1.1" --notes-file notes.md
   ```

Both apps update themselves from these files, so every release needs both. The repository must stay public, or the apps can't see new versions.
