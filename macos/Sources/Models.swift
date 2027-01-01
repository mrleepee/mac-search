import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Asks one source one kind of question, and keeps the answer to the newest one.
@MainActor
final class Lookup {
    private(set) var reply = FileReply()
    private(set) var error: String?
    /// The first index is being built: its progress.
    private(set) var progress: String?
    /// Nothing was found, and some files are still to be read.
    private(set) var looking = false
    /// The reply answers the newest request.
    private(set) var settled = true
    /// Called when any of these change.
    var updated: () -> Void = {}

    typealias Ask = @Sendable (FileRequest, _ budget: Int?) async throws -> FileReply
    private let source: Ask
    /// A pause in the typing worth waiting for before asking.
    private let pause: Duration?
    private var request: FileRequest?
    private var generation = 0
    private var worker: Task<Void, Never>?
    private enum Outcome { case done, indexing, unfinished(unread: Bool) }

    init(pause: Duration? = nil, _ source: @escaping Ask) {
        self.source = source
        self.pause = pause
    }

    /// While one request is being answered, later ones wait, and only the last is asked.
    func ask(_ wanted: FileRequest?, again: Bool = false) {
        guard wanted != request || again else { return }
        let last = request
        request = wanted
        generation += 1
        settled = false
        looking = false
        guard let wanted else {
            show(FileReply())
            return
        }
        // Reading takes a moment. Until then, keep the lines that hold the longer text too.
        if let pattern = wanted.pattern, wanted != last {
            var kept = FileReply()
            if let last, last.query == wanted.query {
                kept.hits = reply.hits.compactMap { hit in
                    var hit = hit
                    hit.lines = hit.lines.filter {
                        $0.page == nil ? $0.text.localizedCaseInsensitiveContains(pattern) : DocumentStore.place(pattern, in: $0.text.folded) != nil
                    }
                    return hit.lines.isEmpty ? nil : hit
                }
            }
            reply = kept
        }
        guard worker == nil else { return }
        worker = Task {
            var answered = 0, asked = 0, tries = 0
            while answered != generation, let request {
                let current = generation
                if current != asked { (asked, tries) = (current, 0) }
                if let pause, tries == 0 {
                    try? await Task.sleep(for: pause)
                    if current != generation { continue }
                }
                // Slow folders get longer each time, then an honest "stopped". Files waiting to be indexed get a few minutes.
                switch await answer(request, current, budget: [nil, 1000, 2000][min(tries, 2)]) {
                case .done: answered = current
                case .indexing: break
                case .unfinished(let unread):
                    tries += 1
                    if tries >= (unread ? 40 : 3) { answered = current }
                }
                if answered == current {
                    if looking {
                        looking = false
                        updated()
                    }
                    continue
                }
                for _ in 0..<20 where current == generation { try? await Task.sleep(for: .milliseconds(50)) }
            }
            worker = nil
        }
    }

    private func answer(_ request: FileRequest, _ current: Int, budget: Int?) async -> Outcome {
        do {
            let found = try await source(request, budget)
            let unfinished = found.hits.isEmpty && (found.partial || found.unread > 0)
            if current == generation { show(found, looking: unfinished) }
            return unfinished ? .unfinished(unread: found.unread > 0) : .done
        } catch FileFailure.indexing(let text) {
            if current == generation { show(FileReply(), progress: text) }
            return .indexing
        } catch {
            if current == generation { show(FileReply(), error: error.localizedDescription) }
        }
        return .done
    }

    private func show(_ found: FileReply, looking: Bool = false, progress: String? = nil, error: String? = nil) {
        reply = found
        self.looking = looking
        self.progress = progress
        self.error = error
        settled = progress == nil
        updated()
    }
}

/// File search: the index, and what it finds by name and by text.
@MainActor
final class FileModel: ObservableObject {
    @Published private(set) var error: String?
    /// The first index is being built: its progress.
    @Published private(set) var progress: String?
    @Published private(set) var fullDiskAccess = true
    @Published private(set) var started: Bool
    let names: Lookup
    let inside: Lookup
    /// The text inside PDFs and scans, which the engine does not read.
    let documents: Lookup
    private let library: DocumentLibrary?
    /// nil until the library has said whether it is on.
    @Published private(set) var reading: DocumentStatus?
    /// More matches may come from documents that are being read now.
    var growing: Bool { reading?.busy ?? false }
    private let client: FileClient
    /// A connection of its own: looking for answers must not hold up the results.
    private let answers: FileClient

    /// For checks: lookups that need no engine.
    init(names: Lookup, inside: Lookup, documents: Lookup = Lookup { _, _ in FileReply() }) {
        client = FileClient(executable: URL(fileURLWithPath: "/nonexistent"))
        answers = client
        self.names = names
        self.inside = inside
        self.documents = documents
        library = nil
        started = true
    }

    init() {
        let engine = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/fsearch")
        let client = FileClient(executable: engine)
        self.client = client
        answers = FileClient(executable: engine)
        names = Lookup { try await client.answer($0, budget: $1) }
        // A connection of its own: names must not wait for files being read.
        let reader = FileClient(executable: engine)
        inside = Lookup(pause: .milliseconds(120)) { try await reader.answer($0, budget: $1) }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let lister = FileClient(executable: engine)
        let library = DocumentLibrary(file: home.appendingPathComponent("Library/Application Support/Mac Search/documents.sqlite"), home: home.path,
                                      helper: engine.deletingLastPathComponent().appendingPathComponent("DocumentReader")) { try await lister.send($0) }
        self.library = library
        documents = Lookup(pause: .milliseconds(120)) { request, _ in try await library.search(request) }
        // Indexing the whole disk waits for a click, unless this Mac already has an index.
        let index = home.appendingPathComponent("Library/Application Support/FSearch/index.bin")
        started = FileManager.default.fileExists(atPath: index.path)
        if started { start() }
        Task { [weak self] in
            for await status in library.updates { self?.show(status) }
        }
    }

    private var asked: FileRequest?
    private var refreshed = Date.distantPast
    /// Documents have been read since the search on screen.
    private var stale = false
    private var due: Task<Void, Never>?

    func show(_ status: DocumentStatus) {
        let before = reading ?? DocumentStatus()
        reading = status
        if status.on != before.on || status.read != before.read || status.scans != before.scans { stale = true }
        freshen(now: !growing || status.on != before.on)
    }

    /// Documents that have just been read join the results, every two seconds at most while there are more.
    private func freshen(now: Bool) {
        guard stale, asked != nil else { return }
        let wait = 2 + refreshed.timeIntervalSinceNow
        // An answer under way would be thrown away, so let it come first.
        if documents.settled, now || wait <= 0 {
            due?.cancel()
            due = nil
            stale = false
            refreshed = Date()
            return documents.ask(asked, again: true)
        }
        guard due == nil else { return }
        due = Task {
            try? await Task.sleep(for: .seconds(now ? 0.2 : max(wait, 0.2)))
            guard !Task.isCancelled else { return }
            due = nil
            freshen(now: !growing)
        }
    }

    func readDocuments() { Task { await library?.start() } }
    func readScansNow() { Task { await library?.readScansNow() } }
    func forgetDocuments() {
        forgotten()
        Task { await library?.forget() }
    }
    /// Called before the text of documents is deleted.
    var forgotten: () -> Void = {}

    /// What tracing a document needs: the engine, once files are listed, and the program that reads PDFs.
    var tracing: (engine: DocumentTracer.Engine?, helper: URL?) {
        guard started, library != nil else { return (nil, nil) }
        return ({ [answers] in try await answers.send($0) }, Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/DocumentReader"))
    }

    /// Where answers to a question may be.
    var finders: [Answerer.Finder] {
        guard started, let library else { return [] }
        return [.files(home: FileManager.default.homeDirectoryForCurrentUser.path) { [answers] in try await answers.send($0) },
                .init(name: "PDFs and scans") { try await library.candidates($0) }]
    }

    func ask(names wanted: FileRequest?, inside text: FileRequest?, again: Bool = false) {
        names.ask(started ? wanted : nil, again: again)
        inside.ask(started ? text : nil, again: again)
        let question = started ? text : nil
        if question != asked || again { stale = false }
        asked = question
        documents.ask(asked, again: again)
    }

    func start() {
        started = true
        error = nil
        Task { await library?.resume() }
        Task {
            while true {
                do {
                    fullDiskAccess = try FileRequest.fullDiskAccess(await client.send(FileRequest.status))
                    progress = nil
                    return
                } catch FileFailure.indexing(let text) {
                    progress = text
                    try? await Task.sleep(for: .milliseconds(500))
                } catch {
                    self.error = error.localizedDescription
                    return
                }
            }
        }
    }

    /// Full Disk Access applies to a process from its launch on.
    func restart() async throws {
        await library?.stop()
        do { try await client.stop() } catch {
            await library?.resume()
            throw error
        }
        start()
    }
}

@MainActor
final class MailModel: ObservableObject {
    /// What to look for. nil leaves mail out.
    private(set) var query: String?
    @Published var newest = false { didSet { limit = Self.page; settled = false; search() } }
    @Published var grouped = true { didSet { limit = Self.page; settled = false; search() } }
    @Published var batch: MailImport?
    @Published var results = MailResults()
    @Published var terms: [String] = []
    @Published var error: String?
    @Published var loading = false
    @Published var demo = false
    /// The results answer the query as typed.
    private(set) var settled = true
    /// Called when the results change.
    var updated: () -> Void = {}
    private static let page = 100
    private var limit = MailModel.page
    private var alone = false
    private var worker: Task<Void, Never>?
    private var reader: Task<Void, Never>?

    /// Called when the mail on show goes.
    var cleared: () -> Void = {}

    func clear() {
        cleared()
        reader?.cancel()
        worker?.cancel()
        reader = nil
        worker = nil
        batch = nil
        results = MailResults()
        terms = []
        error = nil
        loading = false
        demo = false
        settled = true
        updated()
    }

    /// `alone`: mail has the list to itself, so its own order and grouping choices apply.
    func ask(_ text: String?, alone: Bool) {
        guard text != query || alone != self.alone else { return }
        query = text
        self.alone = alone
        settled = false
        limit = Self.page
        search()
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.title = "Choose exported mail"
        panel.message = "Choose .eml files or .mbox exports. Loading replaces the current selection."
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = ["mbox", "eml"].compactMap { UTType(filenameExtension: $0) }
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { load(panel.urls) }
    }

    func load(_ urls: [URL]) {
        clear()
        if urls.isEmpty {
            demo = true
            batch = try? MailImport.demo()
            return search()
        }
        loading = true
        reader = Task {
            // Show what has been read so far, skipping updates that arrive
            // faster than the list can use them.
            let (updates, feed) = AsyncStream.makeStream(of: MailImport.self, bufferingPolicy: .bufferingNewest(1))
            async let complete = Self.read(urls, into: feed)
            do {
                for await partial in updates {
                    // Clear mail may have run since this update was sent.
                    try Task.checkCancellation()
                    batch = partial
                    if partial.count > 0 { search() }
                    try await Task.sleep(for: .milliseconds(300))
                }
                let mail = try await complete
                try Task.checkCancellation()
                batch = mail
                loading = false
                search()
            } catch {
                // A newer selection or Clear mail owns the state after a cancel.
                guard !Task.isCancelled else { return }
                clear()
                self.error = (error as? MailImport.Failure)?.errorDescription ?? "Could not read this export. Choose a local file."
            }
        }
    }

    private nonisolated static func read(_ urls: [URL], into feed: AsyncStream<MailImport>.Continuation) async throws -> MailImport {
        defer { feed.finish() }
        return try await MailImport.load(urls) { feed.yield($0) }
    }

    /// Replaces the results once new ones are ready, so the list stays put while typing.
    func search() {
        worker?.cancel()
        worker = nil
        guard let batch, let query else {
            results = MailResults()
            terms = []
            error = nil
            settled = true
            return updated()
        }
        let known = Dictionary(results.groups.flatMap(\.letters).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        worker = Task { [newest = newest && alone, grouped = grouped || !alone, limit] in
            do {
                let search = try MailSearch(query, typing: true)
                let found = try await search.results(batch, newest: newest, grouped: grouped, limit: limit, known: known)
                try Task.checkCancellation()
                terms = search.highlights
                results = found
                error = nil
                settled = true
                updated()
            } catch {
                guard !Task.isCancelled else { return }
                // Messages for an earlier query must not pass for the answer to this one.
                results = MailResults()
                terms = []
                self.error = error.localizedDescription
                settled = true
                updated()
            }
        }
    }

    func showMore() {
        guard results.shown >= limit, results.shown < results.messages else { return }
        limit = results.shown + 2 * Self.page
        search()
    }

    func openMail(_ url: URL) {
        guard !demo, let mail = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") else { return }
        NSWorkspace.shared.open([url], withApplicationAt: mail, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// Where a question stands.
enum AnswerState: Sendable {
    case working(Answerer.Step)
    case done(Answer, unsearched: [String])
    case failed(String)
}

/// The history of a document, in place of the preview.
struct Trace: Sendable {
    enum State: Sendable {
        case working
        case done(DocumentHistory)
        case failed(String)
    }
    let name: String
    let seed: DocumentSeed
    var state = State.working
}

/// The one search box: asks files and mail, and puts what they find in one list.
@MainActor
final class SearchModel: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { ask() } } }
    @Published var scope = Scope.all { didSet { if scope != oldValue { ask() } } }
    @Published private(set) var rows: [Row] = []
    @Published private(set) var selected: String? { didSet { if selected != oldValue { closeHistory() } } }
    /// Changes with the first row. The list is then made anew, because AppKit warns, and says it
    /// will one day stop the app, when many rows are put in above one that stays.
    private(set) var edition = 0
    /// What went wrong with an action on a result. The results stay.
    @Published private(set) var notice: String?
    private(set) var plan = SearchPlan("", scope: .all)
    let files: FileModel
    let mail = MailModel()
    /// What has become of the question that was asked. nil while searching.
    @Published private(set) var reply: AnswerState?
    /// The document being followed. nil shows the selected result.
    @Published private(set) var trace: Trace?
    private var tracing: Task<Void, Never>?
    /// Replaced in checks.
    var tracer: (SearchModel) -> DocumentTracer = { model in
        let (engine, helper) = model.files.tracing
        return DocumentTracer(engine: engine, mail: model.mail.batch, helper: helper)
    }
    var answerer = Answerer()
    private var answering: Task<Void, Never>?
    /// Opens a file. False when it cannot.
    var opener: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    /// The selection stays where it is as more results come in.
    private var pinned = false
    /// A result was picked by hand. Those listed stay in place, and later ones join below.
    private var touched = false
    /// When Return was pressed before the results were ready.
    private var opensFirst: Date?
    private var relays: [AnyCancellable] = []

    init(files: FileModel? = nil) {
        self.files = files ?? FileModel()
        let files = self.files
        files.names.updated = { [weak self] in self?.refresh() }
        files.inside.updated = { [weak self] in self?.refresh() }
        files.documents.updated = { [weak self] in self?.refresh() }
        mail.updated = { [weak self] in self?.refresh() }
        // An answer must not outlive what it quotes.
        mail.cleared = { [weak self] in self?.forget() }
        files.forgotten = { [weak self] in self?.forget() }
        relays = [files.objectWillChange.sink { [weak self] in self?.objectWillChange.send() },
                  mail.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }]
    }

    var row: Row? { rows.first { $0.id == selected } }
    var searched: Bool { plan.names != nil || plan.inside != nil || plan.mail != nil }
    /// The results answer what was typed. Text inside files may still join them, unless it is all that was asked.
    private var quick: Bool {
        (files.names.settled || files.names.progress != nil) && mail.settled
            && ((files.inside.settled && files.documents.settled) || plan.names != nil || plan.mail != nil)
    }
    var finished: Bool { quick && files.names.settled && files.inside.settled && files.documents.settled && !files.names.looking
        && !files.inside.looking && !files.documents.looking && !mail.loading }
    /// What stopped a source from answering.
    var problem: String? {
        searched ? files.names.error ?? files.inside.error ?? files.documents.error ?? mail.error : plan.note ?? files.error ?? mail.error
    }

    /// The words to mark in an answer's sources.
    var marks: [String]? { if case .done(let answer, _)? = reply { answer.marks } else { nil } }

    /// Answer the question in the box from files and mail.
    func answer() {
        guard let question = Question(query) else { return }
        dismiss()
        let usesFiles = scope != .mail, usesMail = scope == .all || scope == .mail
        let (finders, gaps) = places(files: usesFiles, mail: usesMail)
        guard !finders.isEmpty else {
            reply = .failed(usesMail && !usesFiles ? "Open exported mail first, then ask again." : "There is nothing to answer from yet. Index this Mac or open exported mail, then ask again.")
            return refresh()
        }
        reply = .working(.looking)
        opensFirst = nil
        notice = nil
        refresh()
        answering = Task { [answerer, finders] in
            let (steps, feed) = AsyncStream.makeStream(of: Answerer.Step.self)
            let work = Task.detached {
                defer { feed.finish() }
                return try await answerer.answer(question, finders) { feed.yield($0) }
            }
            await withTaskCancellationHandler {
                for await step in steps where !Task.isCancelled { reply = .working(step) }
                let result = await work.result
                guard !Task.isCancelled else { return }
                switch result {
                case .success(let answer): reply = .done(answer, unsearched: answer.gaps + gaps)
                case .failure(let error): reply = .failed(error.localizedDescription)
                }
                refresh()
            } onCancel: { work.cancel() }
        }
    }

    /// Where to look for passages, and what that leaves out.
    func places(files usesFiles: Bool = true, mail usesMail: Bool = true) -> (finders: [Answerer.Finder], gaps: [String]) {
        var finders = usesFiles ? files.finders : []
        if usesMail, let batch = mail.batch { finders.append(.mail(batch)) }
        return (finders, gaps(files: usesFiles, mail: usesMail))
    }

    /// Called before mail is cleared or the text of documents is deleted.
    var forgotten: () -> Void = {}
    private func forget() {
        forgotten()
        closeHistory()
        dismiss()
    }

    /// What an answer cannot know about.
    private func gaps(files usesFiles: Bool, mail usesMail: Bool) -> [String] {
        var gaps: [String] = []
        if !usesFiles || !files.started { gaps.append("files") } else {
            if files.reading?.on == true, let reading = files.reading {
                let waiting = reading.unread + reading.scans, closed = reading.locked + reading.failed + reading.denied + reading.away
                if waiting > 0 { gaps.append("\(waiting) PDFs and scans still to be read") }
                if closed > 0 { gaps.append("\(closed) PDFs and scans that could not be read in full") }
            } else { gaps.append("PDFs and scans") }
            if !files.fullDiskAccess { gaps.append("protected folders") }
            if files.progress != nil || files.names.progress != nil { gaps.append("files that are still being listed") }
            gaps += ["Word and Excel files", "text files in iCloud Drive or over 1 MB"]
        }
        if !usesMail || mail.batch == nil { gaps.append("mail") } else {
            if mail.loading { gaps.append("mail that is still being read") }
            gaps.append("mail attachments")
        }
        return gaps
    }

    /// Show who sent a document, where its copies are and which one is final.
    func follow(_ seed: DocumentSeed, name: String) {
        closeHistory()
        // The list may still be filling up. The selection, and with it the history, stays.
        (pinned, touched) = (true, true)
        opensFirst = nil
        notice = nil
        trace = Trace(name: name, seed: seed)
        var gaps: [String] = []
        if !files.started { gaps.append("files") } else {
            if !files.fullDiskAccess { gaps.append("protected folders") }
            gaps.append("folders that apps keep for themselves")
        }
        if mail.batch == nil { gaps.append("mail") } else if mail.loading { gaps.append("mail that is still being read") }
        let tracer = tracer(self)
        tracing = Task { [gaps] in
            let work = Task.detached(priority: .userInitiated) { try await tracer.trace(seed) }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            switch result {
            case .success(var history):
                history.gaps += gaps
                trace?.state = .done(history)
            case .failure(let error): trace?.state = .failed(error.localizedDescription)
            }
        }
    }

    func closeHistory() {
        tracing?.cancel()
        tracing = nil
        if trace != nil { trace = nil }
    }

    /// Back to the search results.
    func dismiss() {
        answering?.cancel()
        answering = nil
        guard reply != nil else { return }
        reply = nil
        (pinned, touched) = (false, false)
        refresh()
    }

    private func ask(again: Bool = false) {
        answering?.cancel()
        answering = nil
        closeHistory()
        reply = nil
        plan = SearchPlan(query, scope: scope)
        pinned = false
        touched = false
        asked = Date()
        complete = false
        opensFirst = nil
        notice = nil
        // Each of these may answer at once, with the others still to be asked.
        asking = true
        files.ask(names: plan.names, inside: plan.inside, again: again)
        mail.ask(plan.mail, alone: scope == .mail)
        asking = false
        refresh()
    }
    private var asking = false
    private var asked = Date()
    /// Every source had answered at the last refresh.
    private var complete = false

    private func refresh() {
        guard !asking else { return }
        if let reply {
            // Search results that come in now are for when the answer is closed.
            var found: [Row] = []
            if case .done(let answer, _) = reply { found = answer.rows }
            guard found.map(\.id) != rows.map(\.id) || found.isEmpty else { return }
            edition += 1
            rows = found
            selected = rows.first?.id
            return
        }
        // Documents may be read for hours. What has been on show for a moment stays selected, whatever they bring.
        if complete, !rows.isEmpty, asked.timeIntervalSinceNow < -2 { pinned = true }
        // Taken in turn, so that a hundred matches in code do not push every document down.
        let text = files.inside.reply.hits, documents = files.documents.reply.hits
        let inside = (0..<max(text.count, documents.count)).flatMap { documents.dropFirst($0).prefix(1) + text.dropFirst($0).prefix(1) }
        var found = Ranking.rows(names: files.names.reply.hits, inside: inside, mail: mail.results.groups,
                                 terms: plan.terms, merged: scope == .all)
        // Mail on its own has an order that the reader chose.
        if touched, scope != .mail {
            let now = Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0) }), listed = Set(rows.map(\.id))
            found = rows.compactMap { now[$0.id] } + found.filter { !listed.contains($0.id) }
        }
        if found.first?.id != rows.first?.id { edition += 1 }
        rows = found
        if !pinned || !rows.contains(where: { $0.id == selected }) { selected = rows.first?.id }
        // The best result may be the text inside a file, so the top stays selected until that is in.
        // Files read only in part are read again shortly, and may hold the best result.
        let again = (files.inside.looking && files.inside.reply.unread == 0) || files.documents.looking
        complete = quick && files.inside.settled && files.documents.settled && !again
        // While documents are being read, a better one may come any moment.
        if complete, !files.growing, !rows.isEmpty { pinned = true }
        // After a longer wait, a file opening would be a surprise.
        if let asked = opensFirst, quick, let row {
            opensFirst = nil
            if asked.timeIntervalSinceNow > -2 { open(row) }
        }
    }

    func startFiles() {
        files.start()
        ask(again: true)
    }

    func restartFiles() {
        Task {
            do {
                try await files.restart()
                ask(again: true)
            } catch { notice = error.localizedDescription }
        }
    }

    func choose(_ id: String?) {
        guard let id, id != selected else { return }
        selected = id
        pinned = true
        touched = true
        opensFirst = nil
    }

    func move(_ step: Int) {
        guard let at = rows.firstIndex(where: { $0.id == selected }) else { return }
        choose(rows[min(max(at + step, 0), rows.count - 1)].id)
    }

    /// Return: open the selected result, once the results match what was typed.
    /// A question is asked first. Once it is answered, Return opens its source.
    func submit() {
        switch reply {
        case .working: return
        case .done: if let row { open(row) }; return
        case .failed: return answer()
        case nil: if Question.asks(query) { return answer() }
        }
        guard searched else { return }
        if quick, let row { open(row) } else { opensFirst = Date() }
    }

    func open(_ row: Row) {
        switch row.item {
        case .file(let hit): open(hit)
        case .mail(let group): if let letter = group.letters.first { open(letter) }
        }
    }

    func open(_ hit: FileHit) {
        if !opener(hit.url) { notice = "Could not open \(hit.name). It may have been moved or deleted." }
    }

    func open(_ letter: Letter) {
        if mail.demo { notice = "Sample mail is not in Apple Mail." }
        else if let url = letter.mailURL { mail.openMail(url) }
        else { notice = "This message has no ID to find it by in Apple Mail." }
    }

    func reveal(_ hit: FileHit) { NSWorkspace.shared.activateFileViewerSelecting([hit.url]) }

    func copyPath(_ hit: FileHit) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hit.path, forType: .string)
    }
}
