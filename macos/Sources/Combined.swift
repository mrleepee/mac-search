import Foundation

/// What the search box looks through.
enum Scope: String, CaseIterable, Sendable {
    case all = "All", names = "Names", contents = "Contents", mail = "Mail"
}

/// What one line of typing asks of each source. nil leaves that source out.
struct SearchPlan: Sendable, Equatable {
    /// Reading every file for one or two letters finds everything and nothing.
    static let shortest = 3

    var names: FileRequest?
    var inside: FileRequest?
    var mail: String?
    /// The words to find, without the filters. Used to rank and highlight.
    private(set) var terms: [String] = []
    /// Why a source was left out, when the reason is not plain to see.
    private(set) var note: String?

    init(_ text: String, scope: Scope) {
        let words = FileRequest.words(text)
        func mailFilter(_ word: String) -> Bool { MailSearch.names.contains(FileRequest.key(word).lowercased()) }
        func fileFilter(_ word: String) -> Bool { FileRequest.picks(word) || FileRequest.reads(word) }
        terms = words.filter { !fileFilter($0) && !(scope == .all && mailFilter($0)) }
            .map { $0.replacingOccurrences(of: "\"", with: "") }.filter { !$0.isEmpty }
        switch scope {
        case .names: names = FileRequest(text, contents: false)
        case .contents: inside = FileRequest(text, contents: true)
        // An empty query lists all mail.
        case .mail: mail = text
        case .all:
            guard !words.isEmpty else { return }
            let files = words.first(where: fileFilter), letters = words.first(where: mailFilter)
            if let files, let letters {
                note = "\(files) picks files and \(letters) picks mail, so nothing can match both. Remove one."
                return
            }
            if letters == nil {
                names = FileRequest(text, contents: false)
                // With `grep:` typed out, the first request reads files already.
                if !words.contains(where: FileRequest.reads), let request = FileRequest(text, contents: true) {
                    if (request.pattern?.utf8.count ?? 0) >= Self.shortest { inside = request }
                    else { note = "Type \(Self.shortest) letters to look inside files too." }
                }
            }
            if files == nil, letters != nil || !terms.isEmpty {
                // To mail search a colon always means a filter. Here `http://x` is text.
                let asked = words.map { word in
                    let key = FileRequest.key(word)
                    guard word.contains(":"), !key.contains("\""), !mailFilter(word) else { return word }
                    return "\"" + word.replacingOccurrences(of: "\"", with: "") + "\""
                }
                // A space after a filter says that it is complete.
                mail = asked.joined(separator: " ") + (text.hasSuffix(" ") && !asked.isEmpty ? " " : "")
            }
        }
    }
}

/// One line of the result list.
struct Row: Identifiable, Sendable {
    enum Item: Sendable {
        case file(FileHit)
        /// The matching messages of one conversation, best first.
        case mail(ResultGroup)
    }
    enum Kind: CaseIterable, Sendable { case name, inside, mail }
    let item: Item
    let kind: Kind
    var score = 0.0

    var id: String {
        switch item {
        case .file(let hit): "file:" + hit.path
        case .mail(let group): "mail:\(group.id)"
        }
    }
}

/// Puts files and mail in one order. The sources score on scales of their own, so each result is
/// judged again by the same rule: where the words appear, how whole they are, and how recent it is.
enum Ranking {
    /// A source whose best result is at least this good is always seen near the top.
    private static let worthSeeing = 3.0
    private static let near = 5

    /// `names` and `inside` come in the engine's order, `mail` in the mail search's.
    /// With `merged` off there is one source, and its own order stands.
    static func rows(names: [FileHit], inside: [FileHit], mail: [ResultGroup], terms: [String],
                     merged: Bool = true, now: Date = Date()) -> [Row] {
        guard merged, !terms.isEmpty else {
            return files(names, inside).map { Row(item: .file($0.hit), kind: $0.kind) } + mail.map { Row(item: .mail($0), kind: .mail) }
        }
        let words = Words(terms)
        var rows: [Row] = []
        for (index, file) in files(names, inside).enumerated() {
            rows.append(Row(item: .file(file.hit), kind: file.kind,
                            score: score(file.hit, words) + recency(file.hit.modified, now) - order(index)))
        }
        for (index, group) in mail.enumerated() {
            guard let best = group.letters.first else { continue }
            rows.append(Row(item: .mail(group), kind: .mail, score: score(best, words) + recency(best.sent, now) - order(index)))
        }
        rows.sort { $0.score != $1.score ? $0.score > $1.score : $0.id < $1.id }
        // A word in a hundred file names would otherwise hide the one message about it.
        var late = Row.Kind.allCases.compactMap { kind in rows.firstIndex { $0.kind == kind } }
            .filter { $0 >= near && rows[$0].score >= worthSeeing }.sorted()
        let moved = late.map { rows[$0] }
        while let last = late.popLast() { rows.remove(at: last) }
        rows.insert(contentsOf: moved, at: min(near - moved.count, rows.count))
        return rows
    }

    /// A file found both by name and by its text is one result.
    private static func files(_ names: [FileHit], _ inside: [FileHit]) -> [(hit: FileHit, kind: Row.Kind)] {
        var all: [(hit: FileHit, kind: Row.Kind)] = []
        var seen: [String: Int] = [:]
        for hit in names where seen[hit.path] == nil {
            seen[hit.path] = all.count
            all.append((hit, hit.lines.isEmpty ? .name : .inside))
        }
        for hit in inside {
            if let at = seen[hit.path] {
                if all[at].hit.lines.isEmpty { all[at].hit.lines = hit.lines }
            } else {
                seen[hit.path] = all.count
                all.append((hit, .inside))
            }
        }
        return all
    }

    private static func score(_ hit: FileHit, _ words: Words) -> Double {
        // The engine also allows typos and matches on folders, which count for less.
        let name = max(10 * words.quality(hit.name), hit.lines.isEmpty ? 2 : 0)
        let text = hit.lines.isEmpty ? 0 : max(4, 7 * (hit.lines.prefix(3).map { words.quality($0.text) }.max() ?? 0))
        return max(name, text) + (min(name, text) > 0 ? 1 : 0) - (isMachinery(hit.path) ? 4 : 0)
    }

    private static func score(_ letter: Letter, _ words: Words) -> Double {
        let heads = [letter.subject, letter.from, letter.to] + letter.attachments.prefix(10)
        return max(3, 9 * words.quality(letter.subject), 8 * (heads.dropFirst().map(words.quality).max() ?? 0),
                   7 * words.quality(heads.joined(separator: " ")), 7 * words.quality(letter.snippet))
    }

    /// Up to one and a half points, half of that after three months.
    private static func recency(_ date: Date?, _ now: Date) -> Double {
        guard let date else { return 0 }
        return 1.5 / (1 + max(0, now.timeIntervalSince(date)) / (90 * 86400))
    }

    /// Keeps a source's own order among results that are otherwise alike. Less than the point
    /// between a name and a subject, so a long list cannot push a whole-word name below a message.
    private static func order(_ index: Int) -> Double { min(0.5, Double(index) * 0.01) }

    /// Files that programs keep for themselves, such as caches and packages.
    static func isMachinery(_ path: String) -> Bool {
        if path.hasPrefix("/Applications/") || path.hasPrefix("/System/Applications/") { return path.contains(".app/") }
        if !path.hasPrefix("/Users/") && !path.hasPrefix("/Volumes/") { return true }
        // iCloud Drive is in Library, and holds documents.
        let own = path.replacingOccurrences(of: "/Library/Mobile Documents/", with: "/").replacingOccurrences(of: "/Library/CloudStorage/", with: "/")
        return own.split(separator: "/").contains { $0.hasPrefix(".") || $0 == "Library" || $0 == "node_modules" }
    }

    /// The words typed, compared with a text by whole words, then word starts, then any letters.
    struct Words {
        private let terms: [[UInt8]]
        private let phrase: [UInt8]

        init(_ terms: [String]) {
            self.terms = terms.map(TextBytes.fold).filter { !$0.isEmpty }
            phrase = TextBytes.fold(terms.joined(separator: " "))
        }

        /// 0 when a word is missing, 1 when the text holds the words whole and in order.
        func quality(_ text: String) -> Double {
            let plain = quality(in: TextBytes.fold(text))
            // StudioLease2026 is three words.
            var apart = "", last: Character?
            for character in text {
                if let last, (last.isLowercase && character.isUppercase) || (last.isLetter && character.isNumber) || (last.isNumber && character.isLetter) {
                    apart.append(" ")
                }
                apart.append(character)
                last = character
            }
            return apart.utf8.count == text.utf8.count ? plain : max(plain, quality(in: TextBytes.fold(apart)))
        }

        private func quality(in text: [UInt8]) -> Double {
            guard !terms.isEmpty else { return 0 }
            let whole = Self.match(phrase, in: text)
            if terms.count == 1 { return whole }
            var sum = 0.0
            for term in terms {
                let found = Self.match(term, in: text)
                if found == 0 { return 0 }
                sum += found
            }
            return max(whole, 0.85 * sum / Double(terms.count))
        }

        private static func match(_ term: [UInt8], in text: [UInt8]) -> Double {
            guard let first = term.first, text.count >= term.count else { return 0 }
            func inWord(_ byte: UInt8) -> Bool { byte >= 0x80 || byte &- 97 < 26 || byte &- 48 < 10 }
            var best = 0.0
            for at in 0...(text.count - term.count) where text[at] == first && text[at..<(at + term.count)].elementsEqual(term) {
                let starts = at == 0 || !inWord(first) || !inWord(text[at - 1])
                let end = at + term.count
                let ends = end == text.count || !inWord(term[term.count - 1]) || !inWord(text[end])
                if starts && ends { return 1 }
                best = max(best, starts ? 0.75 : 0.35)
            }
            return best
        }
    }
}

/// Picks the place to mark in a text for a word that was typed.
enum Highlight {
    /// The first place where the word stands whole, else the first where it starts a word, else the first of all.
    static func range(of word: String, in text: String) -> Range<String.Index>? {
        guard let first = word.first, let last = word.last else { return nil }
        func inWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }
        var start: Range<String.Index>?, any: Range<String.Index>?
        var from = text.startIndex
        while let found = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex), !found.isEmpty {
            let starts = found.lowerBound == text.startIndex || !inWord(first) || !inWord(text[text.index(before: found.lowerBound)])
            let ends = found.upperBound == text.endIndex || !inWord(last) || !inWord(text[found.upperBound])
            if starts && ends { return found }
            if starts, start == nil { start = found }
            if any == nil { any = found }
            from = text.index(after: found.lowerBound)
        }
        return start ?? any
    }
}
