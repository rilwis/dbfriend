import AppKit

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    static var quitting = false
    private let updater = Updater()
    private let updateItem = NSMenuItem(title: "", action: #selector(update), keyEquivalent: "")

    func applicationDidFinishLaunching(_ n: Notification) {
        UserDefaults.standard.register(defaults: ["NSDisabledDictationMenuItem": true, "NSDisabledCharacterPaletteMenuItem": true, "NSFullScreenMenuItemEverywhere": false])
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.mainMenu = menu()
        ConnectWindow.shared.showWindow(nil)
        if CommandLine.arguments.contains(Updater.backgroundFlag) { ConnectWindow.shared.window?.orderBack(nil) }
        if Profiles.all.isEmpty { ConnectWindow.shared.add() }
        #if UITEST
        UITest.start()
        #else
        updater.onError = { [weak self] in self?.updateFailed($0) }
        updater.start()
        #endif
    }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows v: Bool) -> Bool {
        if !v { ConnectWindow.shared.showWindow(nil) }
        return true
    }
    func applicationSupportsSecureRestorableState(_ a: NSApplication) -> Bool { true }

    /// Saves the cell being edited before quitting, and stays open if MySQL refuses it.
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        for w in MainWindow.all { w.commit() }
        Session.settle { ok in
            if !ok { self.updater.quitRefused() }
            let ok = ok && self.updater.finish()
            Self.quitting = ok
            if ok { for w in MainWindow.all { w.windowWillClose(Notification(name: NSWindow.willCloseNotification)) } }
            a.reply(toApplicationShouldTerminate: ok)
        }
        return .terminateLater
    }

    @objc func connections(_ sender: Any?) { ConnectWindow.shared.showWindow(nil) }

    /// macOS adds its own items (AutoFill, Dictation, Full Screen) to these menus. Only ours stay.
    private var own: Set<ObjectIdentifier> = []
    func menuNeedsUpdate(_ m: NSMenu) {
        for i in m.items where !own.contains(ObjectIdentifier(i)) { m.removeItem(i) }
        updateItem.isHidden = updater.available == nil
        updateItem.title = "\(updater.downloading ? "Downloading" : "Update to") \(updater.available?.tag_name ?? "")…"
    }

    func validateMenuItem(_ i: NSMenuItem) -> Bool { i != updateItem || !updater.downloading && !NSApp.windows.contains { $0.attachedSheet != nil } }

    private func updateFailed(_ error: Error) {
        let a = NSAlert()
        a.messageText = "Couldn't update DBFriend"
        a.informativeText = "\(error.localizedDescription)\n\nYou can download the new version and replace the app yourself."
        a.addButton(withTitle: "Open Download Page")
        a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(Updater.page) }
    }

    @objc private func update() {
        Task { @MainActor in
            do { try await updater.download() } catch { return updateFailed(error) }
            if MainWindow.all.isEmpty { return updater.install() }
            confirm(nil, "Update DBFriend now?", "It closes its windows and opens again. SQL in the query tabs will be lost. You can also just quit when you are done: the update goes in then.", "Update") { self.updater.install() }
        }
    }

    /// The standard panel, without the build number after the version. The copyright goes in the credits,
    /// the only text there that can hold a link: its second line is the website.
    @objc private func about() { NSApp.orderFrontStandardAboutPanel(options: [.version: "", .credits: Self.credits(), .init(rawValue: "Copyright"): ""]) }

    static func credits() -> NSAttributedString {
        let text = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String ?? "", center = NSMutableParagraphStyle()
        center.alignment = .center
        let s = NSMutableAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: center])
        if let line = text.firstIndex(of: "\n") {
            let site = text[text.index(after: line)...]
            s.addAttribute(.link, value: "https://\(site)", range: NSRange(site.startIndex..., in: text))
        }
        return s
    }

    private func menu() -> NSMenu {
        let bar = NSMenu()
        updateItem.target = self
        updateItem.isHidden = true
        @discardableResult func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title), top = NSMenuItem()
            for i in items { m.addItem(i); own.insert(ObjectIdentifier(i)) }
            m.delegate = self
            top.submenu = m
            bar.addItem(top)
            return m
        }
        func item(_ t: String, _ a: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, tag: Int = 0, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.tag = tag
            i.target = target
            return i
        }
        /// Works by its shortcut only.
        func hidden(_ t: String, _ a: Selector, _ key: String, _ mods: NSEvent.ModifierFlags = .command, tag: Int = 0) -> NSMenuItem {
            let i = item(t, a, key, mods, tag: tag)
            i.isHidden = true
            i.allowsKeyEquivalentWhenHidden = true
            return i
        }
        let sep = { NSMenuItem.separator() }
        add("DBFriend", [
            item("About DBFriend", #selector(about)), updateItem, sep(),
            item("Hide DBFriend", #selector(NSApplication.hide(_:)), "h"), sep(), item("Quit DBFriend", #selector(NSApplication.terminate(_:)), "q"),
        ])
        add("File", [
            item("Connections", #selector(connections(_:)), "n", target: self), item("New Query", #selector(MainWindow.newQuery(_:)), "t"), sep(),
            item("Import…", #selector(MainWindow.importSQL(_:)), "i", [.command, .shift]), item("Export…", #selector(MainWindow.exportCurrent(_:)), "e", [.command, .shift]), sep(),
            item("Close Tab", #selector(MainWindow.closeTab(_:)), "w"), item("Close Window", #selector(NSWindow.performClose(_:)), "w", [.command, .shift]),
        ])
        add("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), sep(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"), item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a"), sep(),
            item("Find…", #selector(MainWindow.find(_:)), "f", tag: NSTextFinder.Action.showFindInterface.rawValue), hidden("Add Filter Condition", #selector(TableTab.addCondition(_:)), "f", [.command, .option]), hidden("Filter by This Value", #selector(TableTab.filterByValue(_:)), "f", [.command, .shift]), hidden("Clear Filter", #selector(TableTab.clearFilter(_:)), "\u{8}", [.command, .option]), sep(),
            item("Add Row", #selector(TableTab.addRow(_:)), "i"), item("Delete Rows…", #selector(TableTab.deleteRows(_:)), "\u{8}"),
        ])
        add("Query", [
            item("Run Statement", #selector(QueryTab.runStatement(_:)), "\r"), item("Run All", #selector(QueryTab.runAll(_:)), "\r", [.command, .shift]), item("Stop", #selector(QueryTab.stop(_:)), "."),
        ])
        add("View", [
            item("Refresh", #selector(MainWindow.refresh(_:)), "r"), sep(),
            item("Toggle Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]), item("Toggle Details", #selector(MainWindow.toggleDetails(_:)), "i", [.command, .option]), item("View Value", #selector(MainWindow.toggleViewer(_:)), "y"),
            hidden("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            hidden("Next Tab", #selector(MainWindow.nextTab(_:)), "\t", [.control]), hidden("Previous Tab", #selector(MainWindow.previousTab(_:)), "\t", [.control, .shift]),
        ] + (1...9).map { hidden("Tab \($0)", #selector(MainWindow.selectTab(_:)), String($0), tag: $0) })
        return bar
    }
}

let delegate = App()
NSApplication.shared.delegate = delegate
NSApp.setActivationPolicy(.regular)
NSApp.run()
