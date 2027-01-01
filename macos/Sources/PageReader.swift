import Foundation

/// What the app asks the `DocumentReader` helper, one JSON object per line.
struct PageJob: Codable, Sendable {
    let path: String
    /// false: take the text stored in a PDF. true: recognise the text on pages that have none.
    let scan: Bool
    /// The first page to read, counting from 1.
    let from: Int
}

/// What the helper answers: a line per page, then one with `end`.
struct PageReply: Codable, Sendable {
    enum End: String, Codable, Sendable {
        case read
        /// Some pages have no text of their own, so they need recognition.
        case scan
        case locked, failed
        /// The helper crashed or hung on this file.
        case crashed
        /// The helper could not be started at all. Nothing is wrong with the file.
        case unavailable
    }
    var page: Int?
    /// nil when recognition of this page is starting.
    var text: String?
    var end: End?
}

/// Runs the helper. Broken PDFs can crash or hang Apple's reader, so it runs apart from the app.
final class PageReader: @unchecked Sendable {
    private let executable: URL
    /// How long one page may take, in seconds.
    private let patience: Double
    private let queue = DispatchQueue(label: "mac-search.pages", qos: .utility)
    private let lock = NSLock()
    /// Guarded by `lock`.
    private var process: Process?
    // Used only on `queue`.
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffer = Data()
    private var jobs = 0

    init(executable: URL, patience: Double = 120) {
        self.executable = executable
        self.patience = patience
    }

    deinit { try? input?.close() }

    func read(_ job: PageJob) -> AsyncStream<PageReply> {
        let (stream, feed) = AsyncStream.makeStream(of: PageReply.self)
        let dropped = Dropped()
        feed.onTermination = { _ in dropped.set() }
        queue.async { [self] in
            if !dropped.isSet { run(job, into: feed) }
            feed.finish()
        }
        return stream
    }

    /// Whether anyone still wants the answer.
    private final class Dropped: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    /// Give up on the current file. The next one gets a new helper.
    func stop() {
        lock.withLock { if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    }

    private func run(_ job: PageJob, into feed: AsyncStream<PageReply>.Continuation) {
        // A fresh helper now and then gives back whatever memory the last one held on to.
        if jobs >= 50 { disconnect() }
        jobs += 1
        // An idle helper may have been stopped since its last job. That is not this file's fault, so ask again once.
        let reused = input != nil
        if !answer(job, into: feed), !reused || !answer(job, into: feed) { feed.yield(PageReply(end: .crashed)) }
    }

    /// false when the helper went before its first answer.
    private func answer(_ job: PageJob, into feed: AsyncStream<PageReply>.Continuation) -> Bool {
        if input == nil {
            do { try connect() } catch {
                feed.yield(PageReply(end: .unavailable))
                return true
            }
        }
        var started = false
        if (try? input?.write(contentsOf: JSONEncoder().encode(job) + Data("\n".utf8))) != nil {
            while let reply = next() {
                started = true
                if case .terminated = feed.yield(reply) { break }
                if reply.end != nil { return true }
            }
        }
        disconnect()
        if started { feed.yield(PageReply(end: .crashed)) }
        return started
    }

    /// nil when the helper has gone.
    private func next() -> PageReply? {
        let watchdog = DispatchWorkItem { [weak self] in self?.stop() }
        DispatchQueue.global().asyncAfter(deadline: .now() + patience, execute: watchdog)
        defer { watchdog.cancel() }
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<end])
                buffer = Data(buffer[buffer.index(after: end)...])
                return try? JSONDecoder().decode(PageReply.self, from: line)
            }
            guard let more = output?.availableData, !more.isEmpty else { return nil }
            buffer.append(more)
        }
    }

    private func connect() throws {
        let process = Process(), requests = Pipe(), answers = Pipe()
        process.executableURL = executable
        process.standardInput = requests
        process.standardOutput = answers
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .utility
        // Writing after the helper has gone must be an error, not a fatal signal.
        _ = fcntl(requests.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        lock.withLock { self.process = process }
        input = requests.fileHandleForWriting
        output = answers.fileHandleForReading
    }

    private func disconnect() {
        stop()
        lock.withLock { process = nil }
        try? input?.close()
        input = nil
        output = nil
        buffer = Data()
        jobs = 0
    }
}
