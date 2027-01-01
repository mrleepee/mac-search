import AppKit
import Foundation
import PDFKit

/// Follows made-up documents through made-up files and mail. Give the path of `DocumentReader`. With the path of a built
/// `fsearch` as well, also asks the real engine. That lists the whole disk into a temporary index.
@main enum HistoryTests {
    /// Thrown, so that a failure still removes the files.
    struct Failed: Error { let label: String }

    static let terms = """
    This agreement is made between the landlord and the tenant for the studio on the first floor of the old mill. \
    The rent is nine hundred pounds each month, paid on the first working day. The tenant keeps the studio clean and \
    in good repair, and may not let it to anyone else. Either side may end the agreement with two months of written notice. \
    The deposit is held by the agent and returned within ten days of the end of the agreement.
    """
    static let edited = terms.replacingOccurrences(of: "two months", with: "three months")
    static let signed = edited + " Signed by both parties on the ninth of October in the presence of a witness."
    static let unrelated = """
    Minutes of the allotment society. The water butts were repaired by volunteers during March. Members asked for a second \
    gate near the railway, and the treasurer explained what that would cost. Seeds can be collected from the shed on Saturdays.
    """

    @MainActor static func main() async throws {
        let arguments = CommandLine.arguments.dropFirst()
        guard let helper = arguments.first.map({ URL(fileURLWithPath: $0) }) else { throw Failed(label: "give the path of DocumentReader") }
        var checks = 0
        func check(_ success: Bool, _ label: String) throws {
            guard success else { throw Failed(label: label) }
            checks += 1
        }

        // What names say.
        func family(_ name: String) -> String { DocumentName(name).family }
        for name in ["studio-lease.docx", "Studio Lease (1).pdf", "StudioLease_v2.docx", "studio lease final.docx", "DRAFT studio lease.doc", "studio lease v1.2 signed copy 3.pdf", "studio-lease-2.docx.pdf"] {
            try check(family(name) == "studio lease", "family of \(name)")
        }
        try check(family("lease 2026.pdf") == "lease 2026" && family("invoice-1041.pdf") != family("invoice-1042.pdf") && family("Q3.pdf") != family("Q4.pdf") && family("Payslip 2026-10.pdf") != family("Payslip 2026-11.pdf") && family("lease 2026 (1).pdf") == "lease 2026", "numbers that belong to the name")
        try check(family("New York.pdf") == "new york" && family("Old Mill.pdf") == "old mill", "words that belong to the name")
        try check(DocumentName("lease v1.2.pdf").version == [1, 2] && DocumentName("Rev 3 lease.pdf").version == [3] && DocumentName("lease (2).pdf").version == nil, "version numbers")
        try check(DocumentName("lease final.pdf").marks == [.final] && DocumentName("lease final draft.pdf").marks == [.draft] && DocumentName("lease_SIGNED.pdf").marks == [.signed]
            && DocumentName("lease not final.pdf").marks == [.draft] && DocumentName("lease to be signed.pdf").marks == [.draft] && family("lease to be signed.pdf") == "lease", "marks")
        try check(family("final.pdf").isEmpty && DocumentName("final.pdf").pattern == nil, "nothing but marks")

        // What counts as the same contents.
        func print(_ text: String) -> Fingerprint { Fingerprint(Data(text.utf8)) }
        try check(print("a\r\nb\r\n") == print("a\nb") && print("a\n\nb") != print("a\nb"), "line endings of plain text")
        try check(Fingerprint(Data([0, 13, 10])) != Fingerprint(Data([0, 10])), "every byte of other files")
        guard let a = DocumentText(terms), let b = DocumentText(edited), let c = DocumentText(unrelated) else { throw Failed(label: "texts") }
        try check(a.shared(with: a) == 1 && a.shared(with: b) > 0.8 && a.shared(with: c) < 0.05, "shared wording")
        try check(DocumentText("Too few words") == nil, "too little to compare")
        let chinese = "出租人与承租人就旧磨坊一楼工作室订立本合同租金每月九百镑于每月首个工作日支付"
        try check(DocumentText(chinese).flatMap { a in DocumentText(chinese + "押金由代理人保管").map { a.shared(with: $0) } } ?? 0 > 0.5, "text without spaces")

        // Sizes are known before anything is decoded.
        for count in [1, 2, 3, 56, 57, 58, 4000] {
            let data = Data((0..<count).map { UInt8($0 % 251) })
            for text in [data.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed]) + "\n", data.base64EncodedString()] {
                var files: [MIME.Attachment] = [], end = 0
                _ = MIME(Array("Content-Disposition: attachment; filename=a.bin\nContent-Transfer-Encoding: base64\n\n\(text)".utf8)[...]).text(files: &files, end: &end)
                try check(files.first?.data == data && files.first.map { $0.size.contains(count) && $0.size.count < 200 } == true, "size of \(count) bytes")
            }
        }

        // Which version is final.
        func verdict(_ names: [(String, Double?)]) -> DocumentHistory.Verdict {
            DocumentHistory(versions: names.map { .init(copies: [.init(path: "/Users/a/" + $0.0, created: nil, modified: $0.1.map { Date(timeIntervalSince1970: 1_700_000_000 + $0 * 86400) })]) }, asked: 0).verdict
        }
        func picks(_ names: [(String, Double?)]) -> Int? { if case .likely(let pick, _) = verdict(names) { pick } else { nil } }
        try check(verdict([("a.pdf", 1)]) == .same, "one version")
        try check(picks([("a v2.pdf", 2), ("a v1.pdf", 1)]) == 1, "newest, with the highest number")
        try check(picks([("a v3.pdf", 3), ("a final.pdf", 4)]) == 1, "final after the last number")
        try check(picks([("a final.pdf", 3), ("a signed.pdf", 4)]) == 1, "signed after final")
        try check(picks([("a final.pdf", 3), ("a v4.pdf", 4)]) == nil, "something newer than the final one")
        try check(picks([("a v3.pdf", 3), ("a v2.pdf", 4)]) == nil, "a lower number that is newer")
        try check(picks([("a.pdf", 3), ("a draft.pdf", 4)]) == nil, "the newest is a draft")
        try check(picks([("a.pdf", 3), ("a copy.pdf", 4)]) == 1 && picks([("a.pdf", nil), ("a copy.pdf", nil)]) == nil && picks([("a.pdf", 3), ("a copy.pdf", 3)]) == nil, "dates alone")
        try check(picks([("a signed.pdf", 3), ("a signed (1).pdf", 3)]) == nil && picks([("a signed.pdf", nil), ("a signed (1).pdf", nil)]) == nil && picks([("a signed.pdf", 3), ("a signed (1).pdf", 4)]) == 1, "two that are signed")
        // A signed scan has no words to compare, and is often the one that counts.
        func version(_ name: String, _ date: Double) -> DocumentHistory.Version { .init(copies: [.init(path: "/Users/a/" + name, created: nil, modified: Date(timeIntervalSince1970: 1_700_000_000 + date * 86400))]) }
        func beside(_ sure: [(String, Double)], _ other: (String, Double)) -> DocumentHistory.Verdict {
            var history = DocumentHistory(versions: sure.map(version), asked: 0)
            history.maybe = [.init(version: version(other.0, other.1), shared: nil)]
            history.settle()
            return history.verdict
        }
        func unclear(_ verdict: DocumentHistory.Verdict, _ word: String) -> Bool { if case .unclear(let signs) = verdict { signs.contains { $0.contains(word) } } else { false } }
        try check(unclear(beside([("a v1.pdf", 1), ("a v2.pdf", 2)], ("a signed.pdf", 1)), "a signed.pdf says signed"), "a signed scan is not passed over")
        try check(unclear(beside([("a v1.pdf", 1), ("a v2.pdf", 2)], ("a.pdf", 3)), "a.pdf is newer"), "nor a newer one")
        try check(unclear(beside([("a.pdf", 1)], ("a signed.pdf", 2)), "may be a version"), "nor beside a single version")
        var hidden = DocumentHistory(versions: [version("a v1.pdf", 1), version("a v2.pdf", 2)], asked: 0)
        hidden.unopened = ["a signed.pdf"]
        hidden.settle()
        try check(unclear(hidden.verdict, "a signed.pdf says signed"), "nor one that is only in iCloud")
        try check(picks([("a signed v2.pdf", 3), ("a signed.pdf", 3)]) == nil, "a number on only one of them")
        try check(family("Spare part copy.pdf") == "spare part" && DocumentName("Spare part copy.pdf").marks.isEmpty, "a part that is no mark")
        if case .likely(1, _) = beside([("a v1.pdf", 1), ("a v2.pdf", 2)], ("a.pdf", 1)) { checks += 1 } else { throw Failed(label: "an older one does not matter") }
        func carried(_ date: Double) -> DocumentHistory.Sending {
            .init(letter: Letter(id: 1, messageID: "", sent: Date(timeIntervalSince1970: 1_700_000_000 + date * 86400), from: "a", to: "b", subject: "", body: "", account: "", mailbox: "", attachments: []), name: "a v1.pdf", index: 0)
        }
        var older = version("a v1.pdf", 1)
        older.sendings = [carried(5)]
        try check(unclear(DocumentHistory(versions: [older, version("a v2.pdf", 2)], asked: 0).verdict, "sent after that"), "an older version sent later")

        // Where macOS says a file came from.
        func origin(_ values: [String]) throws -> DocumentHistory.Origin? { DocumentTracer.origin(try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)) }
        try check(try origin(["https://files.example.test/a?key=secret", "https://example.test"]) == .web("files.example.test"), "only the site")
        try check(try origin(["Alex Chen <alex@example.test>", "Lease", "message:%3Ca@b%3E"]) == .mail(sender: "Alex Chen", subject: "Lease"), "a message")

        let tmp = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let home = tmp.appendingPathComponent("h")
        for folder in ["Docs", "Inbox"] { try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true) }
        func day(_ number: Int) -> Date { Date(timeIntervalSince1970: 1_788_000_000 + Double(number) * 86400) }
        func save(_ data: Data, _ name: String, _ date: Int) throws {
            let file = home.appendingPathComponent(name)
            try data.write(to: file)
            try FileManager.default.setAttributes([.creationDate: day(date), .modificationDate: day(date)], ofItemAtPath: file.path)
        }
        func office(_ text: String) throws -> Data {
            let text = NSAttributedString(string: text)
            return try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
        }
        let first = try office(terms), second = try office(edited), third = try pdf(signed)
        try save(first, "Inbox/studio-lease.docx", 2)
        try save(first, "Docs/terms from alex.docx", 3)
        try save(second, "Docs/studio-lease v2.docx", 5)
        try save(third, "Docs/Studio Lease signed.pdf", 9)
        try save(try pdf(unrelated), "Inbox/studio lease.pdf", 4)
        try save(Data([0, 1, 2]), "Docs/studio lease.pages", 4)
        let lines = unrelated.replacingOccurrences(of: ". ", with: ".\n")
        try save(Data(lines.utf8), "Docs/garden.txt", 4)
        // Names with the version in the middle, and in other letters. Links are not copies.
        let order = "We order forty chairs and ten tables for the hall, to be delivered to the back door before the first of May at the price agreed."
        for name in ["Order_%_Acme.txt", "Договор % аренды.txt", "Café % menu.txt"] {
            let second = name.replacingOccurrences(of: "é", with: "e")
            try save(Data((name + order).utf8), "Docs/" + name.replacingOccurrences(of: "%", with: "v1"), 4)
            try save(Data((name + order + " Cushions are included.").utf8), "Docs/" + second.replacingOccurrences(of: "%", with: "v2"), 5)
        }
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("link.txt"), withDestinationURL: home.appendingPathComponent("Docs/garden.txt"))

        func message(_ id: String, _ from: String, _ to: String, _ date: String, _ subject: String, _ files: [(String, Data)], thread: String? = nil) -> String {
            "From a@example.test Tue Sep 15 11:00:00 2026\nFrom: \(from)\nTo: \(to)\nMessage-ID: <\(id)>\n" + (thread.map { "References: <\($0)>\n" } ?? "")
                + "Date: \(date)\nSubject: \(subject)\nContent-Type: multipart/mixed; boundary=\"b\"\n\n--b\nContent-Type: text/plain\n\nHello\n"
                + files.map { "--b\nContent-Disposition: attachment; filename=\"\($0.0)\"\nContent-Transfer-Encoding: base64\n\n\($0.1.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed]))\n" }.joined()
                + "--b--\n"
        }
        var mail = MailImport()
        try mail.parse([
            message("1@x", "Alex Chen <alex@example.test>", "Dana <dana@example.test>", "Sun, 30 Aug 2026 10:00:00 +0000", "The lease", [("studio-lease.docx", first), ("garden.txt", Data(lines.replacingOccurrences(of: "\n", with: "\r\n").utf8))]),
            message("2@x", "Dana <dana@example.test>", "\"Ray, Sam\" <sam@example.test>, lee@example.test", "Sun, 20 Sep 2026 10:00:00 +0000", "For you to keep", [("scan0001.pdf", third)]),
            message("3@x", "Alex Chen <alex@example.test>", "Dana <dana@example.test>", "Tue, 01 Sep 2026 10:00:00 +0000", "Re: The lease", [("terms as discussed.docx", try office(edited + " One more line."))], thread: "1@x"),
            message("4@x", "Nobody <n@example.test>", "Dana <dana@example.test>", "Tue, 01 Sep 2026 10:00:00 +0000", "Water", [("other.bin", Data(repeating: 0, count: first.count))]),
        ].joined(), mailbox: "Inbox", mbox: true)
        // The same message in another mailbox.
        try mail.parse(message("1@x", "Alex Chen <alex@example.test>", "Dana <dana@example.test>", "Sun, 30 Aug 2026 10:00:00 +0000", "The lease", [("studio-lease.docx", first)]), mailbox: "All", mbox: true)

        // Stands in for the engine.
        let folder = home.path
        let engine: DocumentTracer.Engine = { request in
            let fields = try JSONSerialization.jsonObject(with: request) as? [String: Any] ?? [:]
            let kinds = (fields["ext"] as? String)?.split(separator: ",").map(String.init)
            let name = try (fields["re"] as? String).map { try NSRegularExpression(pattern: $0, options: .caseInsensitive) }
            let size = (fields["size"] as? String)?.components(separatedBy: "..").compactMap(Int.init)
            var hits: [[String: Any]] = []
            for path in FileManager.default.enumerator(atPath: folder)?.allObjects as? [String] ?? [] {
                let last = (path as NSString).lastPathComponent, about = try FileManager.default.attributesOfItem(atPath: folder + "/" + path)
                guard about[.type] as? FileAttributeType == .typeRegular, let bytes = about[.size] as? Int,
                      kinds?.contains((path as NSString).pathExtension.lowercased()) ?? true,
                      name.map({ $0.firstMatch(in: last, range: NSRange(last.startIndex..., in: last)) != nil }) ?? true,
                      size.map({ $0[0] <= bytes && bytes <= $0[1] }) ?? true else { continue }
                hits.append(["path": folder + "/" + path, "kind": "file", "size": bytes, "score": 0, "mtime": Int((about[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)])
            }
            return try JSONSerialization.data(withJSONObject: ["ok": true, "hits": hits])
        }
        func tracer(files: Bool = true, mail used: Bool = true) -> DocumentTracer {
            DocumentTracer(engine: files ? engine : nil, mail: used ? mail : nil, helper: helper, machinery: { _ in false })
        }

        func whole(_ history: DocumentHistory, _ from: String) throws {
            let names = history.versions.map { Set($0.names) }
            try check(names == [["studio-lease.docx", "terms from alex.docx"], ["studio-lease v2.docx"], ["Studio Lease signed.pdf", "scan0001.pdf"]], "versions in order, from \(from)")
            try check(history.versions[0].copies.count == 2 && history.versions[0].sendings.count == 1, "two copies and one message, from \(from)")
            try check(history.versions[2].sendings.first?.letter.recipients == "Ray, Sam, lee@example.test", "sent on under another name, from \(from)")
            if case .likely(2, let reasons) = history.verdict { try check(reasons.contains { $0.contains("signed") } && reasons.contains { $0.contains("last one sent, to Ray, Sam") }, "reasons, from \(from)") }
            else { throw Failed(label: "the signed one is final, from \(from)") }
            try check(history.others == 1, "the same name on something else is left out, from \(from)")
            try check(history.maybe.count == 2 && history.maybe.contains { $0.shared == nil && $0.version.names == ["studio lease.pages"] }
                && history.maybe.contains { ($0.shared ?? 0) > 0.8 && $0.version.names == ["terms as discussed.docx"] }, "what may belong to it, from \(from)")
            try check(history.gaps.isEmpty, "nothing was left out, from \(from)")
        }
        let whole1 = try await tracer().trace(.file(home.path + "/Inbox/studio-lease.docx"))
        try whole(whole1, "the first copy")
        try check(whole1.asked == 0 && whole1.events.map(\.kind).first == .sent && whole1.events.first?.title == "Alex Chen sent it to Dana", "it begins with the message")
        let whole2 = try await tracer().trace(.file(home.path + "/Docs/Studio Lease signed.pdf"))
        try whole(whole2, "the signed one")
        try check(whole2.asked == 2, "which one was asked about")
        // The attachment under another name leads there too.
        let scan = mail.chunks[0].entries.indices.first { mail.chunks[0].attachments[$0] == ["scan0001.pdf"] }!
        try whole(try await tracer().trace(.attachment(Letter.id(chunk: mail.chunks[0].id, entry: scan), 0)), "the attachment")
        let sent = try await tracer(files: false).trace(.attachment(Letter.id(chunk: mail.chunks[0].id, entry: 0), 0))
        try check(sent.versions.count == 1 && sent.versions[0].copies.isEmpty && sent.maybe.count == 1 && unclear(sent.verdict, "may be a version"), "mail alone")
        let garden = try await tracer().trace(.file(home.path + "/Docs/garden.txt"))
        try check(garden.versions.count == 1 && garden.versions[0].sendings.count == 1, "plain text, whatever its line endings")
        let linked = try await tracer().trace(.file(home.path + "/link.txt"))
        try check(linked.versions.count == 1 && linked.versions[0].copies.map(\.name) == ["garden.txt"], "a link leads to its file")
        try await middle(tracer(), home, check)
        let kept = try await tracer(mail: false).trace(.file(home.path + "/Inbox/studio-lease.docx"))
        try check(kept.versions.count == 3 && kept.versions.allSatisfy { $0.sendings.isEmpty }, "files alone")

        // Limits are said, not hidden.
        var few = tracer()
        few.most = 1
        try check(try await few.trace(.file(home.path + "/Inbox/studio-lease.docx")).gaps.contains { $0.contains("too many") }, "says when it stopped early")
        let broken = DocumentTracer(engine: { _ in throw FileFailure.indexing("indexing: 1M") }, mail: nil, helper: helper)
        try check(try await broken.trace(.file(home.path + "/Docs/garden.txt")).gaps == ["files that are still being listed"], "says when files are still being listed")
        for bad in ["Docs/missing.pdf", "Docs/empty.txt"] {
            if bad.hasSuffix("empty.txt") { try save(Data(), bad, 1) }
            do { _ = try await tracer().trace(.file(home.path + "/" + bad)); throw Failed(label: bad) } catch is DocumentFailure { checks += 1 }
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("mac-search-history-") }
        try check(left.isEmpty, "attachments do not stay on disk")
        let stray = FileManager.default.temporaryDirectory.appendingPathComponent("mac-search-history-test")
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        DocumentTracer.sweep()
        try check(!FileManager.default.fileExists(atPath: stray.path), "what was left behind is removed")

        // The search box shows it, and goes back.
        let model = SearchModel(files: FileModel(names: Lookup { _, _ in FileReply() }, inside: Lookup { _, _ in FileReply() }))
        model.tracer = { _ in tracer() }
        model.follow(.file(home.path + "/Docs/garden.txt"), name: "garden.txt")
        func done() -> Bool { if case .done? = model.trace?.state { true } else { false } }
        try check(model.trace != nil && !done(), "working")
        for _ in 0..<2000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        try check(done(), "shown")
        model.query = "lease"
        try check(model.trace == nil, "typing goes back to searching")
        model.follow(.file(home.path + "/Docs/garden.txt"), name: "garden.txt")
        model.mail.clear()
        try check(model.trace == nil, "a history goes with its mail")

        if let path = arguments.dropFirst().first { try await live(URL(fileURLWithPath: path), home, helper, check) }
        Swift.print("Passed \(checks) history checks")
    }

    @MainActor static func middle(_ tracer: DocumentTracer, _ home: URL, _ check: @MainActor (Bool, String) throws -> Void) async throws {
        for name in ["Order_v1_Acme.txt", "Договор v1 аренды.txt", "Café v1 menu.txt"] {
            let history = try await tracer.trace(.file(home.path + "/Docs/" + name))
            try check(history.versions.count == 2 && history.verdict != .same && history.maybe.isEmpty, "both versions of \(name)")
        }
    }

    /// The questions as the real engine understands them.
    @MainActor static func live(_ engine: URL, _ home: URL, _ helper: URL, _ check: @MainActor (Bool, String) throws -> Void) async throws {
        setenv("HOME", home.path, 1)
        let client = FileClient(executable: engine)
        do {
            var ready = false
            for _ in 0..<1200 where !ready {
                do { _ = try FileRequest.fullDiskAccess(await client.send(FileRequest.status)); ready = true } catch FileFailure.indexing { try await Task.sleep(for: .milliseconds(500)) }
            }
            try check(ready, "whole disk listed")
            // Only the made-up files, or this Mac's own would join in.
            let tracer = DocumentTracer(engine: { try await client.send($0) }, mail: nil, helper: helper, machinery: { !$0.hasPrefix(home.path) })
            let history = try await tracer.trace(.file(home.path + "/Inbox/studio-lease.docx"))
            try check(history.versions.map { Set($0.names) } == [["studio-lease.docx", "terms from alex.docx"], ["studio-lease v2.docx"], ["Studio Lease signed.pdf"]], "versions by the real engine")
            try check(history.gaps.isEmpty, "no failures in the real engine")
            try await middle(tracer, home, check)
        } catch {
            try? await client.stop()
            throw error
        }
        try await client.stop()
    }

    @MainActor static func pdf(_ text: String) throws -> Data {
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 700))
        view.string = text
        let data = view.dataWithPDF(inside: view.bounds)
        guard PDFDocument(data: data)?.string?.contains("the") == true else { throw Failed(label: "made-up PDF") }
        return data
    }
}
