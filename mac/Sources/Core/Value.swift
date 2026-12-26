import Foundation

enum ValueFormat: String { case json = "JSON", php = "PHP" }

/// One value inside JSON or PHP serialized data.
final class Node {
    enum Kind { case string, number, bool, null, list, map, object, reference }
    var key: String
    let kind: Kind
    /// The value of a simple node, or the class of an object.
    let text: String
    let children: [Node]
    init(_ kind: Kind, _ text: String = "", key: String = "", children: [Node] = []) { self.kind = kind; self.text = text; self.key = key; self.children = children }

    var isContainer: Bool { kind == .list || kind == .map || kind == .object }
    /// WordPress plugins often keep JSON or serialized data in a string inside other data.
    private(set) lazy var nested: Decoded? = kind == .string ? Decoded(text, containersOnly: true) : nil
    var items: [Node] { nested?.root.children ?? children }

    var json: String { var s = ""; write(&s, 0); return s }

    private func write(_ s: inout String, _ depth: Int) {
        switch kind {
        case .string, .reference: s += Self.quote(text)
        case .number: s += text.last?.isNumber == true && !text.hasPrefix("+") ? text : Self.quote(text)
        case .bool: s += text
        case .null: s += "null"
        case .list, .map, .object:
            let (a, b) = kind == .list ? ("[", "]") : ("{", "}"), pad = "\n" + String(repeating: "  ", count: depth + 1)
            var first = true
            func next() { s += (first ? "" : ",") + pad; first = false }
            s += a
            if kind == .object { next(); s += "\"__class\": " + Self.quote(text) }
            for c in children {
                next()
                if kind != .list { s += Self.quote(c.key) + ": " }
                c.write(&s, depth + 1)
            }
            s += (first ? "" : "\n" + String(repeating: "  ", count: depth)) + b
        }
    }

    static func quote(_ s: String) -> String {
        var o = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": o += "\\\""
            case "\\": o += "\\\\"
            case "\n": o += "\\n"
            case "\r": o += "\\r"
            case "\t": o += "\\t"
            case _ where u.value < 32: o += String(format: "\\u%04x", u.value)
            default: o.unicodeScalars.append(u)
            }
        }
        return o + "\""
    }
}

/// A value that turned out to be JSON or PHP serialized data.
struct Decoded {
    let format: ValueFormat
    let root: Node
    /// A length or count in the serialized data is wrong, so PHP can't read it. A search and replace in the database does this.
    let broken: Bool

    init?(_ s: String, containersOnly: Bool = false) {
        guard Self.looksLike(s, containersOnly: containersOnly), s.utf8.count < 1 << 23 else { return nil }
        var p = ValueParser(s)
        if s.utf8.first(where: { $0 > 32 }).map({ $0 == UInt8(ascii: "{") || $0 == UInt8(ascii: "[") }) == true {
            guard let n = p.json(0), p.atEnd else { return nil }
            (format, root, broken) = (.json, n, false)
        } else {
            guard let n = p.php(0), p.atEnd else { return nil }
            (format, root, broken) = (.php, n, p.broken)
        }
    }

    /// A quick look at the first characters. It is also right for a value that was cut.
    static func looksLike(_ s: String, containersOnly: Bool = true) -> Bool {
        let b = Array(s.utf8.prefix(24).drop { $0 <= 32 })
        guard b.count >= 2 else { return false }
        func digit(_ i: Int) -> Bool { i < b.count && b[i] >= 48 && b[i] <= 57 }
        switch b[0] {
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            let c = b.dropFirst().first { $0 > 32 } ?? 0
            return "\"}".utf8.contains(c) || (b[0] == UInt8(ascii: "[") && ("[]{-tfn".utf8.contains(c) || (c >= 48 && c <= 57)))
        case UInt8(ascii: "a"), UInt8(ascii: "O"), UInt8(ascii: "C"): return b[1] == UInt8(ascii: ":") && digit(2)
        case UInt8(ascii: "s"), UInt8(ascii: "E"): return !containersOnly && b[1] == UInt8(ascii: ":") && digit(2)
        default: return false
        }
    }

    /// Readable text. JSON keeps its values and the order of its keys exactly.
    static func pretty(_ s: String) -> (String, ValueFormat, broken: Bool)? {
        guard let d = Decoded(s) else { return nil }
        return (d.format == .json ? layout(s, indent: true) : d.root.json, d.format, d.broken)
    }
    static func compact(_ s: String) -> String { layout(s, indent: false) }

    private static func layout(_ s: String, indent: Bool) -> String {
        var out: [UInt8] = [], depth = 0, quoted = false, escaped = false, previous: UInt8 = 0
        out.reserveCapacity(s.utf8.count * 2)
        func newline() { if indent { out.append(10); out.append(contentsOf: repeatElement(32, count: max(0, depth) * 2)) } }
        for c in s.utf8 {
            if quoted {
                out.append(c)
                if escaped { escaped = false } else if c == UInt8(ascii: "\\") { escaped = true } else if c == UInt8(ascii: "\"") { quoted = false }
                continue
            }
            if c <= 32 { continue }
            let opened = previous == UInt8(ascii: "{") || previous == UInt8(ascii: "[")
            if c == UInt8(ascii: "}") || c == UInt8(ascii: "]") { depth -= 1; if !opened { newline() } } else if opened { newline() }
            out.append(c)
            switch c {
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: "\""): quoted = true
            case UInt8(ascii: ","): newline()
            case UInt8(ascii: ":"): if indent { out.append(32) }
            default: break
            }
            previous = c
        }
        return String(decoding: out, as: UTF8.self)
    }
}

private struct ValueParser {
    let b: [UInt8]
    var i = 0
    var broken = false
    static let maxDepth = 200

    init(_ s: String) { b = Array(s.utf8); space() }

    var atEnd: Bool { mutating get { space(); return i == b.count } }
    private var now: UInt8 { i < b.count ? b[i] : 0 }
    private mutating func space() { while i < b.count, b[i] <= 32, b[i] != 0 { i += 1 } }
    private mutating func take(_ c: Character) -> Bool { if i < b.count, b[i] == c.asciiValue { i += 1; return true }; return false }
    private mutating func word(_ s: StaticString) -> Bool {
        let n = s.utf8CodeUnitCount
        guard i + n <= b.count, (0..<n).allSatisfy({ b[i + $0] == s.utf8Start[$0] }) else { return false }
        i += n
        return true
    }
    /// Everything up to `end`, which is skipped.
    private mutating func until(_ end: Character) -> String? {
        guard let j = b[i...].firstIndex(of: end.asciiValue!) else { return nil }
        defer { i = j + 1 }
        return String(decoding: b[i..<j], as: UTF8.self)
    }

    // MARK: PHP

    mutating func php(_ depth: Int) -> Node? {
        guard depth < Self.maxDepth, i < b.count else { return nil }
        let t = b[i]
        i += 1
        if t == UInt8(ascii: "N") { return take(";") ? Node(.null) : nil }
        guard take(":") else { return nil }
        switch t {
        case UInt8(ascii: "b"): return until(";").map { Node(.bool, $0 == "1" ? "true" : "false") }
        case UInt8(ascii: "i"): return until(";").flatMap { Int64($0) }.map { Node(.number, String($0)) }
        case UInt8(ascii: "d"): return until(";").map { Node(.number, $0) }
        case UInt8(ascii: "r"), UInt8(ascii: "R"): return until(";").map { Node(.reference, "→ value \($0)") }
        case UInt8(ascii: "s"): return string().map { Node(.string, $0) }
        case UInt8(ascii: "E"): return string().map { Node(.string, $0.replacingOccurrences(of: ":", with: "::")) }
        case UInt8(ascii: "a"):
            guard let n = until(":").flatMap({ Int($0) }), let c = pairs(n, depth) else { return nil }
            let isList = c.enumerated().allSatisfy { $1.key == String($0) }
            return Node(isList ? .list : .map, children: c)
        case UInt8(ascii: "O"):
            guard until(":") != nil, take("\""), let name = until("\""), take(":"), let n = until(":").flatMap({ Int($0) }), let c = pairs(n, depth) else { return nil }
            return Node(.object, name, children: c)
        case UInt8(ascii: "C"):
            guard until(":") != nil, take("\""), let name = until("\""), take(":"), let n = until(":").flatMap({ Int($0) }), take("{"), n >= 0, n < b.count - i, b[i + n] == UInt8(ascii: "}") else { return nil }
            let data = String(decoding: b[i..<i + n], as: UTF8.self)
            i += n + 1
            return Node(.object, name, children: [Node(.string, data, key: "data")])
        default: return nil
        }
    }

    private mutating func pairs(_ n: Int, _ depth: Int) -> [Node]? {
        guard take("{") else { return nil }
        var out: [Node] = []
        while !take("}") {
            guard let k = php(depth + 1), k.kind == .string || k.kind == .number, let v = php(depth + 1) else { return nil }
            // Private and protected properties are stored as \0Class\0name and \0*\0name.
            v.key = k.text.hasPrefix("\0") ? String(k.text.split(separator: "\0").last ?? "") : k.text
            out.append(v)
        }
        if out.count != n { broken = true }
        return out
    }

    /// `5:"hello";`, with the length in bytes. If the length is wrong, it looks for the real end.
    private mutating func string() -> String? {
        guard let n = until(":").flatMap({ Int($0) }), n >= 0, take("\"") else { return nil }
        if n < b.count - i - 1, b[i + n] == UInt8(ascii: "\""), b[i + n + 1] == UInt8(ascii: ";") {
            defer { i += n + 2 }
            return String(decoding: b[i..<i + n], as: UTF8.self)
        }
        var j = i
        while j + 1 < b.count {
            if b[j] == UInt8(ascii: "\""), b[j + 1] == UInt8(ascii: ";"), j + 2 == b.count || "sibdaOCNRrE}".utf8.contains(b[j + 2]) {
                defer { i = j + 2 }
                broken = true
                return String(decoding: b[i..<j], as: UTF8.self)
            }
            j += 1
        }
        return nil
    }

    // MARK: JSON

    mutating func json(_ depth: Int) -> Node? {
        space()
        guard depth < Self.maxDepth else { return nil }
        switch now {
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            let map = now == UInt8(ascii: "{"), end: Character = map ? "}" : "]"
            i += 1
            var out: [Node] = []
            space()
            if take(end) { return Node(map ? .map : .list) }
            while true {
                var key = String(out.count)
                space()
                if map { guard take("\""), let k = quoted() else { return nil }; key = k; space(); guard take(":") else { return nil } }
                guard let v = json(depth + 1) else { return nil }
                v.key = key
                out.append(v)
                space()
                if take(end) { return Node(map ? .map : .list, children: out) }
                guard take(",") else { return nil }
            }
        case UInt8(ascii: "\""): i += 1; return quoted().map { Node(.string, $0) }
        case UInt8(ascii: "t"): return word("true") ? Node(.bool, "true") : nil
        case UInt8(ascii: "f"): return word("false") ? Node(.bool, "false") : nil
        case UInt8(ascii: "n"): return word("null") ? Node(.null) : nil
        default:
            let from = i
            while i < b.count, "+-.eE0123456789".utf8.contains(b[i]) { i += 1 }
            let s = String(decoding: b[from..<i], as: UTF8.self)
            return Double(s) != nil && !s.hasPrefix("+") && !s.hasPrefix(".") ? Node(.number, s) : nil
        }
    }

    /// The rest of a string, after its opening quote.
    private mutating func quoted() -> String? {
        var o: [UInt8] = []
        func hex(_ at: Int) -> UInt32? { at + 4 <= b.count ? UInt32(String(decoding: b[at..<at + 4], as: UTF8.self), radix: 16) : nil }
        while i < b.count {
            let c = b[i]
            i += 1
            if c == UInt8(ascii: "\"") { return String(decoding: o, as: UTF8.self) }
            if c != UInt8(ascii: "\\") { o.append(c); continue }
            let e = now
            i += 1
            switch e {
            case UInt8(ascii: "n"): o.append(10)
            case UInt8(ascii: "t"): o.append(9)
            case UInt8(ascii: "r"): o.append(13)
            case UInt8(ascii: "b"): o.append(8)
            case UInt8(ascii: "f"): o.append(12)
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): o.append(e)
            case UInt8(ascii: "u"):
                guard var u = hex(i) else { return nil }
                i += 4
                if u >= 0xD800, u < 0xDC00, i + 6 <= b.count, b[i] == UInt8(ascii: "\\"), b[i + 1] == UInt8(ascii: "u"), let low = hex(i + 2), low >= 0xDC00, low < 0xE000 {
                    u = 0x10000 + (u - 0xD800) << 10 + (low - 0xDC00)
                    i += 6
                }
                o.append(contentsOf: String(Character(Unicode.Scalar(u) ?? "\u{FFFD}")).utf8)
            default: return nil
            }
        }
        return nil
    }
}
