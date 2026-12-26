import Foundation

/// Reads the statements of a SQL file one at a time, so a file of any size needs little memory.
/// It works on bytes, because dumps can hold text that isn't UTF-8. Same rules as `SQL.split`.
final class ScriptFile {
    struct Statement { var bytes: ArraySlice<UInt8>; var line: Int }

    let size: Int
    /// How much of the file is behind the last statement.
    var done: Int { dropped + at }

    private let handle: FileHandle
    private let chunk: Int
    private var data = Bytes(), at = 0, dropped = 0, ended = false
    private var delimiter: Bytes = [59]
    private var line = 1, counted = 0

    init(_ url: URL, chunk: Int = 1 << 20) throws {
        self.chunk = chunk
        size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        handle = try FileHandle(forReadingFrom: url)
        try fill()
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { at = 3 }
        let name = url.lastPathComponent
        if data.starts(with: [0x1F, 0x8B]) || data.starts(with: Bytes("PK\u{3}\u{4}".utf8)) { throw DBError(message: "\(name) is compressed. Unzip it first, then import the .sql file inside.") }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { throw DBError(message: "\(name) is saved as UTF-16. Save it as UTF-8 first.") }
    }
    deinit { try? handle.close() }

    private func fill() throws {
        // Without the pool, every piece read stays in memory until the whole import ends.
        try autoreleasepool {
            guard let more = try handle.read(upToCount: chunk), !more.isEmpty else { ended = true; return }
            data.append(contentsOf: more)
        }
    }

    private func count(to end: Int) {
        for i in counted..<max(counted, end) where data[i] == 10 { line += 1 }
        counted = max(counted, end)
    }

    private enum Mode { case plain, quote, line, block }
    private enum Stop { case more, delimiter, command }

    func next() throws -> Statement? {
        if at > 0, data.count - at < 1 << 16 {
            count(to: at)
            data.removeFirst(at)
            dropped += at
            counted -= at
            at = 0
        }
        /// Where the statement's first word or run comment is; -1 while there are only spaces and comments.
        var first = -1, i = at, mode = Mode.plain, quote: UInt8 = 0
        while true {
            let mark = delimiter
            let stop = data.withUnsafeBufferPointer { p -> Stop in
                // Keep enough bytes ahead to recognise any mark without asking for more.
                let n = p.count, limit = ended ? n : n - 64
                while i < limit {
                    let c = p[i], next = i + 1 < n ? p[i + 1] : 0
                    switch mode {
                    case .quote:
                        if c == 92 && quote != 96 { i += 2 }
                        else if c != quote { i += 1 }
                        else if next == quote { i += 2 }
                        else { i += 1; mode = .plain }
                    case .line:
                        i += 1
                        if c == 10 { mode = .plain }
                    case .block:
                        if c == 42 && next == 47 { i += 2; mode = .plain } else { i += 1 }
                    case .plain:
                        if c == 32 || (c >= 9 && c <= 13) { i += 1; continue }
                        if c == mark[0], i + mark.count <= n, (1..<mark.count).allSatisfy({ p[i + $0] == mark[$0] }) { return .delimiter }
                        if c == 35 || (c == 45 && next == 45 && (i + 2 >= n || p[i + 2] <= 32)) { mode = .line; i += 1; continue }
                        if c == 47 && next == 42 {
                            // MySQL runs /*! ... */, and MariaDB also /*M! ... */.
                            if first < 0, i + 2 < n, p[i + 2] == 33 || p[i + 2] == 77 { first = i }
                            mode = .block
                            i += 2
                            continue
                        }
                        if first < 0 {
                            first = i
                            if c | 32 == 100, i + 9 < n, p[i + 9] == 32 || p[i + 9] == 9,
                               zip(i..., "delimiter".utf8).allSatisfy({ p[$0] | 32 == $1 }) { return .command }
                        }
                        if c == 39 || c == 34 || c == 96 { mode = .quote; quote = c }
                        i += 1
                    }
                }
                return .more
            }
            switch stop {
            case .delimiter:
                let end = i
                i += delimiter.count
                at = i
                if first >= 0 { return statement(first, end) }
            case .command:
                guard let end = data[i...].firstIndex(of: 10) ?? (ended ? data.count : nil) else { first = -1; try fill(); continue }
                let d = String(decoding: data[(i + 9)..<end], as: UTF8.self).trimmingCharacters(in: .whitespaces.union(.newlines))
                if !d.isEmpty && d.utf8.count < 32 { delimiter = Bytes(d.utf8) }
                i = min(end + 1, data.count)
                at = i
                first = -1
            case .more:
                if ended {
                    at = data.count
                    return first >= 0 ? statement(first, data.count) : nil
                }
                try fill()
            }
        }
    }

    private func statement(_ from: Int, _ end: Int) -> Statement {
        count(to: from)
        return Statement(bytes: data[from..<end], line: line)
    }
}

enum Import {
    struct Progress { var done = 0; var size = 0; var statements = 0 }

    /// Runs a SQL file, stopping at the first error. What ran before the error stays, as with the mysql command.
    /// Rows are committed in groups, which is much faster than one by one, unless the file has its own transactions.
    static func run(_ url: URL, on c: Connection, cancel: CancelFlag, progress: (Progress) -> Void) throws -> Progress {
        let file = try ScriptFile(url)
        let most = Int(try c.rows("SELECT @@max_allowed_packet").text(0, 0) ?? "") ?? .max
        var p = Progress(size: file.size), told = Date.distantPast, group = 0, bytes = 0, own = false
        try c.query("SET autocommit = 0")
        func commit() throws {
            if !own && c.inTransaction { try c.query("COMMIT") }
            group = 0
            bytes = 0
        }
        do {
            while let s = try file.next() {
                try cancel.check()
                let start = String(decoding: s.bytes.prefix(200), as: UTF8.self), word = SQL.firstWord(start)
                do {
                    if s.bytes.count >= most {
                        throw DBError(message: "This statement is \(s.bytes.count / 1_000_000) MB, but MySQL accepts at most \(most / 1_000_000) MB. Raise max_allowed_packet in MySQL's settings, restart it and import again.")
                    }
                    if !own, ["BEGIN", "START"].contains(word) || start.lowercased().contains("autocommit") && ["SET", ""].contains(word) {
                        try commit()
                        try c.query("SET autocommit = 1")
                        own = true
                    }
                    if !["INSERT", "REPLACE"].contains(word) || group >= 1000 || bytes >= 1 << 24 { try commit() }
                    try c.query(s.bytes, onBatch: { _ in })
                } catch let e as DBError where e.code == 1065 {
                    // Nothing to run: a comment for another server.
                } catch let e as DBError {
                    try cancel.check()
                    throw DBError(message: "Line \(s.line): \(e.localizedDescription)" + (own || p.statements == 0 ? "" : "\n\nEverything before this line was imported."))
                }
                p.statements += 1
                group += 1
                bytes += s.bytes.count
                p.done = file.done
                if -told.timeIntervalSinceNow > 0.1 { told = Date(); progress(p) }
            }
            try commit()
        } catch {
            try? commit()
            throw error
        }
        if own && c.inTransaction { throw DBError(message: "The file starts a transaction and never commits it, so MySQL dropped those changes. The file may be incomplete.") }
        p.done = p.size
        return p
    }
}
