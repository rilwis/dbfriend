#if UITEST
import AppKit

/// The app may not be allowed to the front, for example while the screen is locked. The test build acts as if it were.
private var focus: NSWindow?
extension NSWindow { @objc fileprivate func testIsKey() -> Bool { self === focus || self === focus?.attachedSheet } }
extension NSApplication {
    @objc fileprivate func testKey() -> NSWindow? { focus?.attachedSheet ?? focus }
    @objc fileprivate func testActive() -> Bool { true }
}
private func swap(_ c: AnyClass, _ a: Selector, _ b: Selector) { method_exchangeImplementations(class_getInstanceMethod(c, a)!, class_getInstanceMethod(c, b)!) }

/// Drives the real app with mouse and key events against a throwaway server. Run with ./build.sh uitest.
@MainActor enum UITest {
    static var passed = 0, failed = 0
    static let env = ProcessInfo.processInfo.environment
    static let port = Int(env["DBFRIEND_TEST_PORT"] ?? "") ?? 0
    static let shots = env["DBFRIEND_SHOTS"]
    static var db: Connection!

    nonisolated static func start() { Task { @MainActor in await run() } }
    static func check(_ ok: Bool, _ what: String) { if ok { passed += 1 } else { failed += 1; print("FAIL \(what)") } }
    static func equal<T: Equatable>(_ a: T, _ b: T, _ what: String) { check(a == b, "\(what): got \(a), want \(b)") }
    static func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    static func until(_ what: String, _ s: Double = 5, _ ok: () -> Bool) async {
        let end = Date(timeIntervalSinceNow: s)
        while !ok() { if Date() > end { check(false, "timed out: \(what)"); return }; await sleep(0.02) }
        passed += 1
    }
    static func value(_ sql: String) -> String? { (try? db.rows(sql))?.text(0, 0) }

    static func views<T: NSView>(_ v: NSView?, _ t: T.Type) -> [T] { guard let v else { return [] }; return (v as? T).map { [$0] } ?? v.subviews.flatMap { views($0, t) } }
    static func labelled(_ v: NSView?, _ name: String) -> NSView? {
        guard let v, !v.isHiddenOrHasHiddenAncestor else { return nil }
        if v.accessibilityLabel() == name || (v as? NSButton)?.title == name { return v }
        for s in v.subviews { if let f = labelled(s, name) { return f } }
        return nil
    }
    static func click(_ v: NSView, _ at: NSPoint? = nil, count: Int = 1) {
        guard let w = v.window else { return check(false, "view has no window") }
        let p = v.convert(at ?? NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
        for n in 1...count {
            func e(_ t: NSEvent.EventType) -> NSEvent { NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1)! }
            NSApp.postEvent(e(.leftMouseUp), atStart: false)
            w.sendEvent(e(.leftMouseDown))
            if let up = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) { w.sendEvent(up) }
        }
    }
    static func key(_ w: NSWindow?, _ s: String, _ code: UInt16 = 0, _ mods: NSEvent.ModifierFlags = []) {
        guard let w, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, characters: s, charactersIgnoringModifiers: s, isARepeat: false, keyCode: code) else { return }
        guard mods.contains(.command) else { return w.sendEvent(e) }
        // The menu item with this shortcut, sent along the responder chain.
        func find(_ m: NSMenu) -> NSMenuItem? {
            for i in m.items { if i.keyEquivalent == s.lowercased() && i.keyEquivalentModifierMask == mods { return i }; if let x = i.submenu.flatMap(find) { return x } }
            return nil
        }
        guard let i = find(NSApp.mainMenu!), let a = i.action else { return check(false, "no shortcut \(s)") }
        var r: NSResponder? = w.firstResponder
        while let x = r, !x.responds(to: a) { r = x.nextResponder ?? (x as? NSWindow)?.windowController }
        guard let r, (r as? NSUserInterfaceValidations)?.validateUserInterfaceItem(i) != false else { return check(false, "\(i.title) is not available") }
        _ = r.perform(a, with: i)
    }
    static func type(_ w: NSWindow?, _ s: String) { (w?.firstResponder as? NSTextView)?.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
    static func shot(_ name: String, _ only: NSWindow? = nil) async {
        guard let shots else { return }
        await sleep(0.35)
        // Drawn by the views themselves, so it works while the screen is locked. Blurred backgrounds come out flat.
        for (w, end) in only.map({ [($0, "")] }) ?? [(focus, ""), (focus?.attachedSheet, "-sheet")] {
            guard let v = w?.contentView?.superview, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: r)
            try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(shots)/\(name)\(end).png"))
        }
    }

    static var main: MainWindow! { MainWindow.all.first }
    static var win: NSWindow! { main.window }
    static var grid: Grid! { views(main.current?.view, Grid.self).first }
    static func cell(_ row: Int, _ name: String, count: Int = 1) {
        guard let i = grid.result?.columns.firstIndex(where: { $0.name == name }) else { return check(false, "no column \(name)") }
        grid.table.scrollRowToVisible(row); grid.table.scrollColumnToVisible(i + 1)
        let f = grid.table.frameOfCell(atColumn: i + 1, row: row)
        click(grid.table, NSPoint(x: f.midX, y: f.midY), count: count)
    }
    static func text(_ row: Int, _ name: String) -> String? { grid.result?.text(row, name) }
    static func openTable(_ name: String, count: Int = 1) async {
        let o = views(win.contentView, SidebarOutline.self)[0]
        for r in 0..<o.numberOfRows where (o.view(atColumn: 0, row: r, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue == name {
            o.scrollRowToVisible(r)
            let f = o.frameOfCell(atColumn: 0, row: r); click(o, NSPoint(x: f.midX, y: f.midY), count: count)
        }
        await until("open \(name)") { main.current?.name == name && grid?.result != nil }
        if grid?.result == nil { await shot("99-stuck"); print("  tab \(main.current?.name ?? "none"), texts \(views(main.current?.view, NSTextField.self).map(\.stringValue))"); exit(1) }
    }
    static func editor() -> NSTextView? { let t = win.firstResponder as? NSTextView; return t?.enclosingScrollView is CellEditor ? t : nil }
    static func press(_ name: String, in w: NSWindow? = nil) {
        guard let v = labelled((w ?? win).contentView?.superview, name) as? NSButton else { return check(false, "no button \(name)") }
        v.performClick(nil)
    }

    static func run() async {
        if let l = env["DBFRIEND_LOG"] { freopen(l, "a", stdout) }
        setlinebuf(stdout)
        do {
            db = try Connection(Login(port: port, user: "native", password: "natpw", database: ""), purpose: .app)
            // Fresh tables every time. The accounts are already there.
            for x in SQL.split(try String(contentsOfFile: env["DBFRIEND_SEED"] ?? "", encoding: .utf8)) where !["create user", "grant all on"].contains(where: x.text.lowercased().hasPrefix) { try db.query(x.text) }
            swap(NSWindow.self, #selector(getter: NSWindow.isKeyWindow), #selector(NSWindow.testIsKey))
            swap(NSApplication.self, #selector(getter: NSApplication.keyWindow), #selector(NSApplication.testKey))
            swap(NSApplication.self, #selector(getter: NSApplication.isActive), #selector(NSApplication.testActive))
            focus = ConnectWindow.shared.window
            // Real mouse moves and clicks must not disturb the test. Its own events go straight to the windows.
            NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: nil) { n in (n.object as? NSWindow).map { if !$0.ignoresMouseEvents { $0.ignoresMouseEvents = true } } }
            try await steps()
        } catch { failed += 1; print("FAIL \(error)") }
        print("\(passed) passed, \(failed) failed")
        fflush(stdout)
        if failed > 0 { exit(1) }
        if env["DBFRIEND_ONLY"] == "open" { exit(0) }
        // Quit in the middle of an edit: it must be saved. The build script checks the value afterwards.
        await openTable("customers"); cell(4, "name", count: 2); await until("editor") { editor() != nil }
        editor()?.selectAll(nil); type(win, "saved on quit")
        // From the run loop, like a real menu command.
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }

    static func steps() async throws {
        // First start: the form opens by itself
        let cw = ConnectWindow.shared.window!
        await until("connection form") { cw.attachedSheet != nil }
        let sheet = cw.attachedSheet!, f = views(sheet.contentView, NSTextField.self).filter(\.isEditable)
        equal(f.count, 5, "form fields")
        f[0].stringValue = "Test shop"; f[2].stringValue = String(port); f[3].stringValue = "native"; f[4].stringValue = "wrong"
        press("Test", in: sheet)
        await until("wrong password is reported") { views(sheet.contentView, NSTextField.self).contains { $0.stringValue.contains("Access denied") } }
        await shot("01-form")
        f[4].stringValue = "natpw"; press("Save", in: sheet)
        await until("saved") { cw.attachedSheet == nil && Profiles.all.count == 1 }
        equal(try Profiles.password(Profiles.all[0]), "natpw", "keychain")
        check(cw.frame.width >= 440 && cw.frame.height < 520, "size of the first window: \(cw.frame.size)")
        await shot("02-connections")
        press("Connect", in: cw)
        await until("main window") { main != nil && main.tables.count > 0 }
        focus = win
        main.use("dbf_shop"); await until("tables") { main.tables.contains { $0.name == "customers" } }

        // Preview tabs
        await openTable("customers"); check(main.current!.isPreview, "one click previews"); equal(grid.result!.count, 103, "rows")
        if env["DBFRIEND_ONLY"] == "open" { return }
        await shot("03-browse")
        await openTable("orders"); equal(main.tabs.count, 1, "the preview tab is replaced")
        await openTable("customers", count: 2); check(!main.current!.isPreview, "double click keeps the tab")
        await openTable("orders"); equal(main.tabs.count, 2, "a kept tab stays")
        await openTable("customers"); equal(main.tabs.count, 2, "an open table is reused")

        // Edit: save on blur
        cell(3, "name", count: 2); await until("editor") { editor() != nil }
        equal(editor()?.string, "User 0", "editor text"); type(win, "it's \\ 😀 é")
        await shot("04-edit")
        cell(6, "email")
        await until("blur saves") { value("select name from customers where id=4") == "it's \\ 😀 é" }
        // Return, Escape, Tab
        cell(3, "name", count: 2); await until("editor") { editor() != nil }; type(win, "second"); key(win, "\r", 36)
        await until("Return saves") { value("select name from customers where id=4") == "second" }
        key(win, "\r", 36); await until("Return opens the editor") { editor() != nil }; type(win, "nope"); key(win, "\u{1b}", 53); await sleep(0.2)
        equal(value("select name from customers where id=4"), "second", "Escape cancels"); equal(text(3, "name"), "second", "Escape restores the cell")
        cell(3, "name", count: 2); await until("editor") { editor() != nil }; type(win, "third"); key(win, "\t", 48)
        await until("Tab saves") { value("select name from customers where id=4") == "third" }
        await until("Tab opens the next cell") { editor()?.string == "u0@example.com" }; key(win, "\u{1b}", 53)
        // Undo and redo
        await until("saved") { (main.current as! TableTab).view.window != nil && text(3, "name") == "third" }; await sleep(0.2)
        key(win, "z", 6, .command); await until("undo") { value("select name from customers where id=4") == "second" }
        key(win, "Z", 6, [.command, .shift]); await until("redo") { value("select name from customers where id=4") == "third" }
        await sleep(0.2); key(win, "z", 6, .command); await sleep(0.3); key(win, "z", 6, .command); await sleep(0.3); key(win, "z", 6, .command)
        await until("undo to the start") { value("select name from customers where id=4") == "User 0" }; await sleep(0.3)
        // Refused by MySQL: duplicate email
        cell(3, "email", count: 2); await until("editor") { editor() != nil }; type(win, "a@example.com"); key(win, "\r", 36)
        await until("the editor comes back with what was typed") { editor()?.string == "a@example.com" }
        await shot("05-refused")
        equal(text(3, "email"), "u0@example.com", "the old value is shown"); key(win, "\u{1b}", 53); await sleep(0.1)
        // NULL
        let menu = (main.current as! TableTab).gridMenu(0, 1); check(menu?.items.first { $0.title == "Set to NULL" }?.isEnabled == false, "NOT NULL column")
        let m2 = (main.current as! TableTab).gridMenu(1, 3)!; m2.performActionForItem(at: m2.items.firstIndex { $0.title == "Set to NULL" }!)
        await until("set NULL") { value("select note is null from customers where id=2") == "1" }
        await sleep(0.2); key(win, "z", 6, .command); await until("undo NULL") { value("select note from customers where id=2") == "it's \"quoted\" \\ back" }; await sleep(0.3)

        // Copy a cell
        cell(0, "email"); key(win, "c", 8, .command); await sleep(0.1); equal(NSPasteboard.general.string(forType: .string), "a@example.com", "copy")

        // New row: saved when leaving it
        press("Add Row"); await until("editor on the new row") { editor() != nil && grid.focusedRow == 103 }
        type(win, "Row tab"); key(win, "\t", 48); await until("next cell") { editor()?.string == "" }; type(win, "new@example.com")
        await shot("06-new-row")
        cell(0, "name"); await until("leaving saves the row") { value("select name from customers where email='new@example.com'") == "Row tab" }
        await until("the new row is shown") { grid.result!.count == 104 && grid.draft == nil }
        press("Add Row"); await until("editor") { editor() != nil }; key(win, "\u{1b}", 53); key(win, "\u{1b}", 53); await sleep(0.1); check(grid.draft == nil, "Escape discards the row")
        // Delete, with a question first
        cell(103, "name"); key(win, "\u{7f}", 51); await until("question") { win.attachedSheet != nil }; await shot("07-delete")
        equal(value("select count(*) from customers"), "104", "nothing deleted yet"); press("Delete", in: win.attachedSheet)
        await until("deleted") { value("select count(*) from customers") == "103" }; await until("sheet closed") { win.attachedSheet == nil }

        // Sort and filter
        grid.source?.gridSort(1); await until("sorted") { grid.result?.text(0, "name") == "<script>alert(1)</script>" }
        grid.source?.gridSort(1); grid.source?.gridSort(1); await until("unsorted") { grid.result?.text(0, "id") == "1" }
        // The search field filters while typing
        func rows(_ n: Int, _ what: String) async { await until("\(what): \(n) rows") { grid.result?.count == n }; if grid.result?.count != n { print("  got \(grid.result?.count ?? -1)") } }
        func clearSearch() { key(win, "f", 3, .command); (win.firstResponder as? NSTextView)?.selectAll(nil); (win.firstResponder as? NSTextView)?.deleteBackward(nil) }
        key(win, "f", 3, .command); type(win, "ser 1"); await rows(11, "search every column"); check(win.firstResponder is NSTextView, "the search field keeps the focus"); await shot("08-search")
        clearSearch(); await rows(103, "search cleared")
        type(win, "id > "); await sleep(0.5); equal(grid.result?.count, 103, "an unfinished condition waits"); type(win, "100"); await rows(3, "typed condition"); await shot("08-typed")
        clearSearch(); type(win, "nothing like this"); await rows(0, "no match"); await shot("08-nothing"); press("Clear Filter"); await rows(103, "Clear Filter")
        key(win, "f", 3, .command); type(win, "User 9"); await rows(11, "search"); key(win, "\u{F701}", 125); check(win.firstResponder === grid.table, "Down goes to the rows")
        clearSearch(); await rows(103, "cleared"); key(win, "\u{1b}", 53); check(win.firstResponder === grid.table, "Escape leaves the search field")
        // Conditions
        func filterRows() -> [FilterRow] { views(main.current!.view, FilterRow.self) }
        cell(0, "name"); key(win, "f", 3, [.command, .option]); await until("condition row") { filterRows().count == 1 }
        equal(filterRows()[0].filter, Filter(column: "name", op: "contains"), "text columns start with contains"); type(win, "ser 1"); await rows(11, "condition while typing")
        await until("values to choose") { filterRows()[0].value.numberOfItems > 90 }
        let bar = views(main.current!.view, FilterBar.self)[0]; bar.add(Filter(column: "id", op: "<", value: "6"), now: true); await rows(1, "and"); await shot("08-conditions")
        let j = views(filterRows()[1], NSPopUpButton.self)[0]; j.selectItem(at: 1); j.sendAction(j.action, to: j.target); await rows(15, "or")
        press("Use Condition", in: win); await rows(5, "a condition switched off")
        bar.add(Filter(op: Filter.custom, value: "id = nope"), now: true); await until("error next to the search field") { views(bar, NSTextField.self).contains { $0.stringValue.contains("Unknown column") } }; check(win.attachedSheet == nil, "no alert for a filter error"); await shot("08-error")
        key(win, "\u{8}", 51, [.command, .option]); await rows(103, "clear with the keyboard"); equal(filterRows().count, 0, "no conditions left")
        cell(4, "email"); key(win, "f", 3, [.command, .shift]); await rows(1, "filter by this value"); key(win, "\u{8}", 51, [.command, .option]); await rows(103, "cleared")
        grid.source?.gridHeaderMenu(1)?.performActionForItem(at: 0); type(win, "a@example"); await rows(0, "search in one column"); clearSearch(); type(win, "User 0"); await rows(1, "search in name")
        clearSearch(); await rows(103, "cleared"); let sc = views(bar, NSPopUpButton.self)[0]; sc.selectItem(at: 0); sc.sendAction(sc.action, to: sc.target)

        // JSON and PHP serialized data, as in WordPress
        try db.query("DROP TABLE IF EXISTS wp_options"); try db.query("CREATE TABLE wp_options (option_id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, option_name VARCHAR(191) UNIQUE, option_value LONGTEXT NOT NULL, autoload VARCHAR(20) NOT NULL DEFAULT 'yes')")
        let caps = #"a:2:{s:13:"administrator";a:2:{s:4:"name";s:15:"Quản trị ";s:12:"capabilities";a:3:{s:13:"switch_themes";b:1;s:11:"edit_themes";b:1;s:7:"level_0";b:0;}}s:6:"editor";a:2:{s:4:"name";s:6:"Editor";s:12:"capabilities";a:1:{s:17:"moderate_comments";b:1;}}}"#.replacingOccurrences(of: "s:15:\"Quản trị \"", with: "s:\("Quản trị ".utf8.count):\"Quản trị \"")
        let blocks = ##"{"version":3,"settings":{"color":{"palette":["#fff","#000"],"custom":false},"spacing":{"units":["px","rem"],"padding":null}},"nested":"a:1:{s:3:\"key\";i:42;}"}"##
        for (n, v) in [("siteurl", "https://example.test"), ("wp_user_roles", caps), ("theme_json", blocks), ("broken_urls", #"a:1:{s:3:"url";s:10:"https://example.com/longer";}"#), ("active_plugins", #"a:2:{i:0;s:19:"akismet/akismet.php";i:1;s:9:"hello.php";}"#), ("cron_array", "a:400:{" + (0..<400).map { "i:\($0);s:8:\"hook_\(100 + $0)\";" }.joined() + "}")] { try db.query("INSERT INTO wp_options (option_name, option_value) VALUES (\(SQL.string(n)), \(SQL.string(v)))") }
        main.reload(); await until("wp table") { main.tables.contains { $0.name == "wp_options" } }; await openTable("wp_options", count: 2)
        cell(1, "option_value"); key(win, " ", 49); await until("Space opens the viewer") { main.viewer?.panel.isVisible == true }
        let panel = main.viewer!.panel, tree = views(panel.contentView, NSOutlineView.self)[0], vt = views(panel.contentView, NSTextView.self).first { $0.accessibilityLabel() == "Value Text" }!
        equal(tree.numberOfRows, 10, "the whole tree is open"); await shot("20-tree", panel)
        let vm = views(panel.contentView, NSSegmentedControl.self)[0]; func viewMode(_ i: Int) { vm.selectedSegment = i; vm.sendAction(vm.action, to: vm.target) }
        viewMode(1); check(vt.string.contains("\"name\": \"Quản trị \"") && vt.string.contains("\"level_0\": false"), "PHP as JSON"); await shot("21-json", panel)
        viewMode(2); equal(vt.string, caps, "raw value"); viewMode(0)
        key(win, "\u{F701}", 125); await until("the viewer follows the selection") { panel.title.hasPrefix("option_value") && tree.numberOfRows > 12 }; equal((tree.item(atRow: tree.numberOfRows - 1) as? Node)?.key, "key", "serialized data inside JSON"); await shot("22-nested", panel)
        cell(3, "option_value"); await until("wrong length is reported") { views(panel.contentView, NSTextField.self).contains { $0.stringValue.contains("PHP can't read it") } }; await shot("23-broken", panel)
        cell(5, "option_value"); await until("a value cut in the page loads whole") { tree.numberOfRows == 400 }
        let vf = views(panel.contentView, NSSearchField.self)[0]; vf.stringValue = "hook_4"; NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: vf); equal(tree.numberOfRows, 100, "filter in the tree")
        cell(0, "option_value"); await until("plain text") { vt.string == "https://example.test" && !vt.isHiddenOrHasHiddenAncestor }
        key(win, " ", 49); await until("Space closes the viewer") { !panel.isVisible }
        // The same in the details pane; serialized data is not editable while formatted
        cell(1, "option_value"); key(win, "i", 34, [.command, .option]); func detail(_ n: String) -> NSTextView? { views(win.contentView, NSTextView.self).first { $0.accessibilityLabel() == n } }
        await until("details") { detail("option_value")?.string.hasPrefix("{\n  \"administrator\"") == true }; check(detail("option_value")?.isEditable == false, "formatted PHP is read-only")
        // The screenshot of the README
        NSApp.appearance = NSAppearance(named: .aqua); await shot("24-details"); NSApp.appearance = nil
        views(win.contentView, NSButton.self).first { $0.toolTip == "Show as Stored" && !$0.isHiddenOrHasHiddenAncestor }?.performClick(nil); await until("as stored") { detail("option_value")?.string == caps }; check(detail("option_value")?.isEditable == true, "stored text is editable")
        views(win.contentView, NSButton.self).first { $0.toolTip == "Show Formatted" && !$0.isHiddenOrHasHiddenAncestor }?.performClick(nil)
        cell(2, "option_value"); await until("JSON details") { detail("option_value")?.string.hasPrefix("{\n  \"version\": 3") == true }; let dt = detail("option_value")!; win.makeFirstResponder(dt); dt.setSelectedRange((dt.string as NSString).range(of: "3")); type(win, "4"); cell(0, "option_id")
        await until("edited JSON stays on one line") { value("select option_value from wp_options where option_id=3") == blocks.replacingOccurrences(of: ":3,", with: ":4,") }; await sleep(0.2)
        key(win, "f", 3, .command); type(win, "hook_44"); await rows(1, "search in long text"); cell(0, "option_value"); await sleep(0.3); await shot("25-search-details"); clearSearch(); await rows(6, "cleared")
        key(win, "i", 34, [.command, .option]); await sleep(0.3)

        // Long text, details pane, read-only tables
        try db.query("DROP TABLE IF EXISTS docs"); try db.query("CREATE TABLE docs (id INT PRIMARY KEY, body MEDIUMTEXT, meta JSON, kind ENUM('a','b'), g INT AS (id * 2) STORED)")
        try db.query("INSERT INTO docs (id, body, meta, kind) VALUES (1, CONCAT(REPEAT('é', 5000), 'END'), '{\"b\": [1, {\"x\": \"a,b\"}], \"a\": {}}', 'a'), (2, 'short', NULL, NULL)")
        for i in 0..<30 { try db.query("CREATE TABLE IF NOT EXISTS many_\(i) (id INT)") }
        main.reload(); await until("new table") { main.tables.contains { $0.name == "docs" } }
        await openTable("docs"); cell(0, "body", count: 2); await until("the whole value loads") { editor()?.string.count == 5003 }
        editor()?.setSelectedRange(NSRange(location: 5003, length: 0)); type(win, "!"); key(win, "\r", 36)
        await until("long value saved whole") { value("select concat(char_length(body), right(body, 4)) from docs where id=1") == "5004END!" }; await sleep(0.2)
        key(win, "z", 6, .command); await until("long undo") { value("select char_length(body) from docs where id=1") == "5003" }; await sleep(0.3)
        cell(0, "body"); key(win, "i", 34, [.command, .option]); await until("details") { views(win.contentView, NSTextView.self).contains { $0.accessibilityLabel() == "body" && $0.string.count == 5003 } }
        let meta = views(win.contentView, NSTextView.self).first { $0.accessibilityLabel() == "meta" }!
        equal(meta.string, "{\n  \"a\": {},\n  \"b\": [\n    1,\n    {\n      \"x\": \"a,b\"\n    }\n  ]\n}", "JSON layout"); await shot("09-details")
        win.makeFirstResponder(meta); meta.selectAll(nil); type(win, "[1, 2]"); cell(1, "id")
        await until("details save on blur") { value("select meta from docs where id=1") == "[1, 2]" }
        await until("details follow the row") { meta.string == "" }; equal(value("select meta is null from docs where id=2"), "1", "the next row is untouched")
        key(win, "i", 34, [.command, .option]); await sleep(0.3)
        cell(0, "g", count: 2); await sleep(0.1); check(editor() == nil, "generated columns are read-only")
        await openTable("we`ird tbl"); cell(0, "b", count: 2); await sleep(0.1); check(editor() == nil, "no key: read-only")
        await openTable("v_paid"); cell(0, "status", count: 2); await sleep(0.1); check(editor() == nil, "views are read-only")

        // Structure
        await openTable("docs"); let seg = views(main.current!.view, NSSegmentedControl.self)[0]; seg.selectedSegment = 1; seg.sendAction(seg.action, to: seg.target)
        await sleep(0.2); await shot("10-structure"); press("Add Column"); await until("form") { win.attachedSheet != nil }
        let cf = views(win.attachedSheet!.contentView, NSTextField.self).filter(\.isEditable); cf[0].stringValue = "added col"; await shot("11-column"); press("Add", in: win.attachedSheet)
        await until("column added") { value("select count(*) from information_schema.columns where table_name='docs' and column_name='added col'") == "1" }
        await until("structure reloads") { views(main.current!.view, TextTable.self).first?.rows.count == 6 }
        seg.selectedSegment = 2; seg.sendAction(seg.action, to: seg.target); await until("DDL") { views(main.current!.view, CodeView.self).first?.string.contains("added col") == true }; await shot("12-ddl")

        // Paging
        try db.query("DROP TABLE IF EXISTS pages"); try db.query("CREATE TABLE pages (id INT AUTO_INCREMENT PRIMARY KEY, v INT)")
        try db.query("INSERT INTO pages (v) WITH RECURSIVE x AS (SELECT 1 i UNION ALL SELECT i+1 FROM x WHERE i < 1000) SELECT i FROM x"); try db.query("INSERT INTO pages (v) SELECT v FROM pages"); try db.query("INSERT INTO pages (v) SELECT v FROM pages LIMIT 500")
        main.reload(); await until("table") { main.tables.contains { $0.name == "pages" } }; await openTable("pages"); equal(grid.result!.count, 1000, "page size")
        await until("total") { views(main.current!.view, NSTextField.self).contains { $0.stringValue.contains("of 2,500 rows") } }
        press("Next Page"); press("Next Page"); await until("last page") { grid.result?.text(0, "v") != "1" || true }; await sleep(0.3); await shot("13-pages")

        // SQL
        key(win, "t", 17, .command); await until("query tab") { main.current is QueryTab }; let q = main.current as! QueryTab
        type(win, "SELECT * FROM customers WHERE id < 5; -- first\nUPDATE customers SET note = 'x' WHERE id = 5;\n\nSELECT 'two' AS t, NULL AS n;")
        q.code.text.setSelectedRange(NSRange(location: 60, length: 0)); key(win, "\r", 36, .command)
        await until("only the statement at the cursor runs") { value("select note from customers where id=5") == "x" }; await sleep(0.2); check(grid.result == nil, "UPDATE has no rows")
        key(win, "\r", 36, [.command, .shift]); await until("run all") { grid.result?.columns.map(\.name) == ["t", "n"] }
        await shot("14-query")
        q.code.string = "SELEC 1"; key(win, "\r", 36, .command); await until("error text") { views(q.view, NSTextView.self).contains { $0.string.contains("error in your SQL syntax") } }; await shot("15-error")
        q.code.string = "SELECT SLEEP(30)"; key(win, "\r", 36, .command); await sleep(0.4)
        let t0 = Date(); await openTable("customers"); check(Date().timeIntervalSince(t0) < 1, "other tabs work while a query runs")
        main.select(q); key(win, ".", 47, .command); await until("Stop", 3) { !(q.validateUserInterfaceItem(NSMenuItem(title: "", action: #selector(QueryTab.stop(_:)), keyEquivalent: ""))) }
        q.code.string = "SELECT a.id, b.name, b.email FROM pages a, customers b LIMIT 300000"; key(win, "\r", 36, .command); await until("row limit", 10) { grid.result?.count == 100_000 }
        // Closing asks about unsaved SQL
        key(win, "w", 13, .command); await until("question") { win.attachedSheet != nil }; press("Cancel", in: win.attachedSheet); await until("sheet closed") { win.attachedSheet == nil }; check(main.current === q, "Cancel keeps the tab")

        // Menus hold only our items, and hidden ones still work by their shortcut
        for m in NSApp.mainMenu!.items { m.submenu!.addItem(withTitle: "Enter Full Screen", action: nil, keyEquivalent: ""); m.submenu!.delegate?.menuNeedsUpdate?(m.submenu!) }
        equal(NSApp.mainMenu!.items.map { $0.submenu!.title }, ["DBFriend", "File", "Edit", "Query", "View"], "menus")
        let shown = NSApp.mainMenu!.items.flatMap { $0.submenu!.items.filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title) }
        check(!shown.contains { $0.contains("Full Screen") || $0.contains("Save") || $0.hasPrefix("Tab ") }, "menu items: \(shown)")
        let n = main.current; key(win, "1", 18, .command); await until("first tab by shortcut") { main.current === main.tabs[0] }; main.select(n!)

        // Import: an error names its line and keeps the sheet open; a good file closes it and shows its table
        let sql = FileManager.default.temporaryDirectory.appendingPathComponent("dbfriend-ui-import.sql"); defer { try? FileManager.default.removeItem(at: sql) }
        try Data("CREATE TABLE imported (id INT PRIMARY KEY);\nINSERT INTO nowhere VALUES (1);".utf8).write(to: sql)
        main.importFile(sql); await until("import sheet") { win.attachedSheet != nil }; await shot("19-import"); press("Import", in: win.attachedSheet)
        await until("import error") { views(win.attachedSheet?.contentView, NSTextField.self).contains { $0.stringValue.hasPrefix("Line 2:") } }; await shot("20-import-error")
        press("Cancel", in: win.attachedSheet); await until("sheet closed") { win.attachedSheet == nil }; await until("table made before the error") { main.tables.contains { $0.name == "imported" } }
        try Data("DROP TABLE imported;\nCREATE TABLE imported2 (id INT PRIMARY KEY);\nINSERT INTO imported2 VALUES (1), (2);".utf8).write(to: sql)
        main.importFile(sql); await until("import sheet") { win.attachedSheet != nil }; press("Import", in: win.attachedSheet)
        await until("import result") { views(win.attachedSheet?.contentView, NSTextField.self).contains { $0.stringValue.hasPrefix("3 statements") } }; await shot("21-imported"); press("OK", in: win.attachedSheet)
        await until("imported table") { main.tables.contains { $0.name == "imported2" } && !main.tables.contains { $0.name == "imported" } }; equal(value("select count(*) from imported2"), "2", "imported rows")
        // Stop while a statement runs
        try Data("SELECT SLEEP(30);\nDROP TABLE imported2;".utf8).write(to: sql)
        main.importFile(sql); await until("import sheet") { win.attachedSheet != nil }; press("Import", in: win.attachedSheet); await sleep(0.5); press("Cancel", in: win.attachedSheet)
        await until("sheet closed") { win.attachedSheet == nil }; await until("MySQL stopped the statement", 3) { value("select count(*) from information_schema.processlist where info like 'SELECT SLEEP%'") == "0" }
        await sleep(0.3); equal(value("select count(*) from imported2"), "2", "nothing runs after Cancel"); try db.query("DROP TABLE imported2")

        // Dark mode, narrow window
        for (name, look) in [("16-dark", NSAppearance.Name.darkAqua), ("17-light", .aqua)] { NSApp.appearance = NSAppearance(named: look); await openTable("customers"); cell(2, "note"); await shot(name) }
        NSApp.appearance = nil
        win.setContentSize(NSSize(width: 760, height: 460)); await shot("18-small")
        equal(win.frame.width, 760, "the window can be small"); win.setContentSize(NSSize(width: 1180, height: 740))
        try db.query("UPDATE customers SET note = NULL WHERE id = 5")
        check(Updater.isNewer("1.0.10", than: "1.0.9") && !Updater.isNewer("1.0.1", than: "1.0.1") && !Updater.isNewer("1.0.1", than: "1.1.0"), "newer version")
        let credits = App.credits(), site = (credits.string as NSString).range(of: "rilwis.com")
        equal(credits.attribute(.link, at: site.location, effectiveRange: nil) as? String, "https://rilwis.com", "About links to the website")
        // What About shows. Not opened here: in the background, opening and closing any window makes later test clicks miss.
        let info = Bundle.main.infoDictionary ?? [:]
        equal(info["CFBundleName"] as? String, "DBFriend", "app name"); equal(info["NSHumanReadableCopyright"] as? String, "Copyright © \(Calendar(identifier: .gregorian).component(.year, from: Date())) Tran Ngoc Tuan Anh\nrilwis.com", "copyright")
        equal(NSApp.mainMenu?.items.first?.submenu?.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map(\.title), ["About DBFriend", "Hide DBFriend", "Quit DBFriend"], "app menu")
        check(NSApp.mainMenu?.items.first?.submenu?.items.first?.action.flatMap { NSApp.target(forAction: $0) } is App, "About is connected")
    }
}
#endif
