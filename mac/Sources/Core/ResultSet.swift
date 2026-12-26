import Foundation

struct Column {
    var name: String
    var type: UInt8
    var charset: Int

    var isNumber: Bool { [0, 1, 2, 3, 4, 5, 8, 9, 13, 246].contains(type) }
    var isBit: Bool { type == 16 }
    /// Raw bytes rather than text. JSON is reported as binary too, but it is always text.
    var isBinary: Bool { charset == 63 && (type == 15 || (type >= 249 && type != 245)) }
}

/// Rows packed into one buffer: a page of 1,000 rows is two allocations, not thousands.
final class ResultSet {
    let columns: [Column]
    private(set) var count = 0
    private var data = Bytes()
    /// For each cell, where it ends in `data`, times two, plus one if it is NULL.
    private var ends: [Int] = []
    private var replaced: [Int: [Bytes?]] = [:]

    init(_ columns: [Column]) { self.columns = columns }

    var byteCount: Int { data.count }

    func removeAll() {
        count = 0
        data.removeAll(keepingCapacity: true)
        ends.removeAll(keepingCapacity: true)
        replaced = [:]
    }

    func append(packet p: UnsafeRawBufferPointer) throws {
        var at = 0
        let bad = DBError(message: "Broken packet from the server")
        for _ in columns {
            guard at < p.count else { throw bad }
            var n = Int(p[at])
            at += 1
            if n == 0xFB { ends.append(data.count << 1 | 1); continue }
            if n >= 0xFC {
                let w = n == 0xFC ? 2 : n == 0xFD ? 3 : 8
                guard at + w <= p.count else { throw bad }
                n = 0
                for i in 0..<w { n |= Int(p[at + i]) << (8 * i) }
                at += w
            }
            guard n >= 0, n <= p.count - at else { throw bad }
            data.append(contentsOf: p[at..<at + n])
            at += n
            ends.append(data.count << 1)
        }
        count += 1
    }

    func append(_ row: [Bytes?]) {
        for v in row {
            if let v { data += v; ends.append(data.count << 1) } else { ends.append(data.count << 1 | 1) }
        }
        count += 1
    }

    func removeLast(from n: Int) {
        guard n < count else { return }
        ends.removeLast((count - n) * columns.count)
        data.removeLast(data.count - (ends.last ?? 0) >> 1)
        count = n
    }

    func replace(_ row: Int, with cells: [Bytes?]) { replaced[row] = cells }

    func bytes(_ row: Int, _ col: Int) -> Bytes? {
        if let r = replaced[row] { return r[col] }
        guard let range = range(row, col) else { return nil }
        return Bytes(data[range])
    }

    func row(_ row: Int) -> [Bytes?] { columns.indices.map { bytes(row, $0) } }

    private func range(_ row: Int, _ col: Int) -> Range<Int>? {
        guard row >= 0, row < count else { return nil }
        let i = row * columns.count + col
        if ends[i] & 1 == 1 { return nil }
        return (i == 0 ? 0 : ends[i - 1] >> 1)..<(ends[i] >> 1)
    }

    /// The whole value as text, or nil for NULL.
    func text(_ row: Int, _ col: Int) -> String? { bytes(row, col).map { Self.text($0, columns[col]) } }
    func text(_ row: Int, _ name: String) -> String? {
        columns.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }.flatMap { text(row, $0) }
    }

    static func text(_ v: Bytes, _ c: Column) -> String {
        if c.isBit { return String(v.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) }
        if c.isBinary { return SQL.hex(v) }
        return String(decoding: v, as: UTF8.self)
    }

    /// The start of the value on one line, for a grid cell.
    func preview(_ row: Int, _ col: Int) -> String? {
        let limit = 300, c = columns[col]
        let head: Bytes
        var cut = false
        if let r = replaced[row] {
            guard let v = r[col] else { return nil }
            cut = v.count > limit
            head = Bytes(v.prefix(limit))
        } else {
            guard let range = range(row, col) else { return nil }
            cut = range.count > limit
            head = Bytes(data[range.prefix(limit)])
        }
        if c.isBit || c.isBinary { return Self.text(head, c) + (cut ? "…" : "") }
        var h = head[...]
        if cut {
            // Don't end in the middle of a character.
            while let b = h.last, b & 0xC0 == 0x80 { h.removeLast() }
            if let b = h.last, b >= 0xC0 { h.removeLast() }
        }
        if h.contains(where: { $0 == 10 || $0 == 13 || $0 == 9 }) { h = h.map { $0 == 10 || $0 == 13 || $0 == 9 ? 32 : $0 }[...] }
        return String(decoding: h, as: UTF8.self) + (cut ? "…" : "")
    }
}
