import AppKit

final class App: NSObject, NSApplicationDelegate {
    static var quitting = false

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.mainMenu = menu()
        ConnectWindow.shared.showWindow(nil)
        if Profiles.all.isEmpty { ConnectWindow.shared.add() }
        #if UITEST
        UITest.start()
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
            Self.quitting = ok
            if ok { for w in MainWindow.all { w.windowWillClose(Notification(name: NSWindow.willCloseNotification)) } }
            a.reply(toApplicationShouldTerminate: ok)
        }
        return .terminateLater
    }

    @objc func connections(_ sender: Any?) { ConnectWindow.shared.showWindow(nil) }

    private func menu() -> NSMenu {
        let bar = NSMenu()
        @discardableResult func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title), top = NSMenuItem()
            for i in items { m.addItem(i) }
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
        let sep = { NSMenuItem.separator() }
        add("dbfriend", [
            item("About dbfriend", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), sep(),
            item("Hide dbfriend", #selector(NSApplication.hide(_:)), "h"), item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))), sep(), item("Quit dbfriend", #selector(NSApplication.terminate(_:)), "q"),
        ])
        add("File", [
            item("Connections", #selector(connections(_:)), "n", target: self), item("New Query", #selector(MainWindow.newQuery(_:)), "t"), sep(),
            item("Open SQL File…", #selector(MainWindow.openDocument(_:)), "o"), item("Save SQL File", #selector(QueryTab.saveDocument(_:)), "s"), item("Export…", #selector(MainWindow.exportCurrent(_:)), "e", [.command, .shift]), sep(),
            item("Close Tab", #selector(MainWindow.closeTab(_:)), "w"), item("Close Window", #selector(NSWindow.performClose(_:)), "w", [.command, .shift]),
        ])
        add("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), sep(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"), item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a"), sep(),
            item("Find…", #selector(MainWindow.find(_:)), "f", tag: NSTextFinder.Action.showFindInterface.rawValue), item("Add Filter Condition", #selector(TableTab.addCondition(_:)), "f", [.command, .option]), item("Filter by This Value", #selector(TableTab.filterByValue(_:)), "f", [.command, .shift]), item("Clear Filter", #selector(TableTab.clearFilter(_:)), "\u{8}", [.command, .option]), sep(),
            item("Add Row", #selector(TableTab.addRow(_:)), "i"), item("Delete Rows…", #selector(TableTab.deleteRows(_:)), "\u{8}"),
        ])
        add("Query", [
            item("Run Statement", #selector(QueryTab.runStatement(_:)), "\r"), item("Run All", #selector(QueryTab.runAll(_:)), "\r", [.command, .shift]), item("Stop", #selector(QueryTab.stop(_:)), "."),
        ])
        add("View", [
            item("Refresh", #selector(MainWindow.refresh(_:)), "r"), sep(),
            item("Toggle Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]), item("Toggle Details", #selector(MainWindow.toggleDetails(_:)), "i", [.command, .option]), item("View Value", #selector(MainWindow.toggleViewer(_:)), "y"),
        ])
        let w = add("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), item("Zoom", #selector(NSWindow.performZoom(_:))), sep(),
            item("Next Tab", #selector(MainWindow.nextTab(_:)), "\t", [.control]), item("Previous Tab", #selector(MainWindow.previousTab(_:)), "\t", [.control, .shift]),
        ] + (1...9).map { item("Tab \($0)", #selector(MainWindow.selectTab(_:)), String($0), tag: $0) })
        NSApp.windowsMenu = w
        return bar
    }
}

let delegate = App()
NSApplication.shared.delegate = delegate
NSApp.setActivationPolicy(.regular)
NSApp.run()
