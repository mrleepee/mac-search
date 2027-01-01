import AppKit
import Combine
import Foundation

/// One request as the user looks it over: what was found for it, and what is picked.
@MainActor
final class AgentReview: ObservableObject {
    /// What to look for. It starts as the agent's question, and the user can change it.
    @Published var words: String
    @Published private(set) var findings = Findings()
    @Published var picks = Picks()
    /// Sources shown with the lines around what was found.
    @Published var wide = Set<String>()
    @Published private(set) var looking = false
    @Published private(set) var problem: String?
    private var work: Task<Void, Never>?
    private let places: @MainActor () -> (finders: [Answerer.Finder], gaps: [String])

    init(_ question: String, places: @escaping @MainActor () -> (finders: [Answerer.Finder], gaps: [String])) {
        words = question
        self.places = places
    }

    /// Everything that would be sent, to the byte.
    var text: String? { picks.text(findings.sources) }
    var fits: Bool { (text?.utf8.count ?? 0) <= Picks.most }

    func look() {
        work?.cancel()
        problem = nil
        let (finders, gaps) = places()
        guard let question = Question(words) else { return stop("Type some words to look for.") }
        guard !finders.isEmpty else { return stop("Nothing is open to search. Index this Mac or open exported mail first.") }
        looking = true
        work = Task {
            do {
                var found = try await Self.find(question, finders)
                try Task.checkCancellation()
                // What is picked stays on show, whatever else is looked for. Lines may have been picked during the search.
                let kept = picks.used(findings.sources), held = Set(kept.map(\.id))
                found.sources = kept + found.sources.filter { !held.contains($0.id) }
                found.gaps += gaps
                findings = found
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
            }
            looking = false
        }
    }

    private func stop(_ problem: String) {
        findings = Findings(sources: picks.used(findings.sources))
        looking = false
        self.problem = problem
    }

    private nonisolated static func find(_ question: Question, _ finders: [Answerer.Finder]) async throws -> Findings {
        try await Findings.find(question, finders)
    }

    /// The mail was closed or the text of documents deleted, so nothing of it may stay.
    func clear() {
        work?.cancel()
        looking = false
        findings = Findings()
        picks = Picks()
        problem = "What was found has been closed. Look again."
    }
}

/// The agents, what they ask, and what the user decides.
@MainActor
final class AgentModel: ObservableObject {
    enum Page: Hashable { case request(UUID), agents, history }

    @Published private(set) var view = ApprovalDesk.View()
    @Published var page: Page? = .agents
    @Published private(set) var error: String?
    /// The agent just added, with its key. Shown until it is closed.
    @Published private(set) var fresh: (agent: Agent, key: String)?
    /// A request came in, from an agent of this name.
    var arrived: (String) -> Void = { _ in }
    /// The first agent was added.
    var began: () -> Void = {}

    private let desk: ApprovalDesk
    private let server: AgentServer
    private let places: @MainActor () -> (finders: [Answerer.Finder], gaps: [String])
    private var reviews: [UUID: AgentReview] = [:]
    private var seen = Set<UUID>()
    private var ticking: Task<Void, Never>?

    init(folder: URL, places: @escaping @MainActor () -> (finders: [Answerer.Finder], gaps: [String])) {
        desk = ApprovalDesk(folder: folder)
        server = AgentServer(desk, path: folder.appendingPathComponent("agents.sock").path)
        self.places = places
        desk.onChange { [weak self] in Task { @MainActor in self?.refresh() } }
        refresh()
        serve()
    }

    var waiting: [AgentRequest] { view.requests.filter { $0.state == .waiting } }
    var request: AgentRequest? { if case .request(let id)? = page { view.requests.first { $0.id == id } } else { nil } }

    /// Listens only while there is an agent to listen to.
    func serve() {
        do {
            if view.agents.isEmpty { server.stop() } else { try server.start() }
            server.prune()
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func refresh() {
        let now = desk.view()
        if now != view { view = now }
        let open = Set(now.requests.map(\.id))
        reviews = reviews.filter { open.contains($0.key) }
        for request in now.requests where seen.insert(request.id).inserted { arrived(request.name) }
        seen.formIntersection(open)
        // Time runs out without anyone doing anything.
        if open.isEmpty {
            ticking?.cancel()
            ticking = nil
        } else if ticking == nil {
            ticking = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    self?.refresh()
                }
            }
        }
    }

    /// The review of a request. Its search starts when it is first looked at.
    func review(_ request: AgentRequest) -> AgentReview {
        if let review = reviews[request.id] { return review }
        let review = AgentReview(request.question, places: places)
        reviews[request.id] = review
        return review
    }

    /// Lets the agent collect `shown`, the text on show when the user approved it, once.
    func approve(_ request: AgentRequest, shown: String?) {
        guard let review = reviews[request.id], review.fits, let text = review.text, text == shown else { return }
        let used = review.picks.used(review.findings.sources), stamps = used.compactMap(\.stamp)
        if !desk.approve(request.id, text: text, sources: used.count, holds: { stamps.allSatisfy(\.holds) }) {
            error = "That request had already closed. Nothing was shared."
        }
        refresh()
    }

    func decline(_ request: AgentRequest) {
        desk.decline(request.id)
        refresh()
        page = waiting.first.map { .request($0.id) } ?? .history
    }

    /// Takes back what was approved but not collected. With `sources`, what was found goes too.
    func withdraw(sources: Bool) {
        desk.withdraw()
        if sources { for review in reviews.values { review.clear() } }
        refresh()
    }

    func add(_ name: String) {
        do {
            let first = view.agents.isEmpty
            fresh = try desk.add(name)
            refresh()
            serve()
            if first { began() }
        } catch { self.error = "The agent could not be added: \(error.localizedDescription)" }
    }

    func closeKey() { fresh = nil }

    func remove(_ agent: Agent) {
        do {
            if fresh?.agent.id == agent.id { fresh = nil }
            defer { refresh() }
            try desk.remove(agent.id)
            refresh()
            serve()
        } catch { self.error = "The list of agents could not be saved, so \(agent.name) may be back when Mac Search opens again: \(error.localizedDescription)" }
    }

    func clearHistory() {
        do { try desk.clearHistory() } catch { self.error = error.localizedDescription }
        refresh()
    }

    // MARK: Setting up an agent

    nonisolated static func settings(_ key: String, engine: String) -> [String: Any] { ["command": engine, "args": ["agent"], "env": ["MAC_SEARCH_KEY": key]] }

    private nonisolated static func json(_ value: Any, pretty: Bool = false) -> String {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        return (try? JSONSerialization.data(withJSONObject: value, options: pretty ? options.union(.prettyPrinted) : options)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// For agents that keep their servers in a file.
    nonisolated static func file(_ key: String, engine: String) -> String { json(["mcpServers": ["mac-search": settings(key, engine: engine)]], pretty: true) }

    /// For Claude Code, in a terminal.
    nonisolated static func command(_ key: String, engine: String) -> String {
        let quoted = json(settings(key, engine: engine).merging(["type": "stdio"]) { a, _ in a }).replacingOccurrences(of: "'", with: #"'\''"#)
        return "claude mcp add-json --scope user mac-search '\(quoted)'"
    }

    static var engine: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/fsearch").path }

    func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
        // Clipboard managers leave these out of their history.
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }
}
