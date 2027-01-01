import Foundation

@main enum CombinedTests {
    static func main() async throws {
        var checks = 0
        func check(_ success: Bool, _ label: String) {
            guard success else { fatalError(label) }
            checks += 1
        }

        // Who is asked what.
        func plan(_ text: String, _ scope: Scope = .all) -> SearchPlan { SearchPlan(text, scope: scope) }
        let lease = plan("lease")
        check(lease.names?.query == "lease" && lease.inside?.pattern == "lease" && lease.mail == "lease", "one word asks everything")
        check(plan("").names == nil && plan("").mail == nil && plan("  ").mail == nil, "nothing typed")
        check(plan("", .mail).mail == "", "mail alone lists everything")
        let filed = plan("lease ext:pdf")
        check(filed.names != nil && filed.inside?.query == "ext:pdf" && filed.mail == nil && filed.terms == ["lease"], "a file filter leaves mail out")
        let sent = plan("from:alex lease")
        check(sent.names == nil && sent.inside == nil && sent.mail == "from:alex lease" && sent.terms == ["lease"], "a mail filter leaves files out")
        check(plan("From:alex").names == nil, "mail filters in capitals")
        let both = plan("from:alex ext:pdf")
        check(both.names == nil && both.mail == nil && both.note != nil, "filters that exclude each other")
        check(plan("le").inside == nil && plan("le").note != nil && plan("le").mail == "le", "too short to read files")
        check(plan("ext:pdf").inside == nil && plan("ext:pdf").names != nil, "only a filter")
        check(plan("grep:lease").inside == nil && plan("grep:lease").names != nil && plan("grep:lease").mail == nil, "explicit content search")
        check(plan("see http://x std::fs").mail == #"see "http://x" "std::fs""#, "colons are text to mail")
        check(plan(#"subject:"lease renewal""#).mail == #"subject:"lease renewal""#, "quoted filter value")
        check(plan(#""from:x" a"#).names != nil, "a quoted filter is text")
        check(plan("after:2026-09-01 ").mail == "after:2026-09-01 ", "a finished filter stays finished")
        check(plan(#""break clause""#).terms == ["break clause"] && plan(#""break clause""#).inside?.pattern == "break clause", "phrase")
        check(plan("from:alex", .names).names?.query == "from:alex" && plan("x", .contents).inside != nil, "one source takes the text as typed")
        check(plan("re: lease").mail == #""re:" lease"# && plan("re: lease").names?.query == "lease" && plan("re:^a").mail == nil, "a reply, or a pattern")
        check(plan("'report ^a b$ !draft").terms == ["report", "a", "b"], "signs are not words")
        for text in ["http://x", "a: b", #"foo:"b c"#, "::", "\"", "\"\"", "!from:x", #"x"y:z"#] {
            if let mail = plan(text).mail {
                do { _ = try MailSearch(mail, typing: true) } catch { fatalError("mail cannot read \(mail)") }
            }
            checks += 1
        }

        // How they are ordered.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func file(_ path: String, days: Double = 200, lines: [String] = []) -> FileHit {
            FileHit(path: path, isFolder: false, size: 1, modified: now.addingTimeInterval(-days * 86400),
                    lines: lines.enumerated().map { .init(number: $0.offset + 1, text: $0.element) })
        }
        // Both messages of the lease conversation match "lease" equally, and the newer one, the reply, then leads.
        let demo = try MailImport.demo()
        func mail(_ text: String) async throws -> [ResultGroup] { try await MailSearch(text).results(demo).groups }
        func order(_ names: [FileHit], _ inside: [FileHit], _ groups: [ResultGroup], _ terms: String...) -> [String] {
            Ranking.rows(names: names, inside: inside, mail: groups, terms: terms, now: now).map {
                switch $0.item {
                case .file(let hit): hit.name
                case .mail(let group): group.letters[0].subject
                }
            }
        }
        let releases = (0..<100).map { file("/Users/a/Code/release-\($0).txt", days: 1) }
        let found = order(releases + [file("/Users/a/Docs/studio-lease.pdf")],
                          [file("/Users/a/Docs/terms.txt", lines: ["The lease ends in March."])], try await mail("lease"), "lease")
        check(Array(found.prefix(3)) == ["studio-lease.pdf", "Re: Studio lease renewal", "terms.txt"], "whole words in files and mail before parts of words")
        check(found.count == 103, "nothing is lost")

        let named = (0..<20).map { file("/Users/a/Docs/lease \($0).pdf", days: 1) }
        let crowd = order(named, [file("/Users/a/Docs/terms.txt", days: 2000, lines: ["the lease"])], try await mail("lease"), "lease")
        check(crowd.prefix(5).contains("terms.txt") && crowd.prefix(5).contains("Re: Studio lease renewal"), "each source is seen near the top")
        check(crowd.count == 22 && Set(crowd).count == 22, "moved, not copied")

        let clause = order([file("/Users/a/clauses.txt", days: 1)], [file("/Users/a/Docs/contract.txt", lines: ["A break clause applies."])],
                           try await mail("\"break clause\""), "break", "clause")
        check(clause.firstIndex(of: "contract.txt")! < clause.firstIndex(of: "clauses.txt")!, "a phrase inside a file before a loose name")
        check(clause.firstIndex(of: "Studio lease renewal")! < clause.firstIndex(of: "clauses.txt")!, "a phrase in a message before a loose name")

        let twin = file("/Users/a/lease.txt")
        let once = Ranking.rows(names: [twin], inside: [file("/Users/a/lease.txt", lines: ["lease"])], mail: [], terms: ["lease"], now: now)
        check(once.count == 1 && once[0].kind == .name, "found twice, listed once")
        if case .file(let hit) = once[0].item { check(hit.lines.count == 1, "and keeps its lines") }
        check(order([file("/Users/a/Library/Caches/lease.txt", days: 1), file("/Users/a/Docs/lease.txt")], [], [], "lease") == ["lease.txt", "lease.txt"]
            && Ranking.rows(names: [file("/Users/a/Library/Caches/lease.txt", days: 1), file("/Users/a/Docs/lease.txt")], inside: [], mail: [], terms: ["lease"], now: now)[0].id == "file:/Users/a/Docs/lease.txt", "caches come later")
        check(order([file("/Users/a/invoice.pdf", days: 900), file("/Users/a/in voce.txt", days: 0)], [], [], "invoce")[0] == "invoice.pdf", "typos keep the engine's order")
        check(order([file("/Users/a/Ace memo invoice.txt", days: 0), file("/Users/a/Acme/invoice.pdf", days: 900)], [], [], "acme", "invoice")[0] == "invoice.pdf", "words from the folder")
        let four = (0..<4).map { file("/Users/a/Docs/lease \($0).pdf", days: 1) } + (4..<40).map { file("/Users/a/Docs/leases \($0).pdf", days: 1) }
        let firsts = order(four, [file("/Users/a/terms.txt", days: 2000, lines: ["the leases"])], try await mail("lease"), "lease").prefix(5)
        check(firsts.contains("terms.txt") && firsts.contains("Re: Studio lease renewal"), "room for both")
        check(Ranking.isMachinery("/Users/a/Library/Caches/x") && Ranking.isMachinery("/Users/a/p/node_modules/x") && Ranking.isMachinery("/usr/lib/x"), "machinery")
        check(!Ranking.isMachinery("/Applications/Safari.app") && !Ranking.isMachinery("/Users/a/Library/Mobile Documents/com~apple~CloudDocs/x.pdf"), "apps and iCloud")
        check(order([file("/Users/a/lease.txt", days: 900), file("/Users/a/b/lease.txt", days: 1)], [], [], "lease").count == 2
            && Ranking.rows(names: [file("/Users/a/old/lease.txt", days: 900), file("/Users/a/new/lease.txt", days: 1)], inside: [], mail: [], terms: ["lease"], now: now)[0].id == "file:/Users/a/new/lease.txt",
              "recent first")
        let own = Ranking.rows(names: [], inside: [], mail: try await mail(""), terms: [], merged: false)
        check(own.count == 2 && own[0].id.hasPrefix("mail:"), "mail alone keeps its order")

        let words = Ranking.Words(["lease"])
        check(words.quality("StudioLease2026.pdf") == 1 && words.quality("leases") == 0.75 && words.quality("release") == 0.35 && words.quality("x") == 0, "how whole a word is")
        check(Ranking.Words(["resume"]).quality("Résumé.pdf") == 1, "accents")
        check(Ranking.Words(["lease", "studio"]).quality("studio lease") == 0.85 && Ranking.Words(["lease", "studio"]).quality("lease") == 0, "every word, any order")

        // What is marked.
        func marked(_ word: String, _ text: String) -> Int? {
            Highlight.range(of: word, in: text).map { text.distance(from: text.startIndex, to: $0.lowerBound) }
        }
        check(marked("in", "contains a clause in March") == 18, "a whole word before part of one")
        check(marked("in", "contains include") == 9 && marked("in", "contains") == 5, "then a word start, then any letters")
        check(marked("resume", "My Résumé") == 3 && marked("break clause", "A Break Clause.") == 2, "accents, capitals and phrases")
        check(marked("(in", "main (in)") == 5 && marked("in", "") == nil && marked("", "in") == nil && marked("x", "in") == nil, "signs, and nothing to mark")
        print("Passed \(checks) combined checks")
    }
}
