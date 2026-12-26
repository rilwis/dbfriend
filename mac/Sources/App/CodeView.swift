import AppKit

/// A text view with SQL colors and line numbers.
final class CodeView: NSScrollView, NSTextViewDelegate, NSTextStorageDelegate {
    let text: NSTextView
    var onChange: (() -> Void)?
    /// Coloring a very long script on every keystroke would be slow.
    private static let colorLimit = 200_000

    init(editable: Bool) {
        // TextKit 1: line numbers and temporary colors need its layout manager.
        let storage = NSTextStorage(), layout = NSLayoutManager(), box = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(box)
        layout.allowsNonContiguousLayout = true
        box.widthTracksTextView = true
        text = NSTextView(frame: .zero, textContainer: box)
        super.init(frame: .zero)
        plain(text)
        text.isEditable = editable
        text.font = codeFont
        text.textColor = .labelColor
        text.typingAttributes = [.font: codeFont, .foregroundColor: NSColor.labelColor]
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainerInset = NSSize(width: 4, height: 8)
        text.usesFindBar = true
        text.isIncrementalSearchingEnabled = true
        text.delegate = self
        text.setAccessibilityLabel(editable ? "SQL editor" : "SQL")
        documentView = text
        hasVerticalScroller = true
        autohidesScrollers = true
        let r = LineNumbers(scrollView: self, orientation: .verticalRuler)
        r.clientView = text
        verticalRulerView = r
        hasVerticalRuler = true
        rulersVisible = true
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: contentView)
    }
    required init?(coder: NSCoder) { fatalError() }

    var string: String {
        get { text.string }
        set { text.string = newValue; color(); verticalRulerView?.needsDisplay = true }
    }

    @objc private func scrolled() { verticalRulerView?.needsDisplay = true }
    func textDidChange(_ n: Notification) { color(); verticalRulerView?.needsDisplay = true; onChange?() }

    private func color() {
        guard let layout = text.layoutManager else { return }
        let s = Array(text.string.utf16)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: s.count))
        guard s.count <= Self.colorLimit else { return }
        var i = 0
        while i < s.count {
            let (t, end) = SQL.token(s, i)
            var c: NSColor?
            switch t {
            case .word: if SQL.keywords.contains(String(decoding: s[i..<end], as: UTF16.self).uppercased()) { c = .systemPurple }
            case .number: c = .systemBlue
            case .string: c = .systemRed
            case .comment: c = .systemGray
            case .ident: c = .systemTeal
            case .other: break
            }
            if let c { layout.addTemporaryAttribute(.foregroundColor, value: c, forCharacterRange: NSRange(location: i, length: end - i)) }
            i = end
        }
    }
}

final class LineNumbers: NSRulerView {
    override init(scrollView: NSScrollView?, orientation: NSRulerView.Orientation) {
        super.init(scrollView: scrollView, orientation: orientation)
        ruleThickness = 38
        clipsToBounds = true
    }
    required init(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) { drawHashMarksAndLabels(in: dirtyRect) }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let t = clientView as? NSTextView, let layout = t.layoutManager, let box = t.textContainer else { return }
        let s = t.string as NSString, visible = t.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible.offsetBy(dx: 0, dy: -t.textContainerOrigin.y), in: box)
        let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var at = s.lineRange(for: NSRange(location: min(chars.location, s.length), length: 0)).location
        var n = 1
        s.substring(to: at).utf8.withContiguousStorageIfAvailable { n += $0.reduce(0) { $1 == 10 ? $0 + 1 : $0 } }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor]
        func draw(_ y: CGFloat) {
            let l = "\(n)" as NSString, w = l.size(withAttributes: attrs).width
            l.draw(at: NSPoint(x: ruleThickness - w - 6, y: convert(NSPoint(x: 0, y: y + t.textContainerOrigin.y), from: t).y + 1.5), withAttributes: attrs)
        }
        while at < NSMaxRange(chars) || (at == 0 && s.length > 0) {
            draw(layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: at), effectiveRange: nil).minY)
            at = NSMaxRange(s.lineRange(for: NSRange(location: at, length: 0)))
            n += 1
            if at >= s.length { break }
        }
        // The empty line after a final line break.
        if s.length == 0 || (at >= s.length && NSMaxRange(chars) >= s.length && s.character(at: s.length - 1) == 10) { draw(s.length == 0 ? 0 : layout.extraLineFragmentRect.minY) }
    }
}
