import AppKit

struct DetailField {
    var name: String
    var type: String
    var value: String?
    var editable: Bool
}

/// One tab of a connection window.
class Tab: NSViewController, NSUserInterfaceValidations {
    unowned let main: MainWindow
    var name: String { didSet { main.tabsChanged() } }
    var symbol: String { "doc" }
    /// The next table the user clicks replaces a preview tab.
    var isPreview = false { didSet { main.tabsChanged() } }

    init(_ main: MainWindow, name: String) {
        self.main = main
        self.name = name
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Saves unfinished edits.
    func commit() {}
    func refresh() {}
    func focusContent() {}
    /// Called once, when the tab goes away.
    func close() {}
    /// The question to ask before closing, if any.
    var closeWarning: String? { nil }

    // For the details pane
    func loadDetails(_ done: @escaping ([DetailField]?) -> Void) { done(nil) }
    /// The whole value of the focused cell, for the viewer.
    func loadValue(_ done: @escaping (CellValue?) -> Void) { done(nil) }
    /// The search term to point out in a column.
    func mark(_ column: String) -> String? { nil }
    func saveDetail(_ index: Int, _ value: NewValue) {}

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool { true }
}
