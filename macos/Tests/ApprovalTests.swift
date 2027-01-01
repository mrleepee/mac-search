import Darwin
import Foundation

/// Checks that an agent gets what was approved, once, and learns nothing else. With the path of a built `fsearch`, two
/// agents also ask through its real MCP server.
@main enum ApprovalTests {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval = 1000
        var now: TimeInterval { lock.withLock { value } }
        func pass(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    /// A client of the socket.
    final class Line {
        let file = socket(AF_UNIX, SOCK_STREAM, 0)
        init(_ path: String) {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
            func reach() -> Int32 { withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(file, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } }
            // Refused for a moment when many come at once, as only so many can wait to be let in.
            var done = reach(), tries = 0
            while done != 0, errno == ECONNREFUSED, tries < 200 { usleep(5000); tries += 1; done = reach() }
            guard done == 0 else { fatalError("cannot connect") }
            var on: Int32 = 1
            setsockopt(file, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        deinit { shut() }
        private var open = true
        func shut() { if open { close(file); open = false } }
        func say(_ fields: [String: String]) -> [String: String]? { send(try! JSONSerialization.data(withJSONObject: fields)) }
        func send(_ data: Data) -> [String: String]? {
            post(data)
            return hear()
        }
        func post(_ data: Data) { _ = (data + [10]).withUnsafeBytes { write(file, $0.baseAddress!, $0.count) } }
        func hear() -> [String: String]? {
            var line = Data(), byte: UInt8 = 0
            while read(file, &byte, 1) == 1 {
                if byte == 10 { return (try? JSONSerialization.jsonObject(with: line)) as? [String: String] }
                line.append(byte)
            }
            return nil
        }
    }

    /// An agent's MCP server, run as an agent would.
    final class Server: @unchecked Sendable {
        private let process = Process(), input = Pipe(), output = Pipe()
        init(_ engine: String, home: String, key: String) throws {
            process.executableURL = URL(fileURLWithPath: engine)
            process.arguments = ["agent"]
            process.environment = ["HOME": home, "MAC_SEARCH_KEY": key]
            process.standardInput = input
            process.standardOutput = output
            try process.run()
        }
        func call(_ tool: String, _ arguments: [String: String]) -> String {
            let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments]]
            input.fileHandleForWriting.write(try! JSONSerialization.data(withJSONObject: message) + [10])
            var line = Data()
            while let byte = try? output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte[0] != 10 { line += byte }
            let reply = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], result = reply?["result"] as? [String: Any]
            return (result?["content"] as? [[String: Any]])?.first?["text"] as? String ?? "no answer"
        }
        func stop() {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
    }

    @MainActor static func main() async throws {
        var checks = 0
        func check(_ success: Bool, _ label: String) {
            guard success else { fatalError(label) }
            checks += 1
        }
        func until(_ label: String, _ done: () -> Bool) async throws {
            for _ in 0..<2000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
            check(done(), label)
        }
        // Short, as a socket's path has little room.
        let root = URL(fileURLWithPath: "/private/tmp/ms-\(getpid())")
        defer { try? FileManager.default.removeItem(at: root) }
        func folder(_ name: String) -> URL { root.appendingPathComponent(name) }

        // What is shown, and what would be sent.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let note = folder("design.txt")
        let text = "Design note\nretryPolicy waits 5 seconds.\nAlex Chen wrote it, alex.chen@example.test.\n\npassword: hunter2\nAsk Alex’s team about retryPolicy.\nThe end"
        try text.write(to: note, atomically: true, encoding: .utf8)
        @Sendable func candidate(_ file: URL, _ text: String, page: Int? = nil) -> Candidate {
            Candidate(origin: .file(FileHit(path: file.path, isFolder: false, size: Int64(text.utf8.count), modified: Date())), page: page, text: text)
        }
        func finder(_ files: [(URL, String)]) -> Answerer.Finder {
            .init(name: "text files") { terms in
                Found(candidates: files.map { candidate($0.0, $0.1) }, counts: terms.map { _ in files.count }, total: files.count)
            }
        }
        let question = Question("What is the retryPolicy?")!
        var found = try await Findings.find(question, [finder([(note, text)])])
        check(found.sources.count == 1 && found.withheld == 0 && found.changed == 0, "a source")
        let source = found.sources[0]
        check(source.lines.map(\.text) == text.split(separator: "\n").map(String.init) && source.lines.filter(\.secret).map(\.text) == ["password: hunter2"], "lines, and a password among them")
        var picks = Picks()
        check(picks.text(found.sources) == nil, "nothing is picked at the start")
        picks.toggle(source.lines[3], in: source)
        check(picks.lines.isEmpty, "a password cannot be picked")
        for at in [1, 2, 4] { picks.toggle(source.lines[at], in: source) }
        check(picks.text(found.sources) == Picks.opening + "\n\n[1]\nretryPolicy waits 5 seconds.\nAlex Chen wrote it, alex.chen@example.test.\n…\nAsk Alex’s team about retryPolicy.", "only what is picked, and no name")
        picks.toggle(word: "Alex")
        picks.toggle(word: "alex.chen@example.test.")
        picks.named.insert(source.id)
        check(picks.text(found.sources) == Picks.opening + "\n\n[1] design.txt\nretryPolicy waits 5 seconds.\n[hidden] [hidden] wrote it, [hidden].\n…\nAsk [hidden]’s team about retryPolicy.", "a hidden word is hidden everywhere")
        picks.toggle(word: "design.txt")
        check(picks.text(found.sources)?.contains("[1] [hidden]\n") == true, "in the name as well")
        picks.toggle(word: "design.txt")
        check(picks.text(found.sources)?.contains("design.txt") == true, "and shown again")
        picks.toggle(source.lines[1], in: source)
        check(picks.text(found.sources)?.contains("waits") == false, "a line can be left out again")

        check(Source.clean("a\u{200B}b\u{202E}c\u{E0041}\u{FE0F}\td\u{7} \u{A0}") == "abc d", "marks that cannot be seen are gone")
        let long = Substring(String(repeating: "This sentence says one thing and then it stops. ", count: 6))
        check(Source.cut(long).count == 6 && Source.cut(long).joined() == String(long), "long lines go in sentences")
        check(Source.cut(Substring(String(repeating: "x", count: 1000))).map(\.count) == [400, 400, 200], "and endless words in pieces")
        for secret in ["DB_PASSWORD=x1", "The PIN is 1234", "api-key: abc", "Authorization: Bearer abcdefghij0123456789", "token ghp_abcdefghij0123456789"] { check(Secrets.holds(secret), secret) }
        for secret in ["PGPASSWORD=abc", "dbPassword: abc", "Passwords: abc", "clientSecret = abc"] { check(Secrets.holds(secret), secret) }
        for plain in ["The secretary is away", "Passwords are changed yearly", "Slovakia, a task-based plan", "Spinning is fun"] { check(!Secrets.holds(plain), plain) }
        check(Secrets.label("Password:") && !Secrets.label("No password needed here"), "the line below a label")
        let below = Source(candidate(note, "lease\nPassword:\n\nhunter2\nrent"), try Passage.best([Found(candidates: [candidate(note, "lease\nPassword:\n\nhunter2\nrent")], counts: [1], total: 1)], Question("lease")!.terms), stamp: nil)
        check(below?.lines.filter(\.secret).map(\.text) == ["hunter2"], "is a secret too")

        var some = Picks()
        for (piece, text, left) in [("£1,250.", "Pay £1,250. Then 1,250 more", "Pay £[hidden]. Then [hidden] more"), ("3/12/1984", "Born 3/12/1984", "Born [hidden]"),
                                    ("J.Smith", "By J.Smith", "By [hidden]"), ("Alex’s", "Alex’s cat isn’t ours", "[hidden]’s cat isn’t ours"), ("finance", "The ﬁnance team", "The [hidden] team")] {
            some.hidden = []
            some.toggle(word: piece)
            check(some.hides(piece) && some.cover(text) == left, "\(piece) is hidden whole")
        }
        func lines(_ text: String) throws -> [Source.Line] {
            let one = candidate(note, text)
            return Source(one, try Passage.best([Found(candidates: [one], counts: [1], total: 1)], Question("lease")!.terms), stamp: nil)?.lines ?? []
        }
        let filler = String(repeating: "The lease says a little more about the studio here. ", count: 5)
        let message = try lines(filler + "Your PIN is 4471 for the door. " + filler)
        check(message.count > 8 && message.filter(\.secret).contains { $0.text.contains("4471") } && message.count(where: \.secret) < 4, "a password keeps back its own part of a long message only")
        let pairs = try (0..<40).flatMap { try lines("The lease " + String(repeating: "x", count: 60 + $0) + " has the wifi password: hunter2 and for the office door the PIN is 4471 and the bins go out on Friday. " + filler) }
        check(!pairs.contains { !$0.secret && ($0.text.contains("hunter2") || $0.text.contains("4471")) }, "nor does one password hide the next")
        let endless = String(repeating: "k9", count: 500)
        check(try !lines("lease password: " + endless + " and " + filler).contains { !$0.secret && $0.text.contains("k9k9") }, "a password of any length")
        check(try lines("lease\npass\u{200B}word: abc\napi\u{A0}key: abc").map(\.secret) == [false, true, true], "marks that cannot be seen do not hide a password")
        let titled = Candidate(origin: .mail(Letter(id: 1, messageID: "", sent: nil, from: "a@example.test", to: "", subject: "Your password: hunter2", body: "lease", account: "", mailbox: "", attachments: [])), text: "lease")
        let letter = Source(titled, try Passage.best([Found(candidates: [titled], counts: [1], total: 1)], Question("lease")!.terms), stamp: nil)!
        some = Picks()
        some.toggle(letter.lines[0], in: letter)
        some.named.insert(letter.id)
        check(some.text([letter]) == Picks.opening + "\n\n[1]\nlease", "a name with a password in it is not told")
        let tall = (1...300).map { "line \($0)" + ($0 == 100 ? " lease" : $0 == 130 ? " rent" : "") }.joined(separator: "\n")
        let rent = candidate(note, tall)
        let other1 = Source(rent, try Passage.best([Found(candidates: [rent], counts: [1], total: 1)], Question("rent")!.terms), stamp: nil)!
        check(try lines(tall).allSatisfy { line in other1.lines.allSatisfy { $0.id != line.id || $0.text == line.text } }, "a line keeps its number, whatever was looked for")

        // What never comes up.
        let keys = folder("passwords.txt"), link = folder("link.txt"), pem = folder("server.txt"), old = folder("old.txt")
        for file in [keys, old] { try "retryPolicy".write(to: file, atomically: true, encoding: .utf8) }
        let block = "retryPolicy\n-----BEGIN RSA PRIVATE KEY-----\nabc"
        try block.write(to: pem, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: note)
        found = try await Findings.find(question, [finder([(keys, "retryPolicy"), (pem, block), (link, text), (old, "retryPolicy before")]), .init(name: "mail") { _ in throw Failed() }])
        check(found.sources.isEmpty && found.withheld == 2 && found.changed == 2 && found.gaps == ["mail"], "keys, links and files that have changed are left out, and said to be")

        // The desk.
        let clock = Clock()
        let desk = ApprovalDesk(folder: folder("desk")) { clock.now }
        let (coder, coderKey) = try desk.add("Code assistant"), (reviewer, reviewerKey) = try desk.add("  Reviewer\n")
        check(reviewer.name == "Reviewer" && coderKey != reviewerKey && coderKey.count == 43, "two agents")
        check(desk.begin("") == nil && desk.begin(coder.key) == nil, "only a key opens a session")
        let one = desk.begin(coderKey)!, two = desk.begin(reviewerKey)!
        func ask(_ session: UUID, _ question: String) -> String {
            guard case .receipt(let receipt) = desk.ask(session, question: question, reason: "To fix it") else { fatalError("no receipt") }
            return receipt
        }
        let first = ask(one, "retry?"), second = ask(two, "retry?")
        check(first != second && desk.view().requests.map(\.name) == ["Code assistant", "Reviewer"], "both ask the same")
        check(ask(one, "retry?") == first && desk.view().requests.count == 2, "asking again is the same request")
        check(desk.approve(desk.view().requests[0].id, text: "five", sources: 1) { true }, "one is approved")
        check(desk.collect(two, first) == .closed && desk.collect(two, second) == .waiting, "the other gets nothing, even with the receipt")
        guard case .text("five", let sent) = desk.collect(one, first) else { fatalError("approved text") }
        check(desk.collect(one, first) == .closed, "once")
        check(desk.view().history.first.map { $0.id == sent && $0.outcome == .sent && $0.bytes == 4 && $0.name == "Code assistant" } == true, "history")
        let other = desk.view().requests[0].id
        desk.decline(other)
        check(desk.view().requests.isEmpty && desk.collect(two, second) == .waiting && ask(two, "retry?") == second, "a refusal looks like waiting")
        check(!desk.approve(other, text: "late", sources: 1) { true }, "and stands")
        let ignored = ask(two, "anything else?")
        clock.pass(ApprovalDesk.open - 1)
        check(desk.collect(two, second) == .waiting && desk.collect(two, ignored) == .waiting, "until the deadline")
        clock.pass(2)
        check(desk.collect(two, second) == .closed && desk.collect(two, ignored) == .closed && desk.collect(two, "made up") == .closed, "then all look the same")
        check(desk.view().history.prefix(2).map(\.outcome) == [.unanswered, .declined], "but not to the user")

        func approved(_ question: String, _ holds: @escaping @Sendable () -> Bool = { true }) -> String {
            let receipt = ask(one, question)
            check(desk.approve(desk.view().requests.last!.id, text: question, sources: 1, holds: holds), "approved")
            return receipt
        }
        var receipt = approved("slow")
        clock.pass(ApprovalDesk.collectable + 1)
        check(desk.collect(one, receipt) == .waiting && desk.view().history[0].outcome == .uncollected, "approval runs out")
        receipt = approved("locked")
        desk.withdraw()
        check(desk.collect(one, receipt) == .waiting && desk.view().history[0].outcome == .withdrawn, "approval is taken back")
        clock.pass(ApprovalDesk.open)
        let stamp = Stamp(note.path)!
        check(stamp.holds, "a file as it was")
        receipt = approved("changed") { stamp.holds }
        try text.replacingOccurrences(of: "5", with: "9").write(to: note, atomically: true, encoding: .utf8)
        check(desk.collect(one, receipt) == .waiting && desk.view().history[0].outcome == .changed, "a file of the same length with other text")
        clock.pass(ApprovalDesk.open)
        // A real clock, as the time an answer takes would give an approval away.
        let live = ApprovalDesk(folder: folder("live")), (_, liveKey) = try live.add("Live"), session = live.begin(liveKey)!
        for withdrawn in [false, true] {
            guard case .receipt(let receipt) = live.ask(session, question: "q\(withdrawn)", reason: "") else { fatalError("live") }
            check(live.approve(live.view().requests.last!.id, text: "x", sources: 1) { if withdrawn { live.withdraw() }; return withdrawn }, "approved")
            let start = Date()
            check(live.collect(session, receipt, wait: 0.6) == .waiting && Date().timeIntervalSince(start) >= 0.6, "an approval that fails takes as long as none")
        }
        receipt = approved("gone")
        check(desk.collect(one, receipt, present: { false }) == .waiting && desk.view().history[0].outcome == .uncollected, "nobody there")
        _ = ask(one, "third")
        receipt = approved("meanwhile") { desk.withdraw(); return true }
        check(desk.collect(one, receipt) == .waiting && desk.view().history[0].outcome == .withdrawn, "taken back at the last moment")
        check(desk.ask(one, question: "fourth", reason: "") == .busy && desk.ask(one, question: " \u{200B}", reason: "") == .empty, "three at a time")
        clock.pass(ApprovalDesk.open)
        clock.pass(3601)
        for number in 0..<20 {
            _ = ask(one, "n\(number)")
            if number % 3 == 2 { clock.pass(ApprovalDesk.open) }
        }
        clock.pass(ApprovalDesk.open)
        check(desk.ask(one, question: "one more", reason: "") == .busy, "twenty in an hour")
        clock.pass(3601)
        _ = ask(one, "last")
        desk.finish(one)
        check(desk.view().requests.isEmpty && desk.view().history[0].outcome == .left && desk.ask(one, question: "x", reason: "") == .unknown, "requests go with their session")
        _ = ask(two, "mine")
        try desk.remove(reviewer.id)
        check(desk.begin(reviewerKey) == nil && desk.ask(two, question: "x", reason: "") == .unknown && desk.view().requests.isEmpty && desk.view().history[0].outcome == .removed, "a removed agent")

        let again = ApprovalDesk(folder: folder("desk")).view()
        check(again.agents == [coder] && again.requests.isEmpty && again.history.count == desk.view().history.count, "only the list and the history are kept")
        for name in ["agents.json", "agent-history.json"] {
            let file = folder("desk").appendingPathComponent(name), saved = try String(contentsOf: file, encoding: .utf8)
            check(![coderKey, "retry?", "five", first].contains(where: saved.contains), "without keys, questions or text in \(name)")
            check((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) == 0o600, "for this user only")
        }
        try desk.clearHistory()
        check(ApprovalDesk(folder: folder("desk")).view().history.isEmpty, "history can be cleared")

        // The window's model and the socket, with two agents that ask at once.
        let home = folder("home"), place = home.appendingPathComponent("Library/Application Support/Mac Search"), path = place.appendingPathComponent("agents.sock").path
        try text.write(to: note, atomically: true, encoding: .utf8)
        let model = AgentModel(folder: place) { ([finder([(note, text)])], ["mail"]) }
        var arrived: [String] = []
        model.arrived = { arrived.append($0) }
        check(!FileManager.default.fileExists(atPath: path), "nothing listens without agents")
        model.add("Code assistant")
        let keyOne = model.fresh!.key
        model.add("Reviewer")
        let keyTwo = model.fresh!.key
        try check(model.error == nil && (FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) == 0o600, "the socket is this user's")
        let copy = AgentModel(folder: place) { ([], []) }
        check(copy.error?.contains("Another copy") == true, "a second copy does not take over")
        check(AgentModel.command("k", engine: "/A'b/fsearch") == #"claude mcp add-json --scope user mac-search '{"args":["agent"],"command":"/A'\''b/fsearch","env":{"MAC_SEARCH_KEY":"k"},"type":"stdio"}'"#, "the command for a terminal")

        check(Line(path).say(["key": "wrong"]) == ["state": "unknown"], "a wrong key")
        check(Line(path).say(["ask": "x"]) == ["state": "unknown"], "no key")
        let a = Line(path), b = Line(path)
        check(a.say(["key": keyOne]) == ["state": "ready"] && b.say(["key": keyTwo]) == ["state": "ready"], "both connect")
        let receiptA = a.say(["ask": "What is the retryPolicy?", "reason": "To fix it"])!["receipt"]!
        let receiptB = b.say(["ask": "What is the retryPolicy?", "reason": "To check it"])!["receipt"]!
        try await until("both are waiting") { model.waiting.count == 2 && arrived.sorted() == ["Code assistant", "Reviewer"] }
        let request = model.waiting.first { $0.name == "Code assistant" }!, review = model.review(request)
        review.look()
        try await until("its search") { !review.looking && review.findings.sources.count == 1 && review.findings.gaps == ["mail"] }
        check(review.text == nil, "nothing is picked for the user")
        model.approve(request, shown: review.text)
        check(model.waiting.count == 2, "and nothing cannot be approved")
        let shown = review.findings.sources[0]
        review.picks.toggle(shown.lines[1], in: shown)
        let preview = review.text!
        review.words = "team"
        review.look()
        // While it looks.
        review.picks.toggle(shown.lines[2], in: shown)
        let preview2 = review.text!
        try await until("other words") { !review.looking }
        check(review.text == preview2 && preview2 != preview, "what is picked stays")
        review.picks.toggle(shown.lines[2], in: shown)
        model.approve(request, shown: preview2)
        check(model.waiting.count == 2, "only what was on show can be approved")
        model.approve(request, shown: review.text)
        check(b.say(["collect": receiptA]) == ["state": "closed"], "the other agent has no use for the receipt")
        check(a.say(["collect": receiptA]) == ["state": "approved", "text": preview], "the text as it was shown, to the byte")
        check(a.say(["collect": receiptA]) == ["state": "closed"], "once")
        check(a.say(["approve": receiptB]) == nil, "there is no way to approve from here")
        // It asked while the user was away, and leaves while it waits.
        b.post(try JSONSerialization.data(withJSONObject: ["collect": receiptB]))
        try await Task.sleep(for: .milliseconds(200))
        b.shut()
        try await until("its request goes with it") { model.view.requests.isEmpty && model.view.history.first?.outcome == .left }
        // Opening a second copy of the app does this too.
        for _ in 0..<300 { Line(path).shut() }
        let flood = Line(path)
        check(flood.say(["key": keyOne]) == ["state": "ready"] && flood.send(Data(repeating: 65, count: 9000)) == nil, "a line without end")

        if CommandLine.arguments.count > 1 {
            let engine = CommandLine.arguments[1]
            let coder = try Server(engine, home: home.path, key: keyOne), reviewer = try Server(engine, home: home.path, key: keyTwo), stranger = try Server(engine, home: home.path, key: "x")
            check(stranger.call("ask_user_files", ["question": "q"]).contains("does not know this agent"), "a stranger")
            func receipt(_ text: String) -> String { String(text.split(separator: "\n")[0].dropFirst("receipt: ".count)) }
            let asked = ["question": "What is the retryPolicy?", "reason": "To fix it"]
            let first = receipt(coder.call("ask_user_files", asked)), second = receipt(reviewer.call("ask_user_files", asked))
            try await until("both ask through MCP") { model.waiting.count == 2 }
            let request = model.waiting.first { $0.name == "Code assistant" }!, other = model.waiting.first { $0.name == "Reviewer" }!
            let review = model.review(request)
            review.look()
            try await until("found") { !review.looking && !review.findings.sources.isEmpty }
            review.picks.toggle(review.findings.sources[0].lines[1], in: review.findings.sources[0])
            review.picks.toggle(word: "retryPolicy")
            let preview = review.text!
            model.decline(other)
            // It is waiting when the user approves.
            let waiting = Task.detached { coder.call("collect_answer", ["receipt": first]) }
            try await Task.sleep(for: .milliseconds(300))
            model.approve(request, shown: preview)
            check(await waiting.value == preview && preview.hasSuffix("[hidden] waits 5 seconds."), "the approved agent gets the line as shown")
            check(reviewer.call("collect_answer", ["receipt": first]).hasPrefix("Closed"), "the other does not")
            check(reviewer.call("collect_answer", ["receipt": second]).hasPrefix("Waiting"), "nor is it told that it was declined")
            for server in [coder, reviewer, stranger] { server.stop() }
        }
        let idle = Line(path)
        check(idle.say(["key": keyTwo]) == ["state": "ready"], "idle")
        for agent in model.view.agents.reversed() { model.remove(agent) }
        check(idle.hear() == nil, "a removed agent is hung up on")
        check(!FileManager.default.fileExists(atPath: path), "nothing listens once the agents are gone")
        print("Passed \(checks) agent approval checks")
    }
    struct Failed: Error {}
}
