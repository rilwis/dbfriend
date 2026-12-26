import AppKit

extension NSView {
    /// Adds `v` and fills this view with it.
    func fill(_ v: NSView, top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0) {
        v.translatesAutoresizingMaskIntoConstraints = false
        addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: topAnchor, constant: top), v.leadingAnchor.constraint(equalTo: leadingAnchor, constant: left),
            v.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottom), v.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -right),
        ])
    }
    func height(_ h: CGFloat) -> Self { heightAnchor.constraint(equalToConstant: h).isActive = true; return self }
    func width(_ w: CGFloat) -> Self { widthAnchor.constraint(equalToConstant: w).isActive = true; return self }
}

/// Views stacked top to bottom, each as wide as the stack.
func vstack(_ views: [NSView]) -> NSStackView {
    let s = NSStackView(views: views)
    s.orientation = .vertical
    s.spacing = 0
    s.alignment = .leading
    s.distribution = .fill
    s.detachesHiddenViews = true
    for v in views { v.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true }
    return s
}

/// Controls side by side, in a bar of fixed height.
func bar(_ views: [NSView], height: CGFloat = 32) -> NSStackView {
    let s = NSStackView(views: views)
    s.spacing = 6
    s.alignment = .centerY
    s.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
    s.setHuggingPriority(.defaultHigh, for: .vertical)
    return s.height(height)
}

func spacer() -> NSView {
    let v = NSView()
    v.setContentHuggingPriority(.init(1), for: .horizontal)
    v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
    return v
}

func line() -> NSView {
    let b = NSBox()
    b.boxType = .separator
    return b.height(1)
}

func label(_ s: String, size: CGFloat = 11, color: NSColor = .secondaryLabelColor, bold: Bool = false) -> NSTextField {
    let l = NSTextField(labelWithString: s)
    l.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return l
}

/// A thin system symbol.
func symbol(_ name: String, _ size: CGFloat = 11.5, _ weight: NSFont.Weight = .regular) -> NSImage {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: weight, scale: .medium)) ?? NSImage()
}

/// A small button with only a symbol. A soft background shows under the pointer.
final class IconButton: NSButton {
    private var isHovered = false { didSet { needsDisplay = true } }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { isHovered = true }
    override func mouseExited(with e: NSEvent) { isHovered = false }
    override func draw(_ r: NSRect) {
        if isEnabled && (isHovered || isHighlighted) {
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.14 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        super.draw(r)
    }
}

func icon(_ name: String, _ tip: String, _ target: AnyObject?, _ action: Selector, size: CGFloat = 11.5) -> NSButton {
    let b = IconButton(image: symbol(name, size), target: target, action: action)
    b.isBordered = false
    b.imagePosition = .imageOnly
    b.toolTip = tip
    b.setAccessibilityLabel(tip)
    b.contentTintColor = .secondaryLabelColor
    return b.width(22).height(20)
}

let codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

func number(_ n: Int) -> String { n.formatted(.number.locale(Locale(identifier: "en_US"))) }

func alert(_ error: Error, _ window: NSWindow?, title: String = "That didn't work") {
    if error is CancellationError { return }
    let a = NSAlert()
    a.alertStyle = .warning
    a.messageText = title
    a.informativeText = error.localizedDescription
    if let window, window.isVisible { a.beginSheetModal(for: window.attachedSheet ?? window) } else { a.runModal() }
}

/// Asks before something that can't be undone. The safe answer is the default button.
func confirm(_ window: NSWindow?, _ title: String, _ info: String, _ button: String, _ go: @escaping () -> Void) {
    let a = NSAlert()
    a.alertStyle = .warning
    a.messageText = title
    a.informativeText = info
    let ok = a.addButton(withTitle: button)
    ok.hasDestructiveAction = true
    ok.keyEquivalent = ""
    a.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
    guard let window else { if a.runModal() == .alertFirstButtonReturn { go() }; return }
    a.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { go() } }
}

/// A sheet with labelled fields. It stays open, showing the error, until `submit` succeeds.
final class Form: NSObject {
    private static var open: [Form] = []
    let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
    private let grid = NSGridView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let ok: NSButton
    private let extra = NSStackView()
    private let submit: (Form) -> Void
    private weak var parent: NSWindow?
    var onClose: (() -> Void)?

    init(_ title: String, ok: String, rows: [(String, NSView)], buttons: [NSButton] = [], submit: @escaping (Form) -> Void) {
        self.submit = submit
        self.ok = NSButton(title: ok, target: nil, action: nil)
        super.init()
        self.ok.target = self
        self.ok.action = #selector(press)
        self.ok.keyEquivalent = "\r"
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(close))
        cancel.keyEquivalent = "\u{1b}"
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        for (name, v) in rows {
            let l = label(name, size: 13, color: .labelColor)
            l.setContentCompressionResistancePriority(.required, for: .horizontal)
            let row = grid.addRow(with: [l, v])
            row.yPlacement = .center
            if v is NSTextField || v is NSScrollView { v.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        }
        grid.column(at: 0).xPlacement = .trailing
        message.textColor = .systemRed
        message.isSelectable = true
        message.isHidden = true
        message.preferredMaxLayoutWidth = 400
        extra.setViews(buttons + [spacer(), cancel, self.ok], in: .leading)
        let heading = label(title, size: 15, color: .labelColor, bold: true)
        let all = NSStackView(views: [heading, grid, message, extra])
        all.orientation = .vertical
        all.alignment = .leading
        all.spacing = 16
        extra.widthAnchor.constraint(equalTo: all.widthAnchor).isActive = true
        let content = NSView()
        content.fill(all, top: 20, left: 20, bottom: 20, right: 20)
        sheet.contentView = content
        sheet.title = title
        if let first = rows.first(where: { ($0.1 as? NSTextField)?.isEditable == true })?.1 { sheet.initialFirstResponder = first }
    }

    func begin(_ window: NSWindow) {
        Self.open.append(self)
        parent = window
        window.beginSheet(sheet) { _ in
            self.onClose?()
            Self.open.removeAll { $0 === self }
        }
    }
    @objc private func press() {
        sheet.makeFirstResponder(nil)
        note(nil)
        busy = true
        submit(self)
    }
    var busy = false { didSet { ok.isEnabled = !busy } }
    func note(_ text: String?, good: Bool = false) {
        message.stringValue = text ?? ""
        message.textColor = good ? .systemGreen : .systemRed
        message.isHidden = text == nil
    }
    func fail(_ e: Error) { busy = false; note(e.localizedDescription) }
    @objc func close() { (sheet.sheetParent ?? parent)?.endSheet(sheet) }
    /// Closes on success, shows the error otherwise.
    func finish<T>(_ r: Result<T, Error>, _ then: (T) -> Void) {
        switch r {
        case .success(let v): close(); then(v)
        case .failure(let e): fail(e)
        }
    }
}

func field(_ value: String = "", placeholder: String = "") -> NSTextField {
    let f = NSTextField(string: value)
    f.placeholderString = placeholder
    f.lineBreakMode = .byTruncatingTail
    f.usesSingleLineMode = true
    return f
}

func popup(_ titles: [String], selected: String? = nil) -> NSPopUpButton {
    let p = NSPopUpButton()
    // addItems drops duplicates and treats some titles specially, so build the items.
    for t in titles { p.menu?.addItem(NSMenuItem(title: t, action: nil, keyEquivalent: "")) }
    if let i = selected.flatMap({ titles.firstIndex(of: $0) }) { p.selectItem(at: i) }
    return p
}

/// A menu item that runs a closure.
final class Action: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, enabled: Bool = true, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: enabled ? #selector(fire) : nil, keyEquivalent: "")
        target = self
        isEnabled = enabled
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}

/// A plain list of text rows, for columns and indexes.
final class TextTable: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView()
    var rows: [[String]] = [] { didSet { table.reloadData() } }
    var onDoubleClick: ((Int) -> Void)?
    var menuFor: ((Int) -> NSMenu?)?

    init(_ titles: [(String, CGFloat)]) {
        super.init(frame: .zero)
        for (i, t) in titles.enumerated() {
            let c = NSTableColumn(identifier: .init(String(i)))
            c.title = t.0
            c.width = t.1
            table.addTableColumn(c)
        }
        table.usesAlternatingRowBackgroundColors = true
        table.style = .fullWidth
        table.rowHeight = 23
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(double)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let s = NSScrollView()
        s.documentView = table
        s.hasVerticalScroller = true
        s.hasHorizontalScroller = true
        s.autohidesScrollers = true
        fill(s)
        let m = NSMenu()
        m.delegate = self
        table.menu = m
    }
    required init?(coder: NSCoder) { fatalError() }
    var selected: Int? { table.selectedRow >= 0 ? table.selectedRow : nil }
    @objc private func double() { if table.clickedRow >= 0 { onDoubleClick?(table.clickedRow) } }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ t: NSTableView, viewFor c: NSTableColumn?, row: Int) -> NSView? {
        guard let c, let i = Int(c.identifier.rawValue) else { return nil }
        let l = t.makeView(withIdentifier: c.identifier, owner: nil) as? NSTextField ?? {
            let l = label("", size: 12, color: .labelColor)
            l.identifier = c.identifier
            return l
        }()
        l.stringValue = rows[row][i]
        l.toolTip = rows[row][i]
        return l
    }
}
extension TextTable: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard table.clickedRow >= 0, let m = menuFor?(table.clickedRow) else { return }
        for i in m.items { m.removeItem(i); menu.addItem(i) }
    }
}
