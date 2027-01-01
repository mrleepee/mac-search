import Foundation

/// One file or folder found by the engine, with matching lines for a content search.
struct FileHit: Identifiable, Sendable, Equatable {
    struct Line: Sendable, Equatable {
        let number: Int
        let text: String
        /// The page of a PDF or scan. The text is then an extract from it, and `number` is the page too.
        var page: Int? = nil
    }
    let path: String
    let isFolder: Bool
    let size: Int64?
    let modified: Date?
    var lines: [Line] = []

    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { ((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath }
}

struct FileReply: Sendable {
    var hits: [FileHit] = []
    /// The engine stopped before reading every candidate.
    var partial = false
    /// Files whose text is still waiting to be indexed.
    var unread = 0
}

enum FileFailure: LocalizedError, Equatable {
    /// The first index is still being built. Ask again shortly.
    case indexing(String)
    case query(String)
    case engine(String)

    var errorDescription: String? {
        switch self {
        case .indexing(let text), .query(let text), .engine(let text): text
        }
    }
}

/// What to ask the engine, and how to read its answers. One JSON object per line each way.
struct FileRequest: Sendable, Equatable {
    static let limit = 100
    private static let filters: Set<String> = [
        "ext", "type", "kind", "in", "size", "mtime", "modified", "re", "path", "git",
    ]
    private static let contentFilters: Set<String> = ["grep", "content", "regex", "sym", "symbol"]

    let query: String
    /// Text to look for inside files. nil searches names, or whatever `grep:` in the query says.
    let pattern: String?

    /// nil when there is nothing to search for yet.
    init?(_ text: String, contents: Bool) {
        let words = Self.words(text)
        guard !words.isEmpty else { return nil }
        guard contents, !words.contains(where: Self.reads) else {
            query = text
            pattern = nil
            return
        }
        query = words.filter(Self.picks).joined(separator: " ")
        let wanted = words.filter { !Self.picks($0) }.joined(separator: " ")
        // Quotes around the whole text only group it. Any others are part of what to find.
        let inner = wanted.dropFirst().dropLast()
        let quoted = wanted.count > 1 && wanted.hasPrefix("\"") && wanted.hasSuffix("\"") && !inner.contains("\"")
        let sought = quoted ? String(inner) : wanted
        guard !sought.isEmpty else { return nil }
        pattern = sought
    }

    /// The filter name of `name:value` or `!name:value`, else nothing.
    static func key(_ word: String) -> String {
        let word = word.hasPrefix("!") ? word.dropFirst() : word[...]
        return word.contains(":") ? String(word.prefix { $0 != ":" }) : ""
    }

    /// `*.rs`, `!*.rs` and `!test/` pick files. Other stars and brackets may be text to find.
    static func picks(_ word: String) -> Bool {
        filters.contains(key(word)) || word.hasPrefix("*.") || word.hasPrefix("!*.") || (word.hasPrefix("!") && word.hasSuffix("/") && word.count > 2)
    }

    /// `grep:` and the like, which look inside files wherever they are typed.
    static func reads(_ word: String) -> Bool { contentFilters.contains(key(word)) }

    /// Split on spaces outside double quotes, keeping the quotes.
    static func words(_ text: String) -> [String] {
        var words: [String] = [], word = "", quoted = false
        for character in text {
            if character == "\"" { quoted.toggle() }
            if character == " ", !quoted {
                if !word.isEmpty { words.append(word) }
                word = ""
            } else {
                word.append(character)
            }
        }
        return word.isEmpty ? words : words + [word]
    }

    /// `budget`: milliseconds to read files for, in place of the engine's usual quarter of a second.
    func encoded(budget: Int? = nil) throws -> Data {
        var fields: [String: Any] = ["q": query, "limit": Self.limit]
        if let pattern {
            fields["op"] = "grep"
            fields["pattern"] = pattern
        }
        if let budget { fields["budget_ms"] = budget }
        return try JSONSerialization.data(withJSONObject: fields)
    }

    private struct Answer: Decodable {
        struct Hit: Decodable {
            let path, kind: String
            let size: Int64
            let mtime: Double
        }
        struct File: Decodable {
            struct Match: Decodable { let line: Int; let text: String }
            let path: String
            let matches: [Match]
        }
        let ok: Bool
        let error: String?
        let hits: [Hit]?
        let files: [File]?
        let complete: Bool?
        let indexing: Int?
        let full_disk_access: Bool?
    }

    private static func answer(_ data: Data) throws -> Answer {
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else {
            throw FileFailure.engine("File search gave an answer this app does not understand.")
        }
        if answer.ok { return answer }
        let message = answer.error ?? "File search failed."
        throw message.hasPrefix("indexing:") ? FileFailure.indexing(message) : FileFailure.query(message)
    }

    static func reply(_ data: Data) throws -> FileReply {
        let answer = try answer(data)
        var reply = FileReply()
        reply.hits = (answer.hits ?? []).map {
            FileHit(path: $0.path, isFolder: $0.kind == "dir", size: $0.size, modified: Date(timeIntervalSince1970: $0.mtime))
        }
        reply.hits += (answer.files ?? []).map { file in
            let about = try? FileManager.default.attributesOfItem(atPath: file.path)
            return FileHit(path: file.path, isFolder: false, size: (about?[.size] as? NSNumber)?.int64Value,
                           modified: about?[.modificationDate] as? Date,
                           lines: file.matches.map { .init(number: $0.line, text: String($0.text.prefix(400))) })
        }
        reply.partial = answer.complete == false
        reply.unread = answer.indexing ?? 0
        return reply
    }

    static let status = Data(#"{"op":"status"}"#.utf8)
    /// Whether the engine can read protected folders.
    static func fullDiskAccess(_ data: Data) throws -> Bool { try answer(data).full_disk_access ?? true }
}

/// A connection to the search engine: the bundled `fsearch stdio`, which starts the shared
/// background indexer when it isn't running. Requests are answered one at a time, in order.
final class FileClient: @unchecked Sendable {
    private let executable: URL
    private let queue = DispatchQueue(label: "mac-search.files", qos: .userInteractive)
    // Used only on `queue`.
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var buffer = Data()

    init(executable: URL) { self.executable = executable }

    deinit { try? input?.close() }

    func send(_ request: Data) async throws -> Data {
        try await onQueue { [self] in
            do {
                return try exchange(request)
            } catch {
                // The indexer may have been restarted or upgraded. Connect again once.
                disconnect()
                return try exchange(request)
            }
        }
    }

    func answer(_ request: FileRequest, budget: Int?) async throws -> FileReply {
        try FileRequest.reply(await send(request.encoded(budget: budget)))
    }

    /// Stop the background indexer. The next request starts it again.
    func stop() async throws {
        try await onQueue { [self] in
            disconnect()
            let stop = Process()
            stop.executableURL = executable
            stop.arguments = ["stop"]
            try stop.run()
            stop.waitUntilExit()
            guard stop.terminationStatus == 0 else { throw FileFailure.engine("Could not restart file search.") }
        }
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in
            queue.async { done.resume(with: Result(catching: work)) }
        }
    }

    private func disconnect() {
        try? input?.close()
        process = nil
        input = nil
        output = nil
        buffer = Data()
    }

    private func connect() throws {
        let process = Process(), requests = Pipe(), answers = Pipe()
        process.executableURL = executable
        process.arguments = ["stdio"]
        process.standardInput = requests
        process.standardOutput = answers
        process.standardError = FileHandle.nullDevice
        // Writing after the engine has gone must be an error, not a fatal signal.
        _ = fcntl(requests.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch { throw FileFailure.engine("Could not start file search. Rebuild the app with macos/build.sh.") }
        self.process = process
        input = requests.fileHandleForWriting
        output = answers.fileHandleForReading
    }

    private func exchange(_ request: Data) throws -> Data {
        if input == nil { try connect() }
        guard let input, let output else { throw FileFailure.engine("File search is not running.") }
        try input.write(contentsOf: request + Data("\n".utf8))
        while true {
            if let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<end])
                buffer = Data(buffer[buffer.index(after: end)...])
                return line
            }
            let more = output.availableData
            guard !more.isEmpty else { throw FileFailure.engine("File search stopped. Try again.") }
            buffer.append(more)
        }
    }
}
