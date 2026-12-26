import AppKit

/// The pane on the right: every value of the focused row, one below the other.
final class DetailsPane: NSViewController, NSTextViewDelegate {
    weak var tab: Tab?
    private let stack = NSStackView()
    private let empty = label("No row selected", size: 13, color: .tertiaryLabelColor)
    private var fields: [DetailField] = []
    private var texts: [NSTextView] = []
    private var shown: [String] = []
    private var tools: [NSView] = []
    private var toggles: [NSButton] = []
    private var types: [NSTextField] = []
    private var painted: [String?] = []
    /// Columns the user wants to see as stored.
    private var raw: Set<String> = []

    private final class Flipped: NSView { override var isFlipped: Bool { true } }

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        let doc = Flipped(), scroll = NSScrollView()
        doc.fill(stack, top: 12, left: 12, bottom: 12, right: 12)
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        doc.translatesAutoresizingMaskIntoConstraints = false
        view = NSView()
        view.fill(scroll)
        NSLayoutConstraint.activate([doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                                     doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor), view.widthAnchor.constraint(greaterThanOrEqualToConstant: 220)])
        empty.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(empty)
        NSLayoutConstraint.activate([empty.centerXAnchor.constraint(equalTo: view.centerXAnchor), empty.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
    }

    func reload() {
        guard let tab else { return show([]) }
        tab.loadDetails { [weak self, weak tab] f in if let self, self.tab === tab { self.show(f ?? []) } }
    }

    private func show(_ f: [DetailField]) {
        empty.isHidden = !f.isEmpty
        // Reuse the boxes while the columns stay the same, so that the one being typed in keeps its focus.
        if f.map(\.name) != fields.map(\.name) || f.map(\.editable) != fields.map(\.editable) { build(f) }
        fields = f
        for (i, x) in f.enumerated() {
            let t = texts[i]
            if view.window?.firstResponder === t { continue }
            let data = x.value.flatMap(Decoded.pretty), format = raw.contains(x.name) ? nil : data
            let s = format?.0 ?? x.value ?? "", mark = tab?.mark(x.name)
            tools[i].isHidden = data == nil
            toggles[i].contentTintColor = format == nil ? .tertiaryLabelColor : .controlAccentColor
            toggles[i].toolTip = format == nil ? "Show Formatted" : "Show as Stored"
            types[i].stringValue = [x.type, data.map { $0.1 == .php ? "PHP" : x.type == "json" ? "" : "JSON" } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
            // Serialized data holds the length of each text, so it can only be edited as stored.
            t.isEditable = x.editable && format?.1 != .php
            let changed = t.string != s
            shown[i] = s
            if changed { t.string = s }
            if changed || painted[i] != mark || format != nil { paint(t, json: format != nil, mark: mark) }
            if changed || painted[i] != mark { 
                // Once the box has its new height.
                let at = mark.flatMap { matches(s as NSString, $0, limit: 1).first } ?? NSRange(location: 0, length: 0)
                DispatchQueue.main.async { if NSMaxRange(at) <= (t.string as NSString).length { t.scrollRangeToVisible(at) } }
            }
            painted[i] = mark
            (t as? DetailText)?.isNull = x.value == nil
            let lines = min(12, max(1, s.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { $0 + 1 + $1.count / 34 }))
            t.enclosingScrollView?.hasVerticalScroller = lines >= 12
            (t.enclosingScrollView as? DetailScroll)?.h.constant = CGFloat(lines) * 15 + 9
        }
    }

    private final class DetailScroll: NSScrollView {
        lazy var h: NSLayoutConstraint = { let c = heightAnchor.constraint(equalToConstant: 24); c.isActive = true; return c }()
    }
    private final class DetailText: NSTextView {
        var isNull = false { didSet { needsDisplay = true } }
        override func draw(_ r: NSRect) {
            super.draw(r)
            if isNull && string.isEmpty { ("NULL" as NSString).draw(at: NSPoint(x: 6, y: 4), withAttributes: [.font: Grid.font, .foregroundColor: NSColor.tertiaryLabelColor]) }
        }
    }

    private func build(_ f: [DetailField]) {
        for v in stack.arrangedSubviews { v.removeFromSuperview() }
        texts = []
        shown = f.map { _ in "" }
        painted = f.map { _ in nil }
        (tools, toggles, types) = ([], [], [])
        for (i, x) in f.enumerated() {
            let title = label(x.name, color: .labelColor, bold: true), type = label(x.type)
            let toggle = icon("curlybraces", "Show as Stored", self, #selector(toggleRaw(_:)), size: 10.5), open = icon("arrow.up.left.and.arrow.down.right", "Open in Viewer", self, #selector(openViewer(_:)), size: 9)
            toggle.tag = i
            open.tag = i
            let pair = NSStackView(views: [toggle, open])
            pair.spacing = 0
            title.setContentCompressionResistancePriority(.init(400), for: .horizontal)
            let head = NSStackView(views: [title, type, spacer(), pair]).height(20)
            head.spacing = 6
            tools.append(pair)
            toggles.append(toggle)
            types.append(type)
            let t = DetailText(), s = DetailScroll()
            plain(t)
            t.font = Grid.font
            t.isEditable = x.editable
            t.delegate = self
            t.autoresizingMask = [.width]
            t.isVerticallyResizable = true
            t.textContainerInset = NSSize(width: 1, height: 4)
            t.setAccessibilityLabel(x.name)
            s.documentView = t
            s.hasVerticalScroller = true
            s.autohidesScrollers = true
            s.borderType = .noBorder
            s.wantsLayer = true
            s.layer?.cornerRadius = 5
            t.backgroundColor = .quaternarySystemFill
            _ = s.h
            texts.append(t)
            stack.addArrangedSubview(head)
            stack.addArrangedSubview(s)
            for v in [head, s] as [NSView] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
            stack.setCustomSpacing(12, after: s)
        }
    }

    @objc private func toggleRaw(_ b: NSButton) {
        commit()
        let n = fields[b.tag].name
        if raw.remove(n) == nil { raw.insert(n) }
        show(fields)
    }
    @objc private func openViewer(_ b: NSButton) { tab?.main.view(CellValue(column: fields[b.tag].name, table: tab?.name ?? "", text: fields[b.tag].value, mark: tab?.mark(fields[b.tag].name))) }

    func commit() { if let t = view.window?.firstResponder as? NSTextView, texts.contains(t) { view.window?.makeFirstResponder(nil) } }

    func textDidEndEditing(_ n: Notification) {
        guard let t = n.object as? NSTextView, let i = texts.firstIndex(of: t), t.string != shown[i] else { return }
        shown[i] = t.string
        // JSON stored on one line stays on one line.
        let f = fields[i], one = f.type != "json" && !raw.contains(f.name) && f.value.map { !$0.contains("\n") && Decoded($0)?.format == .json } == true
        let text = one && Decoded(t.string) != nil ? Decoded.compact(t.string) : t.string
        fields[i].value = text
        tab?.saveDetail(i, .text(text))
    }
    func textView(_ t: NSTextView, doCommandBy s: Selector) -> Bool {
        guard let i = texts.firstIndex(of: t) else { return false }
        switch s {
        case #selector(cancelOperation(_:)): t.string = shown[i]; view.window?.makeFirstResponder(nil)
        case #selector(insertTab(_:)): view.window?.makeFirstResponder(texts[(i + 1) % texts.count])
        case #selector(insertBacktab(_:)): view.window?.makeFirstResponder(texts[(i + texts.count - 1) % texts.count])
        default: return false
        }
        return true
    }
}
