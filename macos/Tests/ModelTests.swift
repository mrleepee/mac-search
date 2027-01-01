import Foundation

/// Checks what is selected, shown and opened while answers come in at different times.
@main enum ModelTests {
    /// A source that answers when told to.
    actor Source {
        private var waiting: [(FileRequest, CheckedContinuation<FileReply, any Error>)] = []
        func ask(_ request: FileRequest) async throws -> FileReply {
            try await withCheckedThrowingContinuation { waiting.append((request, $0)) }
        }
        /// Answers the oldest question, once it has been asked. Returns it.
        func answer(_ result: Result<[FileHit], any Error>, partial: Bool = false) async throws -> FileRequest {
            for _ in 0..<2000 where waiting.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            guard !waiting.isEmpty else { fatalError("nothing was asked") }
            let (request, reply) = waiting.removeFirst()
            reply.resume(with: result.map { FileReply(hits: $0, partial: partial) })
            return request
        }
    }

    final class Switch: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        var prompt: String { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }

    @MainActor static func main() async throws {
        var checks = 0
        func check(_ success: Bool, _ label: String) {
            guard success else { fatalError(label) }
            checks += 1
        }
        func file(_ name: String, _ line: String? = nil) -> FileHit {
            FileHit(path: "/Users/a/Docs/" + name, isFolder: false, size: 1, modified: nil, lines: line.map { [.init(number: 1, text: $0)] } ?? [])
        }
        let names = Source(), inside = Source()
        let model = SearchModel(files: FileModel(names: Lookup { request, _ in try await names.ask(request) },
                                                 inside: Lookup(pause: .milliseconds(1)) { request, _ in try await inside.ask(request) }))
        var opened: [String] = []
        model.opener = { opened.append($0.lastPathComponent); return true }
        func until(_ label: String, _ done: () -> Bool) async throws {
            for _ in 0..<2000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
            check(done(), label)
        }
        func top() -> String? { model.rows.first.map(\.id)?.components(separatedBy: "/").last }
        func selected() -> String? { model.selected?.components(separatedBy: "/").last }

        model.query = "lease"
        _ = try await names.answer(.success([file("release.txt")]))
        try await until("names first") { selected() == "release.txt" }
        check(!model.finished, "text inside files is still to come")
        _ = try await inside.answer(.success([file("terms.txt", "The lease ends.")]))
        try await until("the best result is selected when it comes late") { selected() == "terms.txt" && top() == "terms.txt" }
        check(model.finished && model.rows.count == 2, "finished")
        model.submit()
        check(opened == ["terms.txt"], "Return opens it")

        model.query = "clause"
        _ = try await names.answer(.success([file("c-l-a-use.txt")]))
        _ = try await inside.answer(.success([]), partial: true)
        try await until("files read in part are read again") { model.files.inside.looking && selected() == "c-l-a-use.txt" }
        _ = try await inside.answer(.success([file("terms.txt", "a clause")]))
        try await until("the second reading still selects the best result") { selected() == "terms.txt" && top() == "terms.txt" }

        model.query = "leases"
        _ = try await names.answer(.success([file("releases.txt"), file("b leases.txt")]))
        try await until("two names") { model.rows.count == 2 && model.files.names.settled }
        model.move(1)
        let picked = model.selected, order = model.rows.map(\.id)
        _ = try await inside.answer(.success([file("leases.txt", "leases")]))
        try await until("a late result") { model.rows.count == 3 }
        check(model.selected == picked && Array(model.rows.map(\.id).prefix(2)) == order, "nothing moves once a result is picked")

        model.query = "first"
        model.submit()
        check(opened.count == 1, "Return waits for the answer")
        _ = try await names.answer(.success([file("first.txt")]))
        try await until("then opens it") { opened.last == "first.txt" }
        _ = try await inside.answer(.success([]))

        model.scope = .contents
        model.query = "studio lease"
        _ = try await inside.answer(.success([file("old.txt", "studio lease")]))
        try await until("text in a file") { selected() == "old.txt" && model.files.inside.settled }
        model.query = "studio"
        check(selected() == "old.txt", "lines that still match stay")
        model.submit()
        check(opened.last == "first.txt", "but are not opened as the answer")
        _ = try await inside.answer(.success([file("studio.txt", "studio"), file("old.txt", "studio lease")]))
        try await until("the new answer is") { opened.last == "studio.txt" }

        // Text inside PDFs comes from a source of its own.
        let code = Source(), pages = Source()
        let both = SearchModel(files: FileModel(names: Lookup { _, _ in FileReply() }, inside: Lookup { request, _ in try await code.ask(request) },
                                                documents: Lookup { request, _ in try await pages.ask(request) }))
        both.scope = .contents
        both.query = "break clause"
        _ = try await code.answer(.success([file("a.txt", "break clause"), file("b.txt", "break clause")]))
        try await until("text in files") { both.rows.count == 2 }
        check(!both.finished, "documents are still to come")
        check(try await pages.answer(.success([file("lease.pdf", "The break clause applies.")])).pattern == "break clause", "documents get the same question")
        // More documents are read, each update soon after the last, and the last one brings nothing itself.
        try await until("documents join in turn") { both.finished && both.rows.map { $0.id.components(separatedBy: "/").last } == ["lease.pdf", "a.txt", "b.txt"] }

        both.files.show(DocumentStatus(on: true, read: 1, unread: 2))
        _ = try await pages.answer(.success([file("lease.pdf", "The break, clause applies.")]))
        try await until("asked again when turned on") { both.files.documents.settled && both.files.documents.reply.hits.first?.lines.first?.text.contains(",") == true }
        both.files.show(DocumentStatus(on: true, read: 2, unread: 1))
        check(both.files.documents.settled, "not for every document")
        both.files.show(DocumentStatus(on: true, read: 2, unread: 0, locked: 1))
        check(!both.files.documents.settled && both.files.documents.reply.hits.count == 1, "asked again at the end, keeping what is on show")
        _ = try await pages.answer(.success([file("lease.pdf", "The break, clause applies."), file("new.pdf", "break clause")]))
        try await until("the one in between is found") { both.finished && both.rows.count == 4 }

        model.scope = .names
        _ = try await names.answer(.success([]))
        model.query = "indexing"
        _ = try await names.answer(.failure(FileFailure.indexing("indexing: 1M")))
        try await until("the first index") { model.files.names.progress != nil }
        check(model.rows.isEmpty && !model.finished, "no claim of no matches while listing files")
        _ = try await names.answer(.success([]))
        try await until("then an answer") { model.finished && model.files.names.progress == nil }

        model.scope = .mail
        model.query = "from:alex"
        model.mail.load([])
        try await until("mail") { model.rows.count == 1 }
        model.query = "from:alex after:2026-13-45"
        try await until("a date that is not one") { model.problem != nil }
        check(model.rows.isEmpty, "no messages from the query before")
        model.query = "from:alex"
        try await until("mail again") { model.rows.count == 1 && model.problem == nil }

        // A question, answered from the sample mail by a stand-in for the model.
        let asked = Switch()
        model.answerer = Answerer(model: { LocalModel(name: "stand-in") { _, prompt, _, _ in
            guard prompt.contains("Passages:") else { return Data(#"{"words":["booking"]}"#.utf8) }
            asked.prompt = prompt
            return Data(#"{"found":true,"answer":"At 08:30.","sources":[{"passage":1,"quote":"Departure from Madrid at 08:30"}]}"#.utf8)
        } })
        model.scope = .all
        model.query = "When does the train leave Madrid?"
        check(model.reply == nil, "nothing is asked while typing")
        model.submit()
        try await until("an answer") { if case .done? = model.reply { true } else { false } }
        guard case .done(let answer, let unsearched)? = model.reply else { fatalError("answer") }
        check(answer.text == "At 08:30." && answer.caution == nil && unsearched.contains("mail attachments"), "the answer, and what it leaves out")
        check(model.rows.count == 1 && model.row?.kind == .mail && model.marks?.first == "Departure from Madrid at 08:30", "its source is selected and marked")
        check(asked.prompt.contains("Sof\u{ED}a Ramos") && asked.prompt.contains("20 October 2026"), "the model sees who wrote and when")
        model.submit()
        check(model.notice != nil, "Return opens the source")
        model.mail.load([])
        check(model.reply == nil, "an answer goes with its mail")
        model.query = "When does the train leave Madrid"
        check(model.reply == nil && model.marks == nil, "typing goes back to searching")
        _ = try await names.answer(.success([]))
        _ = try await inside.answer(.success([]))
        model.mail.clear()
        model.answer()
        check({ if case .failed? = model.reply { true } else { false } }(), "nothing to answer from")
        model.dismiss()
        check(model.reply == nil, "closed")
        print("Passed \(checks) search box checks")
    }
}
