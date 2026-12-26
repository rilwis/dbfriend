import Foundation

enum SQL {
    static func ident(_ s: String) -> String { "`" + s.replacingOccurrences(of: "`", with: "``") + "`" }

    static func hex(_ v: Bytes) -> String {
        let d = Bytes("0123456789ABCDEF".utf8)
        var out = Bytes("0x".utf8)
        out.reserveCapacity(2 + v.count * 2)
        for b in v { out.append(d[Int(b >> 4)]); out.append(d[Int(b & 15)]) }
        return String(decoding: out, as: UTF8.self)
    }

    /// A quoted string. Needs a session without NO_BACKSLASH_ESCAPES.
    static func string(_ s: String) -> String {
        var out = Bytes()
        appendString(Bytes(s.utf8), to: &out)
        return String(decoding: out, as: UTF8.self)
    }

    static func appendString(_ v: Bytes, to out: inout Bytes) {
        out.append(39)
        for b in v {
            switch b {
            case 0: out += [92, 48]
            case 10: out += [92, 110]
            case 13: out += [92, 114]
            case 26: out += [92, 90]
            case 39, 92: out += [92, b]
            default: out.append(b)
            }
        }
        out.append(39)
    }

    /// A value read from the server, written so that the server reads back the same value.
    static func append(_ v: Bytes?, _ c: Column, to out: inout Bytes) {
        guard let v else { out += Bytes("NULL".utf8); return }
        if c.isNumber && !v.isEmpty { out += v }
        else if c.isBit { out += Bytes(ResultSet.text(v, c).utf8) }
        else if c.isBinary && !v.isEmpty { out += Bytes(hex(v).utf8) }
        else { appendString(v, to: &out) }
    }

    static func literal(_ v: Bytes?, _ c: Column) -> String {
        var out = Bytes()
        append(v, c, to: &out)
        return String(decoding: out, as: UTF8.self)
    }

    /// What the user typed into a cell of a column of this type.
    static func literal(typed s: String, type: String) -> String {
        let t = type.lowercased()
        if t.hasPrefix("bit"), !s.isEmpty, s.allSatisfy({ $0.isASCII && $0.isNumber }) { return s }
        if isBinary(type: t), s.hasPrefix("0x") || s.hasPrefix("0X") {
            let digits = s.dropFirst(2)
            if digits.isEmpty { return "''" }
            if digits.count % 2 == 0, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) { return "0x" + digits }
        }
        return string(s)
    }

    static func isBinary(type: String) -> Bool {
        let t = type.lowercased()
        return t.contains("binary") || t.contains("blob") || ["geom", "point", "linestring", "polygon", "multi"].contains { t.hasPrefix($0) }
    }

    /// Types whose values can be large, so a page of rows only loads the start of them.
    static func isLong(type: String) -> Bool {
        let t = type.lowercased()
        return t.contains("text") || t.contains("blob") || t.hasPrefix("json") || t.hasPrefix("geom")
    }

    static func likePattern(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }

    // MARK: Reading SQL text (UTF-16, to match NSRange)

    enum Token { case word, number, string, ident, comment, other }

    private static func isSpace(_ c: UInt16) -> Bool { c == 32 || (c >= 9 && c <= 13) || c == 0xA0 }
    private static func isWord(_ c: UInt16) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c > 127
    }

    /// The token at `i` and where it ends.
    static func token(_ s: [UInt16], _ i: Int) -> (Token, Int) {
        let c = s[i], n = s.count
        let next = i + 1 < n ? s[i + 1] : 0
        if c == 35 || (c == 45 && next == 45 && (i + 2 >= n || isSpace(s[i + 2]))) {
            var j = i
            while j < n && s[j] != 10 { j += 1 }
            return (.comment, j)
        }
        if c == 47 && next == 42 {
            var j = i + 2
            while j + 1 < n && !(s[j] == 42 && s[j + 1] == 47) { j += 1 }
            return (.comment, min(n, j + 2))
        }
        if c == 39 || c == 34 || c == 96 {
            var j = i + 1
            while j < n {
                if s[j] == 92 && c != 96 { j += 2; continue }
                if s[j] == c {
                    if j + 1 < n && s[j + 1] == c { j += 2; continue }
                    return (c == 96 ? .ident : .string, j + 1)
                }
                j += 1
            }
            return (c == 96 ? .ident : .string, n)
        }
        if isWord(c) {
            var j = i + 1
            let digit = c >= 48 && c <= 57
            while j < n && (isWord(s[j]) || (digit && s[j] == 46)) { j += 1 }
            return (digit ? .number : .word, j)
        }
        return (.other, i + 1)
    }

    static func firstWord(_ sql: String) -> String {
        let s = Array(sql.utf16)
        var i = 0
        while i < s.count {
            if isSpace(s[i]) || s[i] == 40 { i += 1; continue }
            let (t, end) = token(s, i)
            if t == .comment { i = end; continue }
            return t == .word ? String(decoding: s[i..<end], as: UTF16.self).uppercased() : ""
        }
        return ""
    }

    struct Statement: Equatable { var range: NSRange; var text: String }

    /// Splits a script the way the mysql client does, `DELIMITER` lines included.
    static func split(_ sql: String) -> [Statement] {
        let s = Array(sql.utf16), n = s.count
        var out: [Statement] = [], delimiter: [UInt16] = [59]
        var start = -1, last = 0, runs = false, i = 0
        func finish() {
            if start >= 0 && runs {
                out.append(Statement(range: NSRange(location: start, length: last - start), text: String(decoding: s[start..<last], as: UTF16.self)))
            }
            start = -1
            runs = false
        }
        while i < n {
            if isSpace(s[i]) { i += 1; continue }
            if s[i...].starts(with: delimiter) { finish(); i += delimiter.count; continue }
            let (t, end) = token(s, i)
            if !runs && t == .word && String(decoding: s[i..<end], as: UTF16.self).uppercased() == "DELIMITER" {
                var j = end
                while j < n && s[j] != 10 { j += 1 }
                let d = String(decoding: s[end..<j], as: UTF16.self).trimmingCharacters(in: .whitespaces)
                if !d.isEmpty { delimiter = Array(d.utf16) }
                start = -1
                i = j + 1
                continue
            }
            if start < 0 { start = i }
            // A comment alone isn't a statement, unless it is one MySQL runs: /*! ... */
            if t != .comment || (i + 2 < n && s[i + 1] == 42 && (s[i + 2] == 33 || s[i + 2] == 77)) { runs = true }
            // A custom delimiter such as END$$ can sit inside what would be one word.
            var stop = end
            if t == .word || t == .number, delimiter != [59] {
                for j in i + 1..<max(end, i + 1) where s[j...].starts(with: delimiter) { stop = j; break }
            }
            last = stop
            i = stop
        }
        finish()
        return out
    }

    /// The statement the cursor is in, or just after.
    static func statement(at cursor: Int, in sql: String) -> Statement? {
        let all = split(sql)
        return all.last { $0.range.location <= cursor } ?? all.first
    }

    static let keywords: Set<String> = Set("""
    ADD ALL ALTER ANALYZE AND AS ASC AUTO_INCREMENT BEFORE BEGIN BETWEEN BIGINT BINARY BIT BLOB BOOLEAN BOTH BY CALL CASCADE CASE CHANGE CHAR CHARACTER CHARSET CHECK \
    COLLATE COLUMN COMMENT COMMIT CONSTRAINT CONVERT CREATE CROSS CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP DATABASE DATABASES DATE DATETIME DECIMAL DECLARE DEFAULT \
    DELETE DELIMITER DESC DESCRIBE DISTINCT DIV DO DOUBLE DROP DUPLICATE EACH ELSE ELSEIF END ENGINE ENUM ESCAPE EVENT EXCEPT EXISTS EXPLAIN FALSE FIRST FLOAT FOR \
    FOREIGN FROM FULL FULLTEXT FUNCTION GENERATED GRANT GROUP HAVING IF IGNORE IN INDEX INNER INSERT INT INTEGER INTERSECT INTERVAL INTO IS ITERATE JOIN JSON KEY KEYS \
    KILL LEADING LEAVE LEFT LIKE LIMIT LOCK LONGBLOB LONGTEXT LOOP MATCH MEDIUMBLOB MEDIUMINT MEDIUMTEXT MODIFY NATURAL NOT NULL NUMERIC OFFSET ON OR ORDER OUTER OVER \
    PARTITION PRIMARY PROCEDURE RANGE RECURSIVE REFERENCES REGEXP RENAME REPEAT REPLACE RESTRICT RETURN RETURNS REVOKE RIGHT RLIKE ROLLBACK ROW ROWS SELECT SET SHOW \
    SIGNED SMALLINT START STORED STRAIGHT_JOIN TABLE TABLES TEMPORARY TEXT THEN TIME TIMESTAMP TINYBLOB TINYINT TINYTEXT TO TRAILING TRANSACTION TRIGGER TRUE TRUNCATE \
    UNION UNIQUE UNLOCK UNSIGNED UNTIL UPDATE USE USING VALUES VARBINARY VARCHAR VIEW VIRTUAL WHEN WHERE WHILE WINDOW WITH XOR YEAR ZEROFILL
    """.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))
}
