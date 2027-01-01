import Foundation

@main enum MailTests {
    static func main() async throws {
        if CommandLine.arguments.dropFirst().first == "--bench" { return try await MailBench.run() }
        var checks = 0
        func check(_ success: Bool, _ label: String) {
            guard success else { fatalError(label) }
            checks += 1
        }
        let demo = try MailImport.demo()
                func search(_ query: String, in mail: MailImport? = nil, typing: Bool = false, newest: Bool = false, grouped: Bool = true) async throws -> [ResultGroup] {
            try await MailSearch(query, typing: typing).results(mail ?? demo, newest: newest, grouped: grouped).groups
        }
        func letters(_ mail: MailImport) async throws -> [Letter] { try await search("", in: mail, grouped: false).flatMap(\.letters).sorted { $0.id < $1.id } }
        let mail = try await letters(demo)
        check(mail.count == 3 && demo.skipped == 0, "mbox separators")
        check(try await search("").count == 2, "thread grouping")
        check(try await search("renewal").first?.letters.count == 2, "group replies")
        check(try await search(#"from:alex subject:"lease renewal" after:2026-09-01 has:attachment"#).count == 1, "compound query")
        check(try await search("to:alex from:sam").first?.letters.first?.from.contains("Sam") == true, "to and from")
        check(try await search("from:sofia").first?.letters.first?.from.hasPrefix("Sofía") == true, "encoded sender")
        check(try await search("from:soifa").count == 1, "transposed name")
        check(try await search("from:sofia mailbox:archive").isEmpty, "excluded mailbox")
        check(try await search("account:work mailbox:inbox").count == 1, "account")
        check(try await search("account:missing").isEmpty, "excluded account")
        check(try await search("body:XZ492").count == 1, "HTML body")
        check(try await search("attachment:terms.pdf").count == 1, "attachment name")
        check(try await search("searchable").isEmpty, "no attachment payload")
        check(try await search(#"body:"break clause""#).count == 1, "exact phrase")
        check(try await search(#"body:"break March""#).isEmpty, "noncontiguous phrase")
        check(try await search("before:2026-09-01").isEmpty, "before")
        check(try await search("after:2026-10-01").count == 1, "after")
        var twice = demo
        try twice.parse("From: Alex\nMessage-ID: <renewal@example.test>\n\nCopy", mailbox: "Archive", mbox: false)
        let unique = try await search("", in: twice, grouped: false)
        check(twice.count == 4 && unique.count == 3, "duplicate message ID")
        check(try await search("", newest: true)[0].letters[0].subject == "Your train tickets", "date sort")
        check(mail[0].mailURL?.scheme == "message" && mail[2].mailURL == nil, "Mail links require an ID")
        for bad in ["before:2026-02-30", "after:garbage", "subject:","from:\"Alex","has:remote"] {
            check((try? MailSearch(bad)) == nil, "reject \(bad)")
        }
        check(MIME.words("=?utf-8?B?UmVuZXdhbA==?=") == "Renewal", "base64 encoded header")
        var files: [String] = []
        check(MIME("Content-Transfer-Encoding: base64\n\nSGVsbG8=").text(attachments: &files) == "Hello", "base64 text")
        check(MIME("Content-Transfer-Encoding: quoted-printable\n\ncaf=C3=A9=\n!").text(attachments: &files) == "café!", "quoted printable")
        check(MIME("Content-Type: text/html\n\n<style>bad</style><img src='https://invalid.test'>OK<script>bad</script>").text(attachments: &files) == "OK", "inert HTML")
        var extra = MailImport()
        try extra.parse("From: Alex <a@example.test>\n\nFrom our meeting last Tuesday at 15:00\n>From the archive", mailbox: "One", mbox: true)
        let quoted = try await letters(extra)
        check(quoted.first?.body == "From our meeting last Tuesday at 15:00 From the archive", "mbox body lines")
        check(quoted.first?.senderName == "Alex", "sender display name")
        let tmp = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let package = tmp.appendingPathComponent("Work.mbox")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let path = package.appendingPathComponent("mbox")
        let eml = tmp.appendingPathComponent("Note.eml")
        let raw = "From: Taylor\r\nSubject: Agenda\r\n\tfor Monday\r\n\r\nMeeting"
        try raw.write(to: path, atomically: false, encoding: .utf8)
        try raw.write(to: eml, atomically: false, encoding: .utf8)
        let loaded = try await MailImport.load([package, eml])
        let notes = try await letters(loaded)
        check(loaded.count == 2 && notes[0].subject == "Agenda for Monday", "Apple export and EML")
        check(try String(contentsOf: path, encoding: .utf8) == raw, "read-only import")
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: eml)
        check((try? await MailImport.load([package])) == nil, "no symlink in package")
        check((try? await letters(loaded)) == nil, "changed export is not shown")
        check((try? await MailImport.load([])) == nil, "empty selection")

        // Typing one character at a time never fails and ends on the full query.
        let typed = #"from:alex subject:"lease renewal" after:2026-09-01 has:attachment"#
        for end in 1...typed.count {
            let prefix = String(typed.prefix(end))
            let found = try await search(prefix, typing: true).flatMap(\.letters).map(\.id)
            // Until its colon is typed, a field name is an ordinary word that the
            // message need not contain, so it must match what a plain search finds.
            let word = prefix.split(separator: " ").last.map(String.init) ?? ""
            if prefix.last != " ", ["subject", "after", "has"].contains(where: { $0.hasPrefix(word) }) {
                let plain = try await search(prefix).flatMap(\.letters).map(\.id)
                check(found == plain, "typing \(prefix)")
            } else {
                check(!found.isEmpty, "typing \(prefix)")
            }
        }
        check((try? MailSearch("after:2026-02-30", typing: true)) == nil, "typing reports a finished bad date")

        check(TextBytes.fold("CAFÉ Ångström Жук İ") == TextBytes.fold("cafe angstrom жук i"), "fold case and accents")
        check(TextBytes.fold("e\u{301}a\u{AD}b\u{200B}c") == Array("eabc".utf8), "fold combining and invisible characters")
        check(MIME.date("Tue, 15 Sep 2026 11:00:00 +0530 (IST)") == MIME.date("15 Sep 2026 05:30 GMT"), "date zones")
        check(MIME.date("29 Feb 2024 00:00:00 +0000")?.timeIntervalSince1970 == 1709164800, "leap day")
        check(MIME.date("garbage") == nil, "bad date")
        check(MIME.words("=?utf-8?B?w6k=?= =?utf-8?Q?=C3?= =?utf-8?Q?=A9t?= x") == "éét x", "split encoded words")
        check(MIME("Content-Type: text/plain; charset=windows-1251\nContent-Transfer-Encoding: quoted-printable\n\n=C6=F3=EA").text(attachments: &files) == "Жук", "other charsets")
        check(MIME("Content-Type: text/html\n\n<!-- a > b -->1 &lt; 2 &#8364;3&nbsp;&amp;lt; <p title=x>end").text(attachments: &files) == "1 < 2 €3 &lt; end", "HTML entities and comments")

        // Every buffer size must find the same messages, wherever it splits.
        let many = (0..<40).map { i in
            "From a@example.test Tue Sep 15 11:00:\(10 + i) 2026\nFrom: A\nSubject: Note \(i)\n\nFrom here\n" + String(repeating: "x", count: i * 7) + "\n\n"
        }.joined()
        func spans(_ block: Int) throws -> [Range<Int>] {
            var scanner = MailScanner(MailSource(many, mailbox: "Many", mbox: true), block: block)
            var found: [Range<Int>] = []
            while let batch = try scanner.next() { found += batch }
            return found
        }
        let expected = try spans(1 << 20)
        check(expected.count == 40, "scan all messages")
        for block in 64...200 { check(try spans(block) == expected, "scan with \(block) byte reads") }

        // The stored length must cover the text and stop before the attachment.
        let crlf = ("From: A\nContent-Type: multipart/mixed; boundary=b\n\n--b\n\n>From one\ntwo\n--b\nContent-Disposition: attachment; filename=big.bin\n\n"
            + String(repeating: "AAAA\n", count: 5000) + "--b--\n").replacingOccurrences(of: "\n", with: "\r\n")
        var large = MailImport()
        try large.parse(crlf, mailbox: "Large", mbox: true)
        let shown = try await letters(large)
        check(shown[0].body == "From one two" && shown[0].attachments == ["big.bin"], "text before a large attachment")
        check(large.chunks[0].entries[0].length < 200, "attachment bytes are not read back")

        // A long body must not be searched again for each malformed header.
        let hostile = Array(("From: a\n" + String(repeating: "x\n", count: 120_000) + "\n" + String(repeating: "x", count: 8 << 20)).utf8)
        let parsing = ContinuousClock().measure { check(MIME(hostile[...]).headers["from"] == "a", "malformed headers") }
        check(parsing < .seconds(5), "malformed headers in linear time")
        let marks = Letter(id: 0, messageID: "", sent: nil, from: "a", to: "", subject: "", body: "e" + String(repeating: "\u{301}", count: 50_000),
                           account: "", mailbox: "", attachments: [])
        check(marks.preview.unicodeScalars.count == 12000 && marks.shortened && marks.excerpt([]).unicodeScalars.count == 140, "bounded display text")
        for (query, count) in [(#""Re: Studio lease""#, 1), (#"subject:"Re: Studio lease""#, 1), (#""at 08:30""#, 1), (#""https://example.test""#, 0)] {
            check(try await search(query, grouped: false).count == count, "quoted colon \(query)")
        }
        check((try? MailSearch(":lease")) == nil && (try? MailSearch("nofield:lease")) == nil, "reject unknown fields")
        var names: [String] = []
        _ = MIME("Content-Disposition: attachment; filename=\"report;final.pdf\"; size=1\n\n").text(attachments: &names)
        check(names == ["report;final.pdf"], "semicolon in attachment name")
        for encoded in ["SGVsbG8", "SGVsbG8=\n-- \nlist footer", "SGVsbG8h\nS"] {
            check(MIME("Content-Transfer-Encoding: base64\n\n" + encoded).text(attachments: &files).hasPrefix("Hello"), "damaged base64 \(encoded)")
        }
        var senders = MailImport()
        try senders.parse("From  Tue Sep 15 11:00:00 2026\nFrom: A\n\nOne\nFrom  Tue Sep 15 11:00:00 2026\nFrom: B\n\nTwo\n", mailbox: "Empty", mbox: true)
        check(senders.count == 2, "separator without a sender")

        // Paging covers the whole mailbox while totals stay complete.
        var pages = MailImport()
        try pages.parse(many, mailbox: "Many", mbox: true)
        let first = try await MailSearch("note").results(pages, limit: 10)
        check(first.shown == 10 && first.messages == 40 && first.threads == 40, "first page and totals")
        print("Passed \(checks) Mail checks")
    }
}

/// Times a large generated mailbox: `MailTests --bench [MiB]`. The file is
/// synthetic and is removed afterwards.
enum MailBench {
    static func run() async throws {
        let size = (CommandLine.arguments.dropFirst(2).first.flatMap(Int.init) ?? 700) << 20
        let file = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("bench-\(UUID().uuidString).mbox")
        defer { try? FileManager.default.removeItem(at: file) }
        let written = try generate(file, size: size)
        print("\(written) messages, \(size >> 20) MiB")

        let clock = ContinuousClock()
        let begun = clock.now
        let mail = try await MailImport.load([file])
        print("Indexed \(mail.count) in \(clock.now - begun), memory \(footprint() >> 20) MiB")
        guard mail.count == written, mail.skipped == 0 else { fatalError("Lost messages") }

        for query in ["", "a", "quarterly budget", "from:sofia has:attachment", "from:soifa", "zebrafish", "body:\"no such phrase here\""] {
            var slowest = Duration.zero, total = Duration.zero
            var found = MailResults()
            let steps = query.isEmpty ? [""] : (1...query.count).map { String(query.prefix($0)) }
            for step in steps {
                let start = clock.now
                let search = try MailSearch(step, typing: true)
                found = try await search.results(mail)
                slowest = max(slowest, clock.now - start)
                total += clock.now - start
            }
            print("\(query.isEmpty ? "(all)" : query): \(found.messages) messages, mean \(total / steps.count), slowest key \(slowest)")
            if query == "zebrafish", found.messages != (written - 1) / 10000 + 1 { fatalError("Missed planted messages") }
        }
    }

    private static func generate(_ url: URL, size: Int) throws -> Int {
        let words = "the quarterly budget review meeting notes please send contract invoice travel plan team update release design question answer thanks regards project schedule customer support issue resolved pending approve draft final version office garden station morning".split(separator: " ")
        let people = ["Alex Chen", "Sofía Ramos", "Sam Patel", "Jordan Lee", "Priya Nair", "Łukasz Nowak"]
        var random = SystemRandomNumberGenerator()
        func prose(_ count: Int) -> String {
            (0..<count).map { ($0 % 12 == 11 ? "\n" : "") + words.randomElement(using: &random)! }.joined(separator: " ")
        }
        let attachment = String(repeating: String(repeating: "JVBERi0xLjQKJcOkw7zDtsOf", count: 3) + "\n", count: 4000)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var written = 0, count = 0
        while written < size {
            var block = ""
            for _ in 0..<50 {
                let text = prose(Int.random(in: 40...600)) + (count % 10000 == 0 ? " zebrafish" : "")
                let person = people.randomElement()!
                block += "From x@example.test Tue Sep 15 11:00:00 2026\nFrom: \(person) <p\(count % 400)@example.test>\nTo: me@example.test\n"
                block += "Message-ID: <\(count)@example.test>\nReferences: <\(count / 4 * 4)@example.test>\n"
                block += "Date: \(count % 28 + 1) Sep \(2010 + count % 16) 11:00:00 +0000\nSubject: \(prose(5))\n"
                switch count % 10 {
                case 0..<3: block += "\n\(text)\n\n"
                case 3..<9:
                    block += "Content-Type: multipart/alternative; boundary=alt\n\n--alt\n\n\(text)\n--alt\nContent-Type: text/html\n\n<html><style>p{}</style>"
                    block += text.split(separator: "\n").map { "<p class=\"body\" style=\"margin:0;color:#222\">\($0)</p>\n" }.joined() + "</html>\n--alt--\n\n"
                default:
                    block += "Content-Type: multipart/mixed; boundary=mix\n\n--mix\n\n\(text)\n--mix\nContent-Type: application/pdf; name=\"report-\(count).pdf\"\nContent-Transfer-Encoding: base64\n\n\(attachment)--mix--\n\n"
                }
                count += 1
            }
            try handle.write(contentsOf: Data(block.utf8))
            written += block.utf8.count
        }
        return count
    }

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
