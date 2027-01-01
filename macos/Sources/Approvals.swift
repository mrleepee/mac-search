import CryptoKit
import Darwin
import Foundation

/// An AI agent that may ask. It gets nothing by being on the list: every answer is approved by itself.
struct Agent: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    let name: String
    /// Only a hash of the key is kept.
    let key: String
    let added: Date
}

/// What an agent asked for. All of it is the agent's own words.
struct AgentRequest: Identifiable, Sendable, Equatable {
    enum State: Sendable, Equatable { case waiting, approved }
    let id: UUID
    let agent: UUID
    let name, question, reason: String
    let asked: Date
    var state = State.waiting
    /// Seconds until it closes, or until what was approved can no longer be collected.
    var left: TimeInterval = 0
}

/// One line of the history: who asked, and what became of it. Never the question or what was sent.
struct AgentRecord: Codable, Identifiable, Sendable, Equatable {
    enum Outcome: String, Codable, Sendable { case sent, declined, unanswered, left, uncollected, changed, withdrawn, removed }
    let id: UUID
    let name: String
    let date: Date
    var outcome: Outcome
    /// Of the text that was sent.
    var bytes = 0
    var sources = 0
}

/// Holds requests until the user decides. Agents reach it through `AgentServer`, which can ask and collect and nothing else.
final class ApprovalDesk: @unchecked Sendable {
    /// How long a request stays open, in seconds. An agent sees no sooner end than this unless something is approved, so
    /// that it cannot tell a refusal from an empty search or an absent user.
    static let open: TimeInterval = 300
    /// How long approved text waits to be collected.
    static let collectable: TimeInterval = 60
    private static let mostWaiting = 3, mostInHour = 20, mostSessions = 8, mostRecords = 1000
    private static let kept: TimeInterval = 30 * 86400

    enum Ticket: Sendable, Equatable { case receipt(String), busy, unknown, empty }
    enum Collected: Sendable, Equatable { case waiting, closed, text(String, UUID) }

    private struct Grant {
        let text: String
        let sources: Int
        let until: TimeInterval
        let holds: @Sendable () -> Bool
    }
    private struct Item {
        var request: AgentRequest
        let receipt: String
        let session: UUID
        let deadline: TimeInterval
        var grant: Grant?
        /// Nothing will come of it, which the agent learns at the deadline.
        var over = false
        /// Its text is being handed over. Taken back when this is unset before that is done.
        var handing = false
    }

    /// Signalled when something is approved or closed.
    private let condition = NSCondition()
    private var known: [Agent] = []
    private var records: [AgentRecord] = []
    private var items: [Item] = []
    private var sessions: [UUID: UUID] = [:]
    private var asked: [UUID: [TimeInterval]] = [:]
    private var listener: @Sendable () -> Void = {}
    private let folder: URL
    private let clock: @Sendable () -> TimeInterval

    /// The default clock goes on while the Mac sleeps, and does not follow changes of the date.
    init(folder: URL, clock: @escaping @Sendable () -> TimeInterval = { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }) {
        self.folder = folder
        self.clock = clock
        known = Self.read([Agent].self, folder.appendingPathComponent("agents.json")) ?? []
        records = (Self.read([AgentRecord].self, folder.appendingPathComponent("agent-history.json")) ?? []).filter { $0.date.timeIntervalSinceNow > -Self.kept }
    }

    // MARK: For the user

    struct View: Sendable, Equatable {
        var agents: [Agent] = []
        var requests: [AgentRequest] = []
        /// Newest first.
        var history: [AgentRecord] = []
    }

    /// Called, on any thread, when the view changes other than by time passing.
    func onChange(_ listener: @escaping @Sendable () -> Void) { condition.withLock { self.listener = listener } }

    func view() -> View {
        locked {
            let now = clock()
            return View(agents: known, requests: items.filter { !$0.over }.map { item in
                var request = item.request
                request.left = max(0, (item.grant?.until ?? item.deadline) - now)
                return request
            }, history: records.reversed())
        }
    }

    /// The new agent and its key, which is not kept.
    func add(_ name: String) throws -> (Agent, String) {
        let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let shown = Source.clean(name.trimmed.capped(60)).trimmed
        let agent = Agent(id: UUID(), name: shown.isEmpty ? "Agent" : shown, key: Self.hash(key), added: Date())
        try locked {
            try save(known + [agent], "agents.json")
            known.append(agent)
        }
        tell()
        return (agent, key)
    }

    func remove(_ agent: UUID) throws {
        try locked {
            // Closed first, whether or not the list can be saved.
            sessions = sessions.filter { $0.value != agent }
            for item in items where item.request.agent == agent && !item.over { record(item, .removed) }
            items.removeAll { $0.request.agent == agent }
            known.removeAll { $0.id == agent }
            condition.broadcast()
            try save(known, "agents.json")
        }
        tell()
    }

    /// Lets the agent that asked collect `text`, once, as long as `holds` is true at that moment. False when the request has closed.
    func approve(_ id: UUID, text: String, sources: Int, holds: @escaping @Sendable () -> Bool) -> Bool {
        let done = locked {
            guard let at = items.firstIndex(where: { $0.request.id == id && !$0.over && $0.grant == nil }) else { return false }
            items[at].grant = Grant(text: text, sources: sources, until: clock() + Self.collectable, holds: holds)
            items[at].request.state = .approved
            condition.broadcast()
            return true
        }
        tell()
        return done
    }

    func decline(_ id: UUID) {
        locked {
            guard let at = items.firstIndex(where: { $0.request.id == id && (!$0.over || $0.handing) }) else { return }
            if items[at].handing { return items[at].handing = false }
            end(at, items[at].grant == nil ? .declined : .withdrawn)
        }
        tell()
    }

    /// Takes back everything that was approved and not yet collected.
    func withdraw() {
        locked {
            for at in items.indices {
                items[at].handing = false
                if items[at].grant != nil { end(at, .withdrawn) }
            }
        }
        tell()
    }

    func clearHistory() throws {
        try locked {
            try save([AgentRecord](), "agent-history.json")
            records = []
        }
        tell()
    }

    // MARK: For agents

    func knows(_ key: String) -> Bool {
        let hash = Self.hash(key)
        return locked { known.contains { $0.key == hash } }
    }

    func isOpen(_ session: UUID) -> Bool { locked { sessions[session] != nil } }

    /// A session of the agent that has this key. nil for anyone else, and when it has too many.
    func begin(_ key: String) -> UUID? {
        let hash = Self.hash(key)
        return locked {
            guard let agent = known.first(where: { $0.key == hash }), sessions.values.count(where: { $0 == agent.id }) < Self.mostSessions else { return nil }
            let session = UUID()
            sessions[session] = agent.id
            return session
        }
    }

    /// Requests end with the session that made them.
    func finish(_ session: UUID) {
        locked {
            sessions[session] = nil
            for item in items where item.session == session && !item.over { record(item, .left) }
            items.removeAll { $0.session == session }
        }
        tell()
    }

    func ask(_ session: UUID, question: String, reason: String) -> Ticket {
        let question = Source.clean(question.capped(1000)).trimmed, reason = Source.clean(reason.capped(500)).trimmed
        guard !question.isEmpty else { return .empty }
        let ticket = locked { () -> Ticket in
            guard let id = sessions[session], let agent = known.first(where: { $0.id == id }) else { return .unknown }
            if let same = items.first(where: { $0.session == session && $0.request.question == question && $0.grant == nil }) { return .receipt(same.receipt) }
            let now = clock(), recent = asked[id, default: []].filter { $0 > now - 3600 }
            guard items.count(where: { $0.request.agent == id }) < Self.mostWaiting, recent.count < Self.mostInHour else { return .busy }
            asked[id] = recent + [now]
            let request = AgentRequest(id: UUID(), agent: id, name: agent.name, question: question, reason: reason, asked: Date())
            let item = Item(request: request, receipt: UUID().uuidString.lowercased(), session: session, deadline: now + Self.open)
            items.append(item)
            return .receipt(item.receipt)
        }
        tell()
        return ticket
    }

    /// The approved text, once. Waits up to `wait` seconds for a decision while `present` says that the agent is still there.
    func collect(_ session: UUID, _ receipt: String, wait: TimeInterval = 0, present: () -> Bool = { true }) -> Collected {
        let end = clock() + wait
        condition.lock()
        while true {
            sweep()
            guard let at = items.firstIndex(where: { $0.receipt == receipt && $0.session == session }) else {
                condition.unlock()
                return .closed
            }
            if let grant = items[at].grant {
                // Taken before anything else, so that nobody can collect it twice.
                items[at].grant = nil
                items[at].over = true
                items[at].handing = true
                let item = items[at]
                condition.unlock()
                let here = present(), holds = here && grant.holds()
                condition.lock()
                let now = items.firstIndex { $0.receipt == receipt }, gone = now == nil, taken = now.map { !items[$0].handing } ?? false
                if let now { items[now].handing = false }
                var result: Collected?
                if holds, !gone, !taken {
                    items.removeAll { $0.receipt == receipt }
                    result = .text(grant.text, record(item, .sent, bytes: grant.text.utf8.count, sources: grant.sources))
                } else {
                    record(item, gone ? .removed : taken ? .withdrawn : here ? .changed : .uncollected)
                    if !here { result = .waiting }
                }
                condition.unlock()
                tell()
                if let result { return result }
                // An answer now, sooner than without an approval, would tell the agent that there was one.
                condition.lock()
                continue
            }
            guard clock() < end else {
                condition.unlock()
                return .waiting
            }
            condition.unlock()
            let here = present()
            condition.lock()
            guard here else {
                condition.unlock()
                return .waiting
            }
            // Something may have been approved while it was unlocked, so only for a moment.
            _ = condition.wait(until: Date().addingTimeInterval(0.1))
        }
    }

    /// The text could not be handed over after all.
    func lost(_ record: UUID) {
        locked {
            guard let at = records.firstIndex(where: { $0.id == record }) else { return }
            records[at].outcome = .uncollected
            try? save(records, "agent-history.json")
        }
        tell()
    }

    // MARK: Inside. All of these are called with the lock held.

    private func locked<T>(_ work: () throws -> T) rethrows -> T {
        try condition.withLock {
            sweep()
            return try work()
        }
    }

    private func tell() { condition.withLock { listener }() }

    /// Ends what has run out of time.
    private func sweep() {
        let now = clock()
        for at in items.indices {
            if let grant = items[at].grant { if grant.until <= now { end(at, .uncollected) } }
            else if !items[at].over, items[at].deadline <= now { end(at, .unanswered) }
        }
        items.removeAll { $0.over && !$0.handing && $0.deadline <= now }
    }

    private func end(_ at: Int, _ outcome: AgentRecord.Outcome) {
        items[at].grant = nil
        items[at].over = true
        record(items[at], outcome)
    }

    @discardableResult
    private func record(_ item: Item, _ outcome: AgentRecord.Outcome, bytes: Int = 0, sources: Int = 0) -> UUID {
        let record = AgentRecord(id: UUID(), name: item.request.name, date: Date(), outcome: outcome, bytes: bytes, sources: sources)
        records = Array((records + [record]).filter { $0.date.timeIntervalSinceNow > -Self.kept }.suffix(Self.mostRecords))
        try? save(records, "agent-history.json")
        return record.id
    }

    private static func hash(_ key: String) -> String { SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() }

    private static func read<T: Decodable>(_ type: T.Type, _ file: URL) -> T? { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(type, from: $0) } }

    private func save(_ value: some Encodable, _ name: String) throws {
        let files = FileManager.default, file = folder.appendingPathComponent(name)
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: file, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// Lets agents on this Mac reach the desk, through a socket that only this user can open. There is no way to approve through it.
///
/// One JSON object a line each way. The first line is `{"key":…}`. Then `{"ask":…,"reason":…}` gives a receipt,
/// and `{"collect":receipt}` gives what was approved.
final class AgentServer: @unchecked Sendable {
    private static let mostConnections = 24, mostBytes = 8192
    /// Shorter than agents wait for a tool.
    static let wait: TimeInterval = 20

    private let desk: ApprovalDesk
    private let path: String
    private let queue = DispatchQueue(label: "mac-search.agents")
    // Used only on `queue`.
    private var source: (any DispatchSourceRead)?
    private var connections = 0
    private var open: [UUID: Int32] = [:]

    struct Failure: LocalizedError { let errorDescription: String? }

    init(_ desk: ApprovalDesk, path: String) {
        self.desk = desk
        self.path = path
    }

    func start() throws { try queue.sync { if source == nil { try listen() } } }

    func stop() {
        queue.sync {
            guard let source else { return }
            source.cancel()
            self.source = nil
            unlink(path)
            for file in open.values { shutdown(file, SHUT_RDWR) }
        }
    }

    /// Hangs up on agents that were removed.
    func prune() { queue.sync { for (session, file) in open where !desk.isOpen(session) { shutdown(file, SHUT_RDWR) } } }

    private static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let room = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < room else { throw Failure(errorDescription: "The home folder’s path is too long for agents to connect.") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return address
    }

    private static func call(_ path: String, _ work: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = try address(path)
        return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { work($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    }

    private func listen() throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try Self.address(path)
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw Failure(errorDescription: "Agents cannot connect: \(String(cString: strerror(errno))).") }
        let taken = try Self.call(path) { connect(probe, $0, $1) } == 0
        close(probe)
        // Two copies would each hold half of the requests.
        guard !taken else { throw Failure(errorDescription: "Another copy of Mac Search is already open and answers agents. Quit it, then open this one again.") }
        unlink(path)
        let file = socket(AF_UNIX, SOCK_STREAM, 0)
        guard file >= 0, try Self.call(path, { bind(file, $0, $1) }) == 0, chmod(path, 0o600) == 0, Darwin.listen(file, 16) == 0 else {
            let reason = String(cString: strerror(errno))
            close(file)
            throw Failure(errorDescription: "Agents cannot connect: \(reason).")
        }
        _ = fcntl(file, F_SETFD, FD_CLOEXEC)
        _ = fcntl(file, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: file, queue: queue)
        source.setEventHandler { [weak self] in self?.accept(from: file) }
        source.setCancelHandler { close(file) }
        source.resume()
        self.source = source
    }

    private func accept(from listener: Int32) {
        while true {
            let file = Darwin.accept(listener, nil, nil)
            guard file >= 0 else { return }
            var user = uid_t.max, group = gid_t.max
            guard getpeereid(file, &user, &group) == 0, user == getuid(), connections < Self.mostConnections else {
                close(file)
                continue
            }
            var on: Int32 = 1
            // Fails when the other side has already gone. Writing to it would then end this app.
            guard setsockopt(file, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                close(file)
                continue
            }
            connections += 1
            _ = fcntl(file, F_SETFD, FD_CLOEXEC)
            // It is as the listener was.
            _ = fcntl(file, F_SETFL, 0)
            Self.limit(file, SO_SNDTIMEO, 5)
            Self.limit(file, SO_RCVTIMEO, 5)
            Thread.detachNewThread { [self] in
                serve(file)
                close(file)
                queue.async { self.connections -= 1 }
            }
        }
    }

    private static func limit(_ file: Int32, _ option: Int32, _ seconds: Int) {
        var time = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(file, SOL_SOCKET, option, &time, socklen_t(MemoryLayout<timeval>.size))
    }

    private func serve(_ file: Int32) {
        var buffer = Data()
        func line() -> [String: Any]? {
            while true {
                if let end = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<end])
                    buffer = Data(buffer[buffer.index(after: end)...])
                    return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
                }
                guard buffer.count < Self.mostBytes else { return nil }
                var bytes = [UInt8](repeating: 0, count: 4096)
                let count = read(file, &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return nil }
                buffer.append(contentsOf: bytes[..<count])
            }
        }
        func say(_ fields: [String: String]) -> Bool {
            guard var data = try? JSONSerialization.data(withJSONObject: fields) else { return false }
            data.append(10)
            return data.withUnsafeBytes { bytes in
                var at = 0
                while at < bytes.count {
                    let count = write(file, bytes.baseAddress! + at, bytes.count - at)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { return false }
                    at += count
                }
                return true
            }
        }
        func present() -> Bool {
            var byte: UInt8 = 0
            let count = recv(file, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
            return count > 0 || (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR))
        }

        guard let hello = line() else { return }
        guard let key = hello["key"] as? String, let session = desk.begin(key) else {
            _ = say(["state": (hello["key"] as? String).map(desk.knows) == true ? "busy" : "unknown"])
            return
        }
        queue.sync { open[session] = file }
        defer {
            // Before the number is closed and used for something else.
            _ = queue.sync { open.removeValue(forKey: session) }
            desk.finish(session)
        }
        // From here on it may be quiet for as long as it likes.
        Self.limit(file, SO_RCVTIMEO, 0)
        guard say(["state": "ready"]) else { return }
        while let message = line() {
            let reply: [String: String]
            if let question = message["ask"] as? String {
                switch desk.ask(session, question: question, reason: message["reason"] as? String ?? "") {
                case .receipt(let receipt): reply = ["state": "waiting", "receipt": receipt]
                case .busy: reply = ["state": "busy"]
                case .empty: reply = ["state": "empty"]
                case .unknown:
                    _ = say(["state": "unknown"])
                    return
                }
            } else if let receipt = message["collect"] as? String {
                switch desk.collect(session, receipt, wait: Self.wait, present: present) {
                case .waiting: reply = ["state": "waiting"]
                case .closed: reply = ["state": "closed"]
                case .text(let text, let record):
                    guard say(["state": "approved", "text": text]) else { return desk.lost(record) }
                    continue
                }
            } else { return }
            guard say(reply) else { return }
        }
    }
}
