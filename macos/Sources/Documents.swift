import CoreGraphics
import Foundation
import IOKit.ps
import SQLite3

/// Which files are read. All under the home folder, and none that belong to apps or tools.
struct DocumentScope: Sendable {
    static let pictures = ["png", "jpg", "jpeg", "heic", "tif", "tiff"]
    /// Pictures are read only where people keep scans and screenshots.
    static let pictureFolders = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents/com~apple~CloudDocs"]
    private static let packages: Set<String> = [
        "app", "bundle", "framework", "photoslibrary", "xcassets", "imovielibrary", "fcpbundle", "logicx", "pkg", "plugin",
    ]
    let home: String
    /// Folders the user keeps out of content search.
    let skipped: [String]

    init(home: String) {
        self.home = home
        let list = home + "/Library/Application Support/FSearch/content-skip.txt"
        let lines = ((try? String(contentsOfFile: list, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline)
        skipped = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }.map { line in
            let line = line.count > 1 && line.hasSuffix("/") ? String(line.dropLast()) : line
            return line.hasPrefix("~") ? home + line.dropFirst() : line.hasPrefix("/") ? line : home + "/" + line
        }
    }

    static func isPicture(_ path: String) -> Bool { pictures.contains((path as NSString).pathExtension.lowercased()) }

    func reads(_ path: String) -> Bool {
        guard path.hasPrefix(home + "/"), !skipped.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { return false }
        let inside = path.dropFirst(home.count + 1)
        if inside.hasPrefix("Library/"), !inside.hasPrefix("Library/Mobile Documents/"), !inside.hasPrefix("Library/CloudStorage/") { return false }
        if Self.isPicture(path), !Self.pictureFolders.contains(where: { inside.hasPrefix($0 + "/") }) { return false }
        return !inside.split(separator: "/").contains {
            $0.hasPrefix(".") || $0 == "node_modules" || Self.packages.contains(($0 as NSString).pathExtension.lowercased())
        }
    }
}

struct DocumentStatus: Sendable, Equatable {
    /// Turned on.
    var on = false
    var read = 0
    /// Documents whose stored text is still to be taken.
    var unread = 0
    /// Documents with pages that need text recognition.
    var scans = 0
    /// Scans are being read now, not waiting for the Mac to be plugged in and idle.
    var scanning = false
    var locked = 0, failed = 0, denied = 0
    /// Only in iCloud, so not read.
    var away = 0
    var error: String?
}

struct DocumentFailure: LocalizedError, Equatable {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// Just enough SQLite. Not thread safe: each one belongs to one actor.
final class Database {
    enum Value { case int(Int64), text(String) }
    struct Row {
        fileprivate let statement: OpaquePointer
        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
    }
    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    init(_ path: String) throws {
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { throw failure() }
        sqlite3_busy_timeout(handle, 5000)
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(handle)
    }

    private func failure() -> DocumentFailure {
        DocumentFailure("The document index failed: " + (sqlite3_errmsg(handle).map { String(cString: $0) } ?? "unknown error"))
    }

    func run(_ sql: String, _ values: Value..., each: (Row) -> Void = { _ in }) throws {
        var statement = statements[sql]
        if statement == nil {
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
            statements[sql] = statement
        }
        guard let statement else { return }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in values.enumerated() {
            let at = Int32(index + 1)
            let result = switch value {
            case .int(let number): sqlite3_bind_int64(statement, at, number)
            // SQLITE_TRANSIENT: SQLite keeps its own copy.
            case .text(let text): sqlite3_bind_text(statement, at, text, Int32(text.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard result == SQLITE_OK else { throw failure() }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: each(Row(statement: statement))
            case SQLITE_DONE: return
            default: throw failure()
            }
        }
    }

    func transaction(_ work: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try work()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }
}

/// The text of each document, page by page, in one file that only this user can read.
actor DocumentStore {
    enum State: Int64 { case ready = 0, text, scan, locked, failed, away, denied }
    struct Item: Sendable, Equatable {
        let id: Int64
        let path: String
        /// The first page to recognise.
        let next: Int
    }
    struct Page: Sendable { let number: Int; let text: String }
    /// Page numbers fit below a document's id.
    private static let span: Int64 = 1 << 20
    private static let version: Int64 = 1

    private let database: Database

    init(_ file: URL) throws {
        do { database = try Self.open(file) } catch {
            // Damaged, or from another version. It only holds copies, so start again.
            Self.remove(file)
            database = try Self.open(file)
        }
    }

    static func remove(_ file: URL) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
    }

    private static func open(_ file: URL) throws -> Database {
        let files = FileManager.default
        var folder = file.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        // Created first, so that it is never readable by others.
        if !files.fileExists(atPath: file.path) { files.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let database = try Database(file.path)
        try database.run("PRAGMA journal_mode = WAL")
        try database.run("PRAGMA synchronous = NORMAL")
        var found: Int64 = 0
        try database.run("PRAGMA user_version") { found = $0.int(0) }
        guard found == 0 || found == version else { throw DocumentFailure("The document index has another version.") }
        try database.run("""
        CREATE TABLE IF NOT EXISTS documents (id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL, size INTEGER NOT NULL,
            modified INTEGER NOT NULL, file INTEGER NOT NULL, state INTEGER NOT NULL, next INTEGER NOT NULL DEFAULT 1, missed INTEGER NOT NULL DEFAULT 0)
        """)
        try database.run("CREATE INDEX IF NOT EXISTS waiting ON documents (state, modified)")
        try database.run("CREATE VIRTUAL TABLE IF NOT EXISTS pages USING fts5 (text, tokenize = 'unicode61 remove_diacritics 2', prefix = '2 3')")
        try database.run("PRAGMA user_version = \(version)")
        return database
    }

    private struct Known { let id, size, modified, file: Int64; let state: State }

    /// Match the store to the files the search engine lists.
    func sync(_ found: [FileHit], scope: DocumentScope) throws {
        var known: [String: Known] = [:]
        try database.run("SELECT id, path, size, modified, file, state FROM documents") {
            known[$0.text(1)] = Known(id: $0.int(0), size: $0.int(2), modified: $0.int(3), file: $0.int(4), state: State(rawValue: $0.int(5)) ?? .text)
        }
        var changes: [(hit: FileHit, old: Known?, file: Int64, state: State)] = []
        var listed = Set<String>()
        for hit in found where !hit.isFolder && scope.reads(hit.path) && listed.insert(hit.path).inserted {
            let old = known[hit.path]
            if let old, old.size == hit.size, old.modified == hit.seconds, old.state != .away { continue }
            guard let about = Self.look(hit.path) else { continue }
            let away = about.st_flags & UInt32(SF_DATALESS) != 0
            if away, old?.state == .away { continue }
            changes.append((hit, old, Int64(bitPattern: UInt64(about.st_ino)), away ? .away : DocumentScope.isPicture(hit.path) ? .scan : .text))
        }
        // A file missing from the list may only be out of reach for now, so look before forgetting it.
        let missing = known.filter { !listed.contains($0.key) }
        let gone = missing.filter { !scope.reads($0.key) || Self.isGone($0.key) }
        guard !changes.isEmpty || !gone.isEmpty else { return }
        try database.transaction {
            var moved = Dictionary(gone.map { ($0.value.file, $0) }, uniquingKeysWith: { a, _ in a })
            for (hit, old, file, state) in changes {
                let size = hit.size ?? 0
                // A renamed file keeps its text. Recognising a long scan again takes minutes.
                if old == nil, let (path, was) = moved[file], was.size == size, was.modified == hit.seconds, state != .away, was.state != .away,
                   (path as NSString).pathExtension.lowercased() == (hit.path as NSString).pathExtension.lowercased() {
                    moved[file] = nil
                    try database.run("UPDATE documents SET path = ? WHERE id = ?", .text(hit.path), .int(was.id))
                    continue
                }
                if let old {
                    try erase(old.id)
                    try database.run("UPDATE documents SET size = ?, modified = ?, file = ?, state = ?, next = 1, missed = 0 WHERE id = ?",
                                     .int(size), .int(hit.seconds), .int(file), .int(state.rawValue), .int(old.id))
                } else {
                    try database.run("INSERT INTO documents (path, size, modified, file, state) VALUES (?, ?, ?, ?, ?)",
                                     .text(hit.path), .int(size), .int(hit.seconds), .int(file), .int(state.rawValue))
                }
            }
            for (path, was) in gone {
                // The path check leaves a renamed document alone.
                var same = false
                try database.run("SELECT 1 FROM documents WHERE id = ? AND path = ?", .int(was.id), .text(path)) { _ in same = true }
                if same { try forget(was.id) }
            }
        }
    }

    private static func look(_ path: String) -> stat? {
        var about = stat()
        return lstat(path, &about) == 0 && about.st_mode & S_IFMT == S_IFREG ? about : nil
    }

    private static func isGone(_ path: String) -> Bool {
        var about = stat()
        return lstat(path, &about) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    private func erase(_ id: Int64) throws {
        try database.run("DELETE FROM pages WHERE rowid BETWEEN ? AND ?", .int(id * Self.span), .int((id + 1) * Self.span - 1))
    }

    private func forget(_ id: Int64) throws {
        try erase(id)
        try database.run("DELETE FROM documents WHERE id = ?", .int(id))
    }

    func remove(_ item: Item) throws { try database.transaction { try forget(item.id) } }

    /// The newest document waiting in `state`.
    func next(_ state: State) throws -> Item? {
        var item: Item?
        try database.run("SELECT id, path, next FROM documents WHERE state = ? ORDER BY modified DESC LIMIT 1", .int(state.rawValue)) {
            item = Item(id: $0.int(0), path: $0.text(1), next: Int($0.int(2)))
        }
        return item
    }

    /// Files that could not be opened get another chance each time reading starts.
    func retryDenied() throws {
        try database.run("UPDATE documents SET state = ? WHERE state = ?", .int(State.text.rawValue), .int(State.denied.rawValue))
    }

    func finish(_ item: Item, _ state: State, pages: [Page] = []) throws {
        try database.transaction {
            for page in pages { try put(page, of: item) }
            // A page was given up on, so the document is not fully read.
            try database.run("UPDATE documents SET state = CASE WHEN missed > 0 AND ?1 = 0 THEN ?2 ELSE ?1 END WHERE id = ?3",
                             .int(state.rawValue), .int(State.failed.rawValue), .int(item.id))
        }
    }

    /// Keep one recognised page. An interrupted scan carries on after it.
    func add(_ page: Page, to item: Item) throws {
        try database.transaction {
            try put(page, of: item)
            try database.run("UPDATE documents SET next = ? WHERE id = ?", .int(Int64(page.number + 1)), .int(item.id))
        }
    }

    /// Recognition of `page` has started.
    func begin(_ page: Int, of item: Item) throws {
        try database.run("UPDATE documents SET next = ? WHERE id = ?", .int(Int64(page)), .int(item.id))
    }

    /// The helper failed on the page it had started. Go on after it, but not for ever.
    func skip(_ item: Item) throws {
        try database.run("UPDATE documents SET next = next + 1, missed = missed + 1, state = CASE WHEN missed >= 3 THEN ? ELSE state END WHERE id = ?",
                         .int(State.failed.rawValue), .int(item.id))
    }

    private func put(_ page: Page, of item: Item) throws {
        guard page.number > 0, page.number < Self.span else { return }
        let row = item.id * Self.span + Int64(page.number)
        try database.run("DELETE FROM pages WHERE rowid = ?", .int(row))
        let text = Self.tidy(page.text)
        if !text.isEmpty { try database.run("INSERT INTO pages (rowid, text) VALUES (?, ?)", .int(row), .text(text)) }
    }

    /// One line of plain text: joined ligatures come apart, and words split over two lines come together.
    static func tidy(_ text: String) -> String {
        let plain = text.replacingOccurrences(of: "\0", with: " ").precomposedStringWithCompatibilityMapping
        let joined = plain.replacingOccurrences(of: #"(\p{Ll})[-\u00AD\u2010][ \t]*\r?\n[ \t]*(\p{Ll})"#, with: "$1$2", options: .regularExpression)
        return TextBytes.collapse(Array(joined.utf8))
    }

    func counts() throws -> [State: Int] {
        var counts: [State: Int] = [:]
        try database.run("SELECT state, count(*) FROM documents GROUP BY state") { row in
            if let state = State(rawValue: row.int(0)) { counts[state] = Int(row.int(1)) }
        }
        return counts
    }

    struct Match: Sendable { let id: Int64; let path: String; var rows: [Int64] }

    /// Words in order, the last of which may be unfinished. nil when there is too little to look for.
    static func expression(_ pattern: String) -> String? {
        let text = tidy(pattern)
        guard text.unicodeScalars.lazy.filter(CharacterSet.alphanumerics.contains).prefix(2).count == 2 else { return nil }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"*"
    }

    /// Documents with a page that holds the expression, best first.
    func matches(_ expression: String, limit: Int) throws -> (found: [Match], cut: Bool) {
        var rows: [Int64] = []
        try database.run("SELECT rowid FROM pages WHERE pages MATCH ? ORDER BY rank LIMIT ?", .text(expression), .int(Int64(limit))) { rows.append($0.int(0)) }
        var found: [Match] = [], places: [Int64: Int] = [:]
        for row in rows {
            let id = row / Self.span
            if let place = places[id] {
                found[place].rows.append(row)
                continue
            }
            var path: String?
            try database.run("SELECT path FROM documents WHERE id = ?", .int(id)) { path = $0.text(0) }
            guard let path else { continue }
            places[id] = found.count
            found.append(Match(id: id, path: path, rows: [row]))
        }
        return (found, rows.count == limit)
    }

    /// The text around the first match on each of the best pages, in page order.
    func extracts(_ match: Match, _ expression: String, most: Int = 8) throws -> [FileHit.Line] {
        var lines: [FileHit.Line] = []
        for row in match.rows.prefix(most).sorted() {
            let page = Int(row % Self.span)
            try database.run("SELECT snippet(pages, 0, '', '', '…', 24) FROM pages WHERE pages MATCH ? AND rowid = ?", .text(expression), .int(row)) {
                lines.append(.init(number: page, text: $0.text(0), page: page))
            }
        }
        return lines
    }
}

extension FileHit {
    /// As the engine gives it, in whole seconds.
    fileprivate var seconds: Int64 { Int64(modified?.timeIntervalSince1970 ?? 0) }
}

/// Reads documents in the background and searches their text. Nothing leaves this Mac.
actor DocumentLibrary {
    typealias Engine = @Sendable (Data) async throws -> Data

    nonisolated let updates: AsyncStream<DocumentStatus>
    private let feed: AsyncStream<DocumentStatus>.Continuation
    private let file: URL
    private let home: String
    private let engine: Engine
    private let pages: PageReader
    private let quiet: @Sendable () -> Bool
    private let pause: Duration
    private var store: DocumentStore?
    /// A second connection, so that a search never waits for a page to be saved.
    private var finder: DocumentStore?
    private var worker: Task<Void, Never>?
    private var hurried = false
    private var status = DocumentStatus()

    /// `engine` answers file search requests. `quiet` says whether now is a good time for heavy work.
    init(file: URL, home: String, helper: URL, pause: Duration = .seconds(60), engine: @escaping Engine, quiet: @escaping @Sendable () -> Bool = { DocumentLibrary.isQuiet() }) {
        (updates, feed) = AsyncStream.makeStream(of: DocumentStatus.self, bufferingPolicy: .bufferingNewest(1))
        self.file = file
        self.home = home
        self.engine = engine
        self.quiet = quiet
        self.pause = pause
        pages = PageReader(executable: helper)
    }

    /// Plugged in, cool, not saving power, and nobody at the keyboard for two minutes.
    static func isQuiet() -> Bool {
        let info = ProcessInfo.processInfo
        guard !info.isLowPowerModeEnabled, info.thermalState == .nominal || info.thermalState == .fair else { return false }
        let power = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        guard IOPSGetProvidingPowerSourceType(power)?.takeUnretainedValue() as String? == kIOPSACPowerValue else { return false }
        guard let anything = CGEventType(rawValue: ~0) else { return false }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anything) >= 120
    }

    var current: DocumentStatus { status }

    /// Carry on if it was turned on before.
    func resume() { if FileManager.default.fileExists(atPath: file.path) { start() } }

    /// Turn it on.
    func start() {
        guard worker == nil else { return }
        status = DocumentStatus(on: true)
        do {
            let store = try self.store ?? DocumentStore(file)
            self.store = store
            if finder == nil { finder = try DocumentStore(file) }
            worker = Task { await work(store) }
        } catch { status.error = error.localizedDescription }
        feed.yield(status)
    }

    /// Recognise the waiting scans now.
    func readScansNow() {
        hurried = true
        nap?.cancel()
    }

    /// Stop reading. What has been read stays searchable.
    func stop() async {
        worker?.cancel()
        nap?.cancel()
        pages.stop()
        await worker?.value
        worker = nil
    }

    /// Stop, and delete everything that was read.
    func forget() async {
        await stop()
        store = nil
        finder = nil
        hurried = false
        DocumentStore.remove(file)
        status = DocumentStatus()
        feed.yield(status)
    }

    private var nap: Task<Void, Never>?
    private func rest(_ time: Duration) async {
        let nap = Task { _ = try? await Task.sleep(for: time) }
        self.nap = nap
        if Task.isCancelled { nap.cancel() }
        await nap.value
        self.nap = nil
    }

    private func work(_ store: DocumentStore) async {
        do { try await store.retryDenied() } catch { status.error = error.localizedDescription }
        while !Task.isCancelled {
            var wait = pause
            do {
                try await store.sync(list(), scope: DocumentScope(home: home))
                status.error = nil
                try await report(store)
                while !Task.isCancelled, let item = try await store.next(.text) {
                    try await take(item, store)
                    try await report(store)
                }
                // Look for new files between long scans, not only after the last one.
                let started = ContinuousClock.now
                while !Task.isCancelled, mayScan, let item = try await store.next(.scan) {
                    status.scanning = true
                    try await report(store)
                    try await recognise(item, store)
                    if ContinuousClock.now - started > pause { wait = .zero; break }
                }
                if try await store.next(.scan) == nil { hurried = false }
                status.scanning = false
                try await report(store)
            } catch FileFailure.indexing {
                wait = min(pause, .seconds(2))
            } catch {
                // Cancelled, or the engine or the disk is in trouble. Try again later.
                status.scanning = false
                if !Task.isCancelled { status.error = error.localizedDescription }
                feed.yield(status)
            }
            if wait > .zero { await rest(wait) }
        }
    }

    private var mayScan: Bool { hurried || quiet() }

    private func report(_ store: DocumentStore) async throws {
        let counts = try await store.counts()
        status.read = counts[.ready] ?? 0
        status.unread = counts[.text] ?? 0
        status.scans = counts[.scan] ?? 0
        status.locked = counts[.locked] ?? 0
        status.failed = counts[.failed] ?? 0
        status.away = counts[.away] ?? 0
        status.denied = counts[.denied] ?? 0
        feed.yield(status)
    }

    private func list() async throws -> [FileHit] {
        func ask(_ folder: String, _ kinds: [String], _ size: String) async throws -> [FileHit] {
            let fields: [String: Any] = ["q": "", "ext": kinds.joined(separator: ","), "kind": "file", "in": folder, "size": size, "limit": 200_000]
            return try FileRequest.reply(await engine(JSONSerialization.data(withJSONObject: fields))).hits
        }
        var found = try await ask(home, ["pdf"], ">0")
        // Smaller pictures are icons.
        for folder in DocumentScope.pictureFolders where FileManager.default.fileExists(atPath: home + "/" + folder) {
            found += try await ask(home + "/" + folder, DocumentScope.pictures, ">20kb")
        }
        return found
    }

    /// Take the text stored in a PDF.
    private func take(_ item: DocumentStore.Item, _ store: DocumentStore) async throws {
        guard try await opens(item, store) else { return }
        // Pictures wait here only after they could not be opened.
        if DocumentScope.isPicture(item.path) { return try await store.finish(item, .scan) }
        var taken: [DocumentStore.Page] = []
        for await reply in pages.read(PageJob(path: item.path, scan: false, from: 1)) {
            if let page = reply.page, let text = reply.text { taken.append(.init(number: page, text: text)) }
            guard let end = reply.end else { continue }
            try Task.checkCancellation()
            switch end {
            case .read: try await store.finish(item, .ready, pages: taken)
            case .scan: try await store.finish(item, .scan, pages: taken)
            case .locked: try await store.finish(item, .locked)
            case .failed, .crashed: try await store.finish(item, .failed, pages: taken)
            case .unavailable: throw DocumentFailure("The document reader is missing. Rebuild the app with macos/build.sh.")
            }
        }
    }

    /// Recognise the pages without text, until the Mac is needed for something else.
    private func recognise(_ item: DocumentStore.Item, _ store: DocumentStore) async throws {
        guard try await opens(item, store) else { return }
        for await reply in pages.read(PageJob(path: item.path, scan: true, from: item.next)) {
            try Task.checkCancellation()
            if let page = reply.page {
                if let text = reply.text { try await store.add(.init(number: page, text: text), to: item) } else {
                    guard mayScan else { return pages.stop() }
                    try await store.begin(page, of: item)
                }
            }
            switch reply.end {
            case nil: break
            case .read, .scan: try await store.finish(item, .ready)
            case .locked: try await store.finish(item, .locked)
            case .failed: try await store.finish(item, .failed)
            case .crashed: try await store.skip(item)
            case .unavailable: throw DocumentFailure("The document reader is missing. Rebuild the app with macos/build.sh.")
            }
        }
    }

    private func opens(_ item: DocumentStore.Item, _ store: DocumentStore) async throws -> Bool {
        let file = open(item.path, O_RDONLY | O_NONBLOCK)
        if file >= 0 {
            close(file)
            return true
        }
        if errno == ENOENT || errno == ENOTDIR { try await store.remove(item) } else { try await store.finish(item, .denied) }
        return false
    }

    /// Documents holding the request's text, narrowed by its filters. Empty while this is turned off.
    func search(_ request: FileRequest) async throws -> FileReply {
        var reply = FileReply()
        guard let finder, let pattern = request.pattern, let expression = DocumentStore.expression(pattern) else { return reply }
        let (matches, cut) = try await finder.matches(expression, limit: 4000)
        var at = 0
        // The engine applies the filters, and drops files that have gone.
        while at < matches.count, reply.hits.count < FileRequest.limit {
            try Task.checkCancellation()
            let batch = matches[at..<min(at + 100, matches.count)]
            at = batch.endIndex
            let kept = Dictionary(try await pick(batch.map(\.path), request).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
            for match in batch where reply.hits.count < FileRequest.limit {
                guard var hit = kept[match.path] else { continue }
                hit.lines = try await finder.extracts(match, expression)
                if !hit.lines.isEmpty { reply.hits.append(hit) }
            }
        }
        reply.partial = cut || at < matches.count
        return reply
    }

    private func pick(_ paths: [String], _ request: FileRequest) async throws -> [FileHit] {
        var fields: [String: Any] = ["q": request.query, "limit": paths.count]
        // The engine takes one `path:` filter. Beside the user's own, match names here and paths below.
        if request.query.contains("path:") {
            fields["limit"] = 10_000
        } else {
            fields["path"] = "(?-i)^(?:" + paths.map(Self.escaped).joined(separator: "|") + ")$"
        }
        // Every document is under home. Saying so gets an answer while the first index of the disk is still being built.
        if !request.query.split(separator: " ").contains(where: { $0.hasPrefix("in:") }) { fields["in"] = home }
        if !["ext:", "type:", "*."].contains(where: request.query.contains) { fields["ext"] = (["pdf"] + DocumentScope.pictures).joined(separator: ",") }
        return try FileRequest.reply(await engine(JSONSerialization.data(withJSONObject: fields))).hits
    }

    private static func escaped(_ text: String) -> String {
        text.reduce(into: "") { out, character in
            if #"\.+*?()|[]{}^$#&-~"#.contains(character) { out.append("\\") }
            out.append(character)
        }
    }
}
