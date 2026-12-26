import CryptoKit
import Foundation
import Security

typealias Bytes = [UInt8]

struct DBError: LocalizedError {
    var code = 0
    var message: String
    var errorDescription: String? { code == 0 ? message : "\(message) (MySQL error \(code))" }
}

struct Login: Equatable {
    var host = "127.0.0.1"
    var port = 3306
    var user = "root"
    var password = ""
    var database = ""
}

/// One MySQL connection. Every call blocks, so use it from a background queue (see `Session`).
final class Connection {
    /// `.app` sessions run SQL this app builds; `.script` sessions run the user's own SQL and keep the server's modes.
    enum Purpose { case app, script }

    let login: Login
    private(set) var threadID: UInt32 = 0
    private(set) var version = ""
    private(set) var status: UInt16 = 0
    var inTransaction: Bool { status & 1 != 0 }

    private var fd: Int32 = -1
    private var buf = UnsafeMutableRawPointer.allocate(byteCount: 1 << 16, alignment: 16)
    private var cap = 1 << 16
    private var head = 0
    private var tail = 0
    private var joined = UnsafeMutableRawBufferPointer(start: nil, count: 0)
    private var seq: UInt8 = 0

    init(_ login: Login, purpose: Purpose) throws {
        self.login = login
        try open()
        try authenticate(foundRows: purpose == .app)
        setReadTimeout(0)
        var setup = "SET NAMES utf8mb4"
        if purpose == .app { setup += ", SESSION sql_mode = REPLACE(@@sql_mode, 'NO_BACKSLASH_ESCAPES', '')" }
        try query(setup)
    }

    deinit {
        close()
        buf.deallocate()
        joined.deallocate()
    }

    func close() {
        guard fd >= 0 else { return }
        seq = 0
        try? send([1])
        drop()
    }

    private func drop() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }

    /// Unblocks a stuck read from another thread.
    func abort() { if fd >= 0 { shutdown(fd, SHUT_RDWR) } }

    /// False once the server has hung up. An idle server never sends anything, so readable means closed.
    var isAlive: Bool {
        guard fd >= 0 else { return false }
        if tail > head { return false }
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&p, 1, 0) == 0
    }

    // MARK: Socket

    private func open() throws {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        let rc = getaddrinfo(login.host, String(login.port), &hints, &list)
        guard rc == 0 else { throw DBError(message: "Can't find host \(login.host): \(String(cString: gai_strerror(rc)))") }
        defer { freeaddrinfo(list) }
        var reason = "no address"
        var next = list
        while let a = next?.pointee {
            next = a.ai_next
            let s = socket(a.ai_family, a.ai_socktype, a.ai_protocol)
            if s < 0 { reason = String(cString: strerror(errno)); continue }
            var on: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
            setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &on, 4)
            setsockopt(s, SOL_SOCKET, SO_KEEPALIVE, &on, 4)
            _ = fcntl(s, F_SETFL, O_NONBLOCK)
            var err: Int32 = 0
            if connect(s, a.ai_addr, a.ai_addrlen) != 0 {
                err = errno
                if err == EINPROGRESS {
                    var p = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
                    var n = socklen_t(4)
                    if poll(&p, 1, 10_000) == 0 { err = ETIMEDOUT } else { getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &n) }
                }
            }
            if err == 0 {
                _ = fcntl(s, F_SETFL, 0)
                fd = s
                setReadTimeout(10)
                return
            }
            reason = String(cString: strerror(err))
            Darwin.close(s)
        }
        throw DBError(message: "Can't connect to \(login.host):\(login.port): \(reason)")
    }

    private func setReadTimeout(_ seconds: Int) {
        var t = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
    }

    private func lost(_ why: String) -> DBError {
        drop()
        return DBError(message: "Lost connection to MySQL: \(why)")
    }

    private func send(_ payload: Bytes) throws {
        var at = 0
        repeat {
            let n = min(payload.count - at, 0xFFFFFF)
            let header: Bytes = [UInt8(n & 255), UInt8(n >> 8 & 255), UInt8(n >> 16), seq]
            seq &+= 1
            try write(header[...])
            try write(payload[at..<at + n])
            at += n
            if n < 0xFFFFFF { break }
        } while true
    }

    private func write(_ part: ArraySlice<UInt8>) throws {
        try part.withUnsafeBytes { p in
            var at = 0
            while at < p.count {
                let n = Darwin.send(fd, p.baseAddress! + at, p.count - at, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw lost(String(cString: strerror(errno)))
                }
                at += n
            }
        }
    }

    private func need(_ n: Int) throws {
        if tail - head >= n { return }
        if head == tail { head = 0; tail = 0 }
        if head + n > cap {
            if n > cap {
                cap = max(n, cap * 2)
                let bigger = UnsafeMutableRawPointer.allocate(byteCount: cap, alignment: 16)
                bigger.copyMemory(from: buf + head, byteCount: tail - head)
                buf.deallocate()
                buf = bigger
            } else {
                memmove(buf, buf + head, tail - head)
            }
            tail -= head
            head = 0
        }
        while tail - head < n {
            let r = recv(fd, buf + tail, cap - tail, 0)
            if r > 0 { tail += r; continue }
            if r < 0 && errno == EINTR { continue }
            throw lost(r == 0 ? "the server closed it" : errno == EAGAIN ? "no answer in time" : String(cString: strerror(errno)))
        }
    }

    /// The next packet. The pointer is valid until the next call.
    private func packet() throws -> UnsafeRawBufferPointer {
        func part() throws -> UnsafeRawBufferPointer {
            try need(4)
            let h = (buf + head).assumingMemoryBound(to: UInt8.self)
            let n = Int(h[0]) | Int(h[1]) << 8 | Int(h[2]) << 16
            seq = h[3] &+ 1
            try need(4 + n)
            defer { head += 4 + n }
            return UnsafeRawBufferPointer(start: buf + head + 4, count: n)
        }
        let first = try part()
        if first.count < 0xFFFFFF { return first }
        var whole = Bytes(first)
        while true {
            let more = try part()
            whole.append(contentsOf: more)
            if more.count < 0xFFFFFF { break }
        }
        joined.deallocate()
        joined = .allocate(byteCount: whole.count, alignment: 16)
        joined.copyBytes(from: whole)
        return UnsafeRawBufferPointer(joined)
    }

    // MARK: Sign-in

    private func authenticate(foundRows: Bool) throws {
        var r = Reader(try packet())
        let proto = try r.u8()
        if proto == 0xFF { throw serverError(&r) }
        guard proto == 10 else { throw DBError(message: "This is not a MySQL server this app can use") }
        version = String(decoding: try r.untilNul(), as: UTF8.self)
        threadID = UInt32(try r.int(4))
        var nonce = try r.take(8)
        _ = try r.take(1 + 2 + 1 + 2 + 2)
        let n = Int(try r.u8())
        _ = try r.take(10)
        nonce += try r.take(max(13, n - 8)).dropLast()
        var plugin = String(decoding: (try? r.untilNul()) ?? [], as: UTF8.self)
        if plugin.isEmpty { plugin = "mysql_native_password" }

        // LONG_PASSWORD, LONG_FLAG, PROTOCOL_41, TRANSACTIONS, SECURE_CONNECTION, MULTI_RESULTS, PLUGIN_AUTH
        var caps: UInt32 = 0x1 | 0x4 | 0x200 | 0x2000 | 0x8000 | 0x20000 | 0x80000
        if foundRows { caps |= 0x2 }
        if !login.database.isEmpty { caps |= 0x8 }
        var out = Bytes()
        for v in [caps, 1 << 30] { for s in 0..<4 { out.append(UInt8(v >> (8 * UInt32(s)) & 255)) } }
        out.append(45)
        out += Bytes(repeating: 0, count: 23)
        out += Bytes(login.user.utf8) + [0]
        let answer = scramble(plugin, nonce)
        out.append(UInt8(answer.count))
        out += answer
        if !login.database.isEmpty { out += Bytes(login.database.utf8) + [0] }
        out += Bytes(plugin.utf8) + [0]
        try send(out)

        while true {
            var r = Reader(try packet())
            switch try r.u8() {
            case 0x00: return
            case 0xFF: throw serverError(&r)
            case 0xFE:
                plugin = String(decoding: try r.untilNul(), as: UTF8.self)
                nonce = r.rest()
                if nonce.last == 0 { nonce.removeLast() }
                guard ["mysql_native_password", "caching_sha2_password", "sha256_password"].contains(plugin) else {
                    throw DBError(message: "This account signs in with \(plugin), which this app doesn't support")
                }
                try send(scramble(plugin, nonce))
            case 0x01:
                let more = r.rest()
                if more == [3] { continue }
                if more == [4] { try send([2]); continue }
                try send(try rsa(pem: more, nonce: nonce))
            default: throw DBError(message: "Unexpected answer while signing in")
            }
        }
    }

    private func scramble(_ plugin: String, _ nonce: Bytes) -> Bytes {
        let pw = Bytes(login.password.utf8)
        if plugin == "sha256_password" { return pw.isEmpty ? [0] : [1] }
        if pw.isEmpty { return [] }
        if plugin == "caching_sha2_password" {
            let a = Bytes(SHA256.hash(data: pw))
            let b = Bytes(SHA256.hash(data: Bytes(SHA256.hash(data: a)) + nonce))
            return zip(a, b).map { $0 ^ $1 }
        }
        let a = Bytes(Insecure.SHA1.hash(data: pw))
        let b = Bytes(Insecure.SHA1.hash(data: nonce + Bytes(Insecure.SHA1.hash(data: a))))
        return zip(a, b).map { $0 ^ $1 }
    }

    /// The password, encrypted with the server's public key. Used when the server hasn't cached this account yet.
    private func rsa(pem: Bytes, nonce: Bytes) throws -> Bytes {
        let body = String(decoding: pem, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: body, options: .ignoreUnknownCharacters), !nonce.isEmpty,
              // The key sits in the BIT STRING after the algorithm header.
              let oid = der.range(of: Data([0x05, 0x00, 0x03])) else { throw DBError(message: "The server sent an unreadable public key") }
        var at = oid.upperBound
        guard at < der.endIndex else { throw DBError(message: "The server sent an unreadable public key") }
        at += der[at] & 0x80 != 0 ? 1 + Int(der[at] & 0x7F) : 1
        at += 1
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard at < der.endIndex, let key = SecKeyCreateWithData(der[at...] as CFData, attrs, nil) else {
            throw DBError(message: "The server sent an unreadable public key")
        }
        let plain = (Bytes(login.password.utf8) + [0]).enumerated().map { $1 ^ nonce[$0 % nonce.count] }
        guard let sealed = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, Data(plain) as CFData, nil) else {
            throw DBError(message: "Can't encrypt the password for this server")
        }
        return Bytes(sealed as Data)
    }

    private func serverError(_ r: inout Reader) -> DBError {
        let code = Int((try? r.int(2)) ?? 0)
        var text = r.rest()
        if text.first == UInt8(ascii: "#") { text.removeFirst(min(6, text.count)) }
        return DBError(code: code, message: String(decoding: text, as: UTF8.self))
    }

    // MARK: Queries

    struct Outcome {
        var result: ResultSet?
        var affected = 0
        var insertID: UInt64 = 0
        var warnings = 0
        var info = ""
        var truncated = false
    }

    /// Runs one statement. `CALL` can give several outcomes.
    /// With `onBatch`, rows are handed over about 1 MB at a time instead of being kept.
    @discardableResult
    func query(_ sql: String, maxRows: Int = .max, maxBytes: Int = 1 << 29, onBatch: ((ResultSet) throws -> Void)? = nil) throws -> [Outcome] {
        try query(Bytes(sql.utf8)[...], maxRows: maxRows, maxBytes: maxBytes, onBatch: onBatch)
    }

    @discardableResult
    func query(_ sql: ArraySlice<UInt8>, maxRows: Int = .max, maxBytes: Int = 1 << 29, onBatch: ((ResultSet) throws -> Void)? = nil) throws -> [Outcome] {
        guard fd >= 0 else { throw DBError(message: "Not connected to MySQL") }
        seq = 0
        try send([3] + sql)
        var all: [Outcome] = []
        repeat {
            var r = Reader(try packet())
            var out = Outcome()
            switch r.first {
            case 0x00:
                _ = try r.u8()
                out.affected = Int(truncatingIfNeeded: try r.lenenc())
                out.insertID = try r.lenenc()
                status = UInt16(try r.int(2))
                out.warnings = Int(try r.int(2))
                out.info = String(decoding: r.rest(), as: UTF8.self)
            case 0xFF:
                _ = try r.u8()
                throw serverError(&r)
            case 0xFB:
                throw lost("LOAD DATA LOCAL is not supported")
            default:
                let set = ResultSet(try readColumns(Int(try r.lenenc())))
                out.result = set
                out.truncated = try readRows(set, sql, maxRows, maxBytes, onBatch)
            }
            all.append(out)
        } while status & 8 != 0
        return all
    }

    /// The rows of a single `SELECT` or `SHOW`.
    func rows(_ sql: String) throws -> ResultSet {
        try query(sql).first?.result ?? ResultSet([])
    }

    private func readColumns(_ n: Int) throws -> [Column] {
        var columns: [Column] = []
        for _ in 0..<n {
            var r = Reader(try packet())
            func text() throws -> String { String(decoding: try r.take(Int(try r.lenenc())), as: UTF8.self) }
            _ = try text(); _ = try text(); _ = try text(); _ = try text()
            let name = try text()
            _ = try text()
            _ = try r.lenenc()
            let charset = Int(try r.int(2))
            _ = try r.int(4)
            columns.append(Column(name: name, type: try r.u8(), charset: charset))
        }
        _ = try packet()
        return columns
    }

    private func readRows(_ set: ResultSet, _ sql: ArraySlice<UInt8>, _ maxRows: Int, _ maxBytes: Int, _ onBatch: ((ResultSet) throws -> Void)?) throws -> Bool {
        var truncated = false
        while true {
            let p = try packet()
            if p.count < 9 && p.first == 0xFE {
                var r = Reader(p)
                _ = try r.int(3)
                status = UInt16(try r.int(2))
                break
            }
            if p.first == 0xFF {
                var r = Reader(p)
                _ = try r.u8()
                let e = serverError(&r)
                status &= ~8
                if truncated && e.code == 1317 { break }
                throw e
            }
            if truncated { continue }
            if set.count >= maxRows || set.byteCount >= maxBytes {
                truncated = true
                // Stop the server early, but only for plain reads: a CALL may still have work to do.
                if ["SELECT", "WITH", "TABLE", "VALUES"].contains(SQL.firstWord(String(decoding: sql, as: UTF8.self))) { try? Connection.kill(login, threadID) }
                continue
            }
            try set.append(packet: p)
            if let onBatch, set.byteCount > 1 << 20 {
                do { try onBatch(set) } catch { drop(); throw error }
                set.removeAll()
            }
        }
        if let onBatch, set.count > 0 { try onBatch(set); set.removeAll() }
        return truncated
    }

    static func kill(_ login: Login, _ id: UInt32) throws {
        try Connection(login, purpose: .app).query("KILL QUERY \(id)")
    }
}

/// Reads fields from one packet and refuses to run past its end.
struct Reader {
    private let p: UnsafeRawBufferPointer
    private var at = 0
    init(_ p: UnsafeRawBufferPointer) { self.p = p }
    var first: UInt8? { at < p.count ? p[at] : nil }

    private func check(_ n: Int) throws {
        guard n >= 0, n <= p.count - at else { throw DBError(message: "Broken packet from the server") }
    }
    mutating func u8() throws -> UInt8 { UInt8(try int(1)) }
    mutating func int(_ n: Int) throws -> UInt64 {
        try check(n)
        var v: UInt64 = 0
        for i in 0..<n { v |= UInt64(p[at + i]) << UInt64(8 * i) }
        at += n
        return v
    }
    mutating func lenenc() throws -> UInt64 {
        let b = try u8()
        switch b {
        case 0xFC: return try int(2)
        case 0xFD: return try int(3)
        case 0xFE: return try int(8)
        default: return UInt64(b)
        }
    }
    mutating func take(_ n: Int) throws -> Bytes {
        try check(n)
        defer { at += n }
        return Bytes(p[at..<at + n])
    }
    mutating func untilNul() throws -> Bytes {
        guard let end = p[at...].firstIndex(of: 0) else { throw DBError(message: "Broken packet from the server") }
        defer { at = end + 1 }
        return Bytes(p[at..<end])
    }
    mutating func rest() -> Bytes {
        defer { at = p.count }
        return Bytes(p[at...])
    }
}
