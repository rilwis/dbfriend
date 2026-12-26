import AppKit

final class TabBar: NSView {
    private unowned let main: MainWindow
    private let stack = NSStackView()

    init(_ main: MainWindow) {
        self.main = main
        super.init(frame: .zero)
        stack.spacing = 4
        stack.distribution = .fillEqually
        let add = icon("plus", "New Query (⌘T)", main, #selector(MainWindow.newQuery(_:)))
        stack.setClippingResistancePriority(.defaultLow, for: .horizontal)
        let row = bar([stack, add], height: 32)
        row.edgeInsets.left = 6
        stack.setContentHuggingPriority(.init(1), for: .horizontal)
        fill(row)
    }
    required init?(coder: NSCoder) { fatalError() }

    func reload() {
        for v in stack.arrangedSubviews { v.removeFromSuperview() }
        for t in main.tabs { stack.addArrangedSubview(TabItem(t, on: t === main.current, main).height(24)) }
    }
}

private final class TabItem: NSView {
    private let tab: Tab
    private unowned let main: MainWindow
    private let on: Bool
    private lazy var x = icon("xmark", "Close Tab", self, #selector(closeTab), size: 8.5)

    init(_ tab: Tab, on: Bool, _ main: MainWindow) {
        self.tab = tab
        self.on = on
        self.main = main
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        let l = label(tab.name, size: 11.5, color: on ? .labelColor : .secondaryLabelColor)
        if tab.isPreview, let f = l.font { l.font = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
        let im = NSImageView(image: symbol(tab.symbol, 10))
        im.contentTintColor = .secondaryLabelColor
        x.alphaValue = on ? 1 : 0
        let s = NSStackView(views: [x, spacer(), im, l, spacer()])
        s.spacing = 5
        s.arrangedSubviews[1].widthAnchor.constraint(equalTo: s.arrangedSubviews[4].widthAnchor).isActive = true
        fill(s, left: 4, right: 10)
        toolTip = tab.name
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(tab.name)
        setAccessibilityValue(on)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() { layer?.backgroundColor = (on ? NSColor.labelColor.withAlphaComponent(0.08) : .clear).cgColor }
    override var wantsUpdateLayer: Bool { true }
    override func mouseEntered(with e: NSEvent) { x.alphaValue = 1 }
    override func mouseExited(with e: NSEvent) { x.alphaValue = on ? 1 : 0 }
    override func mouseDown(with e: NSEvent) {
        if e.clickCount == 2 { tab.isPreview = false } else if !on { main.select(tab) }
    }
    override func otherMouseUp(with e: NSEvent) { closeTab() }
    override func accessibilityPerformPress() -> Bool { main.select(tab); return true }
    @objc private func closeTab() { main.close(tab) }
}
