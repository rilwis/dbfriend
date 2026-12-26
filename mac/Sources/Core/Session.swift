import Foundation

/// A connection with its own background queue. It connects when first used and reconnects after an idle drop.
final class Session {
    /// Writes in progress in the whole app, so that quitting can wait for them.
    static let writes = DispatchGroup()
    /// How many writes have failed, counted on the main thread.
    static var failures = 0

    /// Read and changed on `queue` only, once the session is in use.
    var login: Login
    let purpose: Connection.Purpose
    private let queue = DispatchQueue(label: "dbfriend.session", qos: .userInitiated)
    private let lock = NSLock()
    private var connection: Connection?
    private var closed = false

    init(_ login: Login, purpose: Connection.Purpose = .app) {
        self.login = login
        self.purpose = purpose
    }

    /// Waits for all writes, then says whether they worked.
    static func settle(_ then: @escaping (Bool) -> Void) {
        let before = failures
        writes.notify(queue: .main) { then(failures == before) }
    }

    /// Runs `body` in the background and `then` on the main thread.
    func run<T>(write: Bool = false, _ body: @escaping (Connection) throws -> T, then: @escaping (Result<T, Error>) -> Void) {
        if write { Self.writes.enter() }
        queue.async { [self] in
            let result = Result { try body(try live()) }
            DispatchQueue.main.async {
                if write, case .failure = result { Self.failures += 1 }
                then(result)
                if write { Self.writes.leave() }
            }
        }
    }

    private func live() throws -> Connection {
        if let c = connection {
            if c.isAlive { return c }
            let open = c.inTransaction
            set(nil)
            if open { throw DBError(message: "The connection was lost, so MySQL rolled back your open transaction. Run it again from the start.") }
        }
        if closed { throw DBError(message: "This connection is closed") }
        let c = try Connection(login, purpose: purpose)
        set(c)
        return c
    }

    private func set(_ c: Connection?) { lock.withLock { connection = c } }

    /// Stops the running statement.
    func cancel() {
        guard let c = lock.withLock({ connection }) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            do { try Connection.kill(c.login, c.threadID) } catch { c.abort() }
        }
    }

    /// Closes after queued work is done.
    func close() {
        queue.async { [self] in
            closed = true
            connection?.close()
            set(nil)
        }
    }
}
