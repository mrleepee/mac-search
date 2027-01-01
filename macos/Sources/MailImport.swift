import Foundation
import Darwin

/// One selected file. It is opened for each batch of reads and never held open
/// or mapped, so a large selection needs no descriptors while idle. Every open
/// checks that the file is still the one that was indexed.
final class MailSource: Sendable {
    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds, nanoseconds: Int
    }
    enum Content: Sendable {
        case file(String)
        case memory([UInt8])
    }
    let mailbox: String
    let mbox: Bool
    let size: Int
    private let content: Content
    private let identity: Identity?

    init(_ text: String, mailbox: String, mbox: Bool) {
        let bytes = Array(text.utf8)
        content = .memory(bytes)
        size = bytes.count
        identity = nil
        self.mailbox = mailbox
        self.mbox = mbox
    }

    init(_ url: URL) throws {
        let ext = url.pathExtension.lowercased()
        guard url.isFileURL, ["mbox", "eml"].contains(ext) else { throw MailImport.Failure.invalid }
        let package = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        guard !package || ext == "mbox" else { throw MailImport.Failure.invalid }
        let path = (package ? url.appendingPathComponent("mbox") : url).path
        let (fd, found) = try Self.open(path)
        close(fd)
        content = .file(path)
        identity = found
        size = Int(found.size)
        mailbox = url.deletingPathExtension().lastPathComponent
        mbox = ext == "mbox"
    }

    private static func open(_ path: String) throws -> (Int32, Identity) {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw MailImport.Failure.invalid }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            close(fd)
            throw MailImport.Failure.invalid
        }
        return (fd, Identity(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                             seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec))
    }

    /// Calls `body` with a function that returns up to `count` bytes at an offset.
    func reading<T>(_ body: ((Int, Int) throws -> [UInt8]) throws -> T) throws -> T {
        switch content {
        case .memory(let bytes):
            return try body { offset, count in Array(bytes[offset..<min(offset + count, bytes.count)]) }
        case .file(let path):
            guard let (fd, found) = try? Self.open(path) else { throw MailImport.Failure.changed }
            defer { close(fd) }
            guard found == identity else { throw MailImport.Failure.changed }
            return try body { offset, count in
                try [UInt8](unsafeUninitializedCapacity: count) { buffer, filled in
                    while filled < count {
                        let got = pread(fd, buffer.baseAddress! + filled, count - filled, off_t(offset + filled))
                        if got < 0 && errno == EINTR { continue }
                        guard got >= 0 else { throw MailImport.Failure.changed }
                        if got == 0 { break }
                        filled += got
                    }
                }
            }
        }
    }
}

/// Finds message boundaries using one fixed-size buffer, whatever the file size.
struct MailScanner {
    static let batchBytes = 8 * 1024 * 1024
    static let batchCount = 4000
    private let source: MailSource
    private let block: Int
    private var position = 0
    private var start = 0
    private var midline = false
    private var finished = false

    init(_ source: MailSource, block: Int = 4 * 1024 * 1024) {
        self.source = source
        self.block = block
    }

    /// The next group of message ranges, or nil at the end of the file.
    mutating func next() throws -> [Range<Int>]? {
        guard !finished else { return nil }
        guard source.mbox else {
            finished = true
            return [0..<source.size]
        }
        var found: [Range<Int>] = []
        try source.reading { read in
            var total = 0
            while position < source.size && total < Self.batchBytes && found.count < Self.batchCount {
                try Task.checkCancellation()
                let bytes = try read(position, block)
                guard !bytes.isEmpty else { throw MailImport.Failure.changed }
                let last = position + bytes.count >= source.size
                let used: Int = bytes.withUnsafeBufferPointer { buffer in
                    var at = 0
                    if midline {
                        guard let end = TextBytes.find(10, in: buffer, from: 0) else { return buffer.count }
                        midline = false
                        at = end + 1
                    }
                    while at < buffer.count {
                        guard let end = TextBytes.find(10, in: buffer, from: at) else {
                            // Read an incomplete line again with what follows it,
                            // unless it already fills the whole buffer.
                            if last { return buffer.count }
                            if at > 0 { return at }
                            midline = true
                            return buffer.count
                        }
                        if buffer[at] == 70, Self.separator(buffer[at..<end]) {
                            if position + at > start {
                                found.append(start..<(position + at))
                                total += position + at - start
                            }
                            start = position + end + 1
                        }
                        at = end + 1
                    }
                    return buffer.count
                }
                position += used
            }
        }
        if position >= source.size {
            finished = true
            if start < source.size { found.append(start..<source.size) }
        }
        return found
    }

    /// Matches `From sender Tue Sep 15 11:00:00 2026`, with an optional zone
    /// before the year. Ordinary sentences that start with From do not match.
    static func separator(_ line: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        guard line.count < 1024, line.starts(with: [70, 114, 111, 109, 32]) else { return false }
        let parts = line.split(whereSeparator: TextBytes.isSpace).map { String(decoding: $0, as: UTF8.self) }
        // An empty sender leaves two spaces after From.
        let at = line.dropFirst(5).first == 32 ? 1 : 2
        guard parts.count >= at + 5, ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"].contains(parts[at]),
              parts[at + 1].utf8.count == 3, let day = Int(parts[at + 2]), (1...31).contains(day) else { return false }
        let clock = parts[at + 3].split(separator: ":")
        guard (2...3).contains(clock.count), clock.allSatisfy({ $0.utf8.count == 2 && Int($0) != nil }) else { return false }
        return parts[(at + 4)...].prefix(2).contains { $0.utf8.count == 4 && Int($0) != nil }
    }
}

/// Searchable text for a run of messages from one source, packed into two
/// buffers. Original text stays in the export and is read when shown.
final class MailChunk: Sendable {
    struct Entry: Sendable {
        let offset: Int
        /// Bytes from `offset` that hold the headers and readable text.
        let length: Int
        /// Bytes from `offset` to the end of the message, attachments included.
        let span: Int
        let sent: Double
        /// Hashes of the message and thread identifiers.
        let key, thread: UInt64
        /// Start of the sender, then the end of each header field in `heads`.
        let from, fromEnd, toEnd, subjectEnd, attachmentEnd, accountEnd: UInt32
        let body, bodyEnd: UInt32
        let attached: Bool
    }
    static let messageLimit = 64 * 1024 * 1024

    let id: Int
    let source: MailSource
    let mailbox: [UInt8]
    let heads: [UInt8]
    let bodies: [UInt8]
    let entries: [Entry]
    let attachments: [Int: [String]]
    /// The size each attachment can have, in the same order.
    let sizes: [Int: [ClosedRange<Int>]]
    let skipped, missing, scanned: Int

    init(id: Int, source: MailSource, messages: [Range<Int>]) throws {
        var heads: [UInt8] = [], bodies: [UInt8] = [], entries: [Entry] = []
        var names: [Int: [String]] = [:], sizes: [Int: [ClosedRange<Int>]] = [:]
        var skipped = 0, missing = 0
        entries.reserveCapacity(messages.count)
        func hash(_ text: String) -> UInt64 {
            var hasher = Hasher()
            hasher.combine(text)
            return UInt64(bitPattern: Int64(hasher.finalize()))
        }
        try source.reading { read in
            for range in messages {
                try Task.checkCancellation()
                let raw = try read(range.lowerBound, min(range.count, Self.messageLimit))
                let (text, consumed) = Self.unescape(raw, mbox: source.mbox)
                let part = MIME(text[...])
                guard part.headers["from"] != nil || part.headers["subject"] != nil else {
                    if !text.allSatisfy(TextBytes.isSpace) { skipped += 1 }
                    continue
                }
                var attached: [MIME.Attachment] = []
                var end = part.payload.startIndex
                let body = part.text(files: &attached, end: &end)
                let files = attached.map(\.name)
                let length = consumed == text.count ? end : Self.unescape(raw, mbox: source.mbox, stop: end).consumed
                let mid = part.identifier("message-id") ?? ""
                let root = part.identifier("references") ?? part.identifier("in-reply-to") ?? mid
                let key = hash(mid.isEmpty ? "\(id) \(entries.count)" : mid)

                let from = UInt32(heads.count)
                TextBytes.fold(part.header("from"), into: &heads)
                let fromEnd = UInt32(heads.count)
                TextBytes.fold(MailChunk.recipients(part), into: &heads)
                let toEnd = UInt32(heads.count)
                TextBytes.fold(part.header("subject"), into: &heads)
                let subjectEnd = UInt32(heads.count)
                TextBytes.fold(files.joined(separator: "\n"), into: &heads)
                let attachmentEnd = UInt32(heads.count)
                TextBytes.fold(MailChunk.account(part), into: &heads)
                let bodyStart = UInt32(bodies.count)
                TextBytes.fold(body, into: &bodies)
                if body.isEmpty { missing += 1 }
                if !files.isEmpty {
                    names[entries.count] = files
                    sizes[entries.count] = attached.map(\.size)
                }
                entries.append(Entry(
                    offset: range.lowerBound, length: length, span: range.count,
                    sent: MIME.date(part.header("date"))?.timeIntervalSince1970 ?? -.infinity,
                    key: key, thread: root.isEmpty ? key : hash(root),
                    from: from, fromEnd: fromEnd, toEnd: toEnd, subjectEnd: subjectEnd,
                    attachmentEnd: attachmentEnd, accountEnd: UInt32(heads.count),
                    body: bodyStart, bodyEnd: UInt32(bodies.count), attached: !files.isEmpty))
            }
        }
        self.id = id
        self.source = source
        mailbox = TextBytes.fold(source.mailbox)
        // Copies drop the spare capacity left by growing the buffers.
        self.heads = heads.withUnsafeBufferPointer { Array($0) }
        self.bodies = bodies.withUnsafeBufferPointer { Array($0) }
        self.entries = entries
        attachments = names
        self.sizes = sizes
        self.skipped = skipped
        self.missing = missing
        scanned = messages.reduce(0) { $0 + $1.count }
    }

    private static func recipients(_ part: MIME) -> String {
        ["to", "cc", "bcc"].map(part.header).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private static func account(_ part: MIME) -> String {
        let account = part.header("delivered-to")
        return account.isEmpty ? part.header("x-original-to") : account
    }

    /// Converts CRLF to LF and removes mbox quoting from `>From ` lines.
    /// `consumed` is how much of `raw` produced the first `stop` bytes.
    static func unescape(_ raw: [UInt8], mbox: Bool, stop: Int = .max) -> (text: [UInt8], consumed: Int) {
        let plain = raw.withUnsafeBufferPointer {
            TextBytes.find(13, in: $0, from: 0) == nil && !(mbox && Self.escaped.found(in: $0, 0..<$0.count))
        }
        if plain { return (raw, min(raw.count, stop)) }
        var text: [UInt8] = []
        text.reserveCapacity(min(raw.count, stop))
        var at = 0
        while at < raw.count && text.count < stop {
            let byte = raw[at]
            at += 1
            if byte == 13, at < raw.count, raw[at] == 10 { continue }
            text.append(byte)
            if mbox, byte == 10, at < raw.count, raw[at] == 62, raw[(at + 1)...].starts(with: [70, 114, 111, 109, 32]) { at += 1 }
        }
        return (text, at)
    }
    private static let escaped = Needle(exactly: "\n>From ")

    /// Reads one message back from the export for display.
    func letter(_ index: Int, read: (Int, Int) throws -> [UInt8]) throws -> Letter {
        let entry = entries[index]
        let raw = try read(entry.offset, entry.length)
        let part = MIME(Self.unescape(raw, mbox: source.mbox).text[...])
        var ignored: [String] = []
        return Letter(id: Letter.id(chunk: id, entry: index), messageID: part.identifier("message-id") ?? "",
                      sent: entry.sent.isFinite ? Date(timeIntervalSince1970: entry.sent) : nil,
                      from: part.header("from"), to: Self.recipients(part), subject: part.header("subject"),
                      body: part.text(attachments: &ignored), account: Self.account(part),
                      mailbox: source.mailbox, attachments: attachments[index] ?? [])
    }

    /// Reads the files that came with one message, in the order of `attachments`. nil when it is too long to read whole.
    func files(_ index: Int, read: (Int, Int) throws -> [UInt8]) throws -> [MIME.Attachment]? {
        let entry = entries[index]
        guard entry.span <= Self.messageLimit else { return nil }
        let part = MIME(Self.unescape(try read(entry.offset, entry.span), mbox: source.mbox).text[...])
        var files: [MIME.Attachment] = [], end = 0
        _ = part.text(files: &files, end: &end)
        return files
    }
}

/// The searchable selection. Cheap to copy, so a partly read mailbox can be
/// searched while the rest loads.
struct MailImport: Sendable {
    enum Failure: String, LocalizedError {
        case invalid = "Select a local .eml file or exported .mbox mailbox."
        case empty = "No readable messages were found in this selection."
        case changed = "The export was moved or changed after it was read. Choose it again."
        var errorDescription: String? { rawValue }
    }
    private(set) var chunks: [MailChunk] = []
    private(set) var count = 0
    private(set) var skipped = 0
    private(set) var missing = 0
    private(set) var scanned = 0
    private(set) var total = 0
    let loaded = Date()
    var progress: Double { total > 0 ? min(1, Double(scanned) / Double(total)) : 1 }

    /// Indexes the selection on all cores and calls `update` after each batch.
    static func load(_ urls: [URL], update: @Sendable (Self) -> Void = { _ in }) async throws -> Self {
        let sources = try urls.map(MailSource.init)
        var mail = Self()
        mail.total = sources.reduce(0) { $0 + $1.size }
        try await withThrowingTaskGroup(of: MailChunk.self) { group in
            let width = max(2, ProcessInfo.processInfo.activeProcessorCount)
            var running = 0
            var next = 0
            for source in sources {
                var scanner = MailScanner(source)
                while let messages = try scanner.next() {
                    if running == width, let chunk = try await group.next() {
                        running -= 1
                        mail.add(chunk)
                        update(mail)
                    }
                    let id = next
                    next += 1
                    running += 1
                    group.addTask { try MailChunk(id: id, source: source, messages: messages) }
                }
            }
            while let chunk = try await group.next() {
                mail.add(chunk)
                update(mail)
            }
        }
        guard mail.count > 0 else { throw Failure.empty }
        return mail
    }

    mutating func parse(_ text: String, mailbox: String, mbox: Bool) throws {
        let source = MailSource(text, mailbox: mailbox, mbox: mbox)
        total += source.size
        var scanner = MailScanner(source)
        while let messages = try scanner.next() {
            add(try MailChunk(id: chunks.count, source: source, messages: messages))
        }
    }

    private mutating func add(_ chunk: MailChunk) {
        // Batches finish out of order. Keep them in file order.
        let index = chunks.lastIndex { $0.id < chunk.id }.map { $0 + 1 } ?? 0
        chunks.insert(chunk, at: index)
        count += chunk.entries.count
        skipped += chunk.skipped
        missing += chunk.missing
        scanned += chunk.scanned
    }
}
