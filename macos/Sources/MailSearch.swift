import Foundation

extension String {
    var folded: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
    /// At most `count` Unicode scalars. Counting characters would not bound the
    /// size, since one character can carry any number of combining marks.
    func capped(_ count: Int) -> String { String(unicodeScalars.prefix(count)) }
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// A message as shown. Searching uses the packed index in MailChunk.
struct Letter: Identifiable, Sendable {
    let id: Int
    let messageID: String
    let sent: Date?
    let from, to, subject, body, account, mailbox: String
    let attachments: [String]
    /// The start of the body, short enough to lay out at once.
    let preview: String
    let shortened: Bool
    /// Body text near the first match, for the result list.
    var snippet = ""

    static func id(chunk: Int, entry: Int) -> Int { chunk << 32 | entry }

    init(id: Int, messageID: String, sent: Date?, from: String, to: String, subject: String,
         body: String, account: String, mailbox: String, attachments: [String]) {
        self.id = id
        self.messageID = messageID
        self.sent = sent
        self.from = from.capped(2000)
        self.to = to.capped(2000)
        self.subject = subject.isEmpty ? "(No subject)" : subject.capped(2000)
        preview = body.capped(12000)
        shortened = preview.utf8.count < body.utf8.count
        self.body = body
        self.account = account
        self.mailbox = mailbox
        self.attachments = attachments.prefix(100).map { $0.capped(300) }
    }

    func excerpt(_ terms: [String]) -> String {
        for word in terms.prefix(8) {
            if let hit = body.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) {
                let scalars = body.unicodeScalars
                let start = scalars.index(hit.lowerBound, offsetBy: -14, limitedBy: scalars.startIndex) ?? scalars.startIndex
                return (start == scalars.startIndex ? "" : "…") + String(scalars[start...].prefix(140))
            }
        }
        return body.capped(140)
    }

    var senderName: String {
        let name = String(from.prefix { $0 != "<" }).trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        if !name.isEmpty { return name }
        return from.isEmpty ? "Unknown sender" : from
    }

    var mailURL: URL? {
        guard messageID.contains("@"), messageID.utf8.count < 512,
              !messageID.contains(where: { $0.isWhitespace || $0.isNewline || "<>".contains($0) }),
              let escaped = messageID.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return nil }
        return URL(string: "message://%3C\(escaped)%3E")
    }
}

struct ResultGroup: Identifiable, Sendable {
    let id: UInt64
    var letters: [Letter]
}

struct MailResults: Sendable {
    var groups: [ResultGroup] = []
    /// Totals for the whole mailbox. `groups` holds only the first page.
    var messages = 0
    var threads = 0
    var shown = 0
}

struct MailSearch: Sendable {
    enum Field: String, Sendable { case any = "", from, to, subject, body, attachment, account, mailbox }
    /// Every filter name, `any` aside.
    static let names: Set<String> = ["from", "to", "subject", "body", "attachment", "account", "mailbox", "after", "before", "has"]
    enum Filter: Sendable {
        case text(Field, Needle)
        case after(Double), before(Double), attached
    }
    enum Failure: String, LocalizedError {
        case quote = "Close the quotation mark to search."
        case date = "Use a valid date in YYYY-MM-DD format."
        case filter = "Use a search field with a value, or quote the phrase."
        var errorDescription: String? { rawValue }
    }
    let filters: [Filter]
    let highlights: [String]

    /// With `typing`, an open quotation mark runs to the end and a last filter
    /// that is still being typed, such as `after:2026-0`, is left out.
    init(_ query: String, typing: Bool = false) throws {
        var parts: [(name: String?, value: String)] = []
        var name: String?
        var token = ""
        var quoted = false
        var literal = false
        func finish() {
            if name != nil || !token.isEmpty { parts.append((name, token)) }
            name = nil
            token = ""
            literal = false
        }
        for char in query {
            if char == "\"" {
                quoted.toggle()
                literal = true
            } else if char.isWhitespace && !quoted { finish() }
            // Only a colon before any quotation mark ends a field name.
            else if char == ":" && !literal && name == nil {
                name = token.lowercased()
                token = ""
            } else { token.append(char) }
        }
        guard !quoted || typing else { throw Failure.quote }
        let unfinished = typing && (name != nil || !token.isEmpty)
        finish()

        var parsed: [Filter] = []
        var terms: [String] = []
        for (index, part) in parts.enumerated() {
            let value = part.value.trimmed
            let partial = unfinished && index == parts.count - 1
            guard !value.isEmpty else {
                if partial { continue }
                throw Failure.filter
            }
            switch part.name {
            case "after", "before":
                if partial && value.count < 10 { continue }
                let fmt = DateFormatter()
                fmt.locale = Locale(identifier: "en_US_POSIX")
                fmt.dateFormat = "yyyy-MM-dd"
                guard let date = fmt.date(from: value), fmt.string(from: date) == value else { throw Failure.date }
                let time = date.timeIntervalSince1970
                parsed.append(part.name == "after" ? .after(time) : .before(time))
            case "has":
                if value.lowercased() == "attachment" { parsed.append(.attached) }
                else if !(partial && "attachment".hasPrefix(value.lowercased())) { throw Failure.filter }
            default:
                guard part.name != "", let field = Field(rawValue: part.name ?? "") else { throw Failure.filter }
                terms.append(value)
                parsed.append(.text(field, Needle(value)))
            }
        }
        filters = parsed
        highlights = terms
    }

    private struct Hit: Sendable {
        let rank: Int32
        let chunk, entry: Int32
        let sent: Double
    }

    private func scan(_ chunk: MailChunk, into hits: inout [Hit]) {
        chunk.heads.withUnsafeBufferPointer { heads in
            chunk.bodies.withUnsafeBufferPointer { bodies in
                chunk.mailbox.withUnsafeBufferPointer { mailbox in
                    for (index, entry) in chunk.entries.enumerated() {
                        if let rank = score(entry, heads, bodies, mailbox) {
                            hits.append(Hit(rank: Int32(rank), chunk: Int32(chunk.id), entry: Int32(index), sent: entry.sent))
                        }
                    }
                }
            }
        }
    }

    private func score(_ entry: MailChunk.Entry, _ heads: UnsafeBufferPointer<UInt8>,
                       _ bodies: UnsafeBufferPointer<UInt8>, _ mailbox: UnsafeBufferPointer<UInt8>) -> Int? {
        let from = Int(entry.from)..<Int(entry.fromEnd)
        let to = Int(entry.fromEnd)..<Int(entry.toEnd)
        let subject = Int(entry.toEnd)..<Int(entry.subjectEnd)
        let attachment = Int(entry.subjectEnd)..<Int(entry.attachmentEnd)
        let account = Int(entry.attachmentEnd)..<Int(entry.accountEnd)
        var rank = 0
        // Check headers first. Bodies are far larger, so read one only when
        // every other filter already matches.
        var deferred = false
        for filter in filters {
            switch filter {
            case .after(let date): guard entry.sent >= date else { return nil }
            case .before(let date): guard entry.sent.isFinite, entry.sent < date else { return nil }
            case .attached: guard entry.attached else { return nil }
            case .text(let field, let term):
                switch field {
                case .any:
                    if term.found(in: heads, subject) { rank += 8 }
                    else if term.found(in: heads, from) || term.found(in: heads, to) || term.found(in: heads, attachment) { rank += 4 }
                    else { deferred = true }
                case .body: deferred = true
                case .subject: guard term.found(in: heads, subject) else { return nil }; rank += 8
                case .attachment: guard term.found(in: heads, attachment) else { return nil }; rank += 4
                case .account: guard term.found(in: heads, account) else { return nil }; rank += 4
                case .mailbox: guard term.found(in: mailbox, 0..<mailbox.count) else { return nil }; rank += 4
                case .from, .to:
                    let range = field == .from ? from : to
                    if term.found(in: heads, range) { rank += 4 }
                    else if Self.similarName(term, in: heads[range]) { rank += 1 }
                    else { return nil }
                }
            }
        }
        guard deferred else { return rank }
        let body = Int(entry.body)..<Int(entry.bodyEnd)
        for case .text(let field, let term) in filters where field == .any || field == .body {
            if field == .any, term.found(in: heads, from) || term.found(in: heads, to)
                || term.found(in: heads, subject) || term.found(in: heads, attachment) { continue }
            guard term.found(in: bodies, body) else { return nil }
            rank += 2
        }
        return rank
    }

    // Permit one insertion, deletion, substitution or adjacent transposition in a name.
    private static func similarName(_ needle: Needle, in header: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        let target = needle.bytes
        guard target.count >= 5, target.count <= 192 else { return false }
        var term: [Character]?
        var at = header.startIndex
        func inWord(_ byte: UInt8) -> Bool { byte >= 0x80 || byte &- 97 < 26 }
        while at < header.endIndex {
            guard inWord(header[at]) else { at += 1; continue }
            let start = at
            while at < header.endIndex, inWord(header[at]) { at += 1 }
            // Decoding words is slow, so rule most of them out by length and
            // by how they start. One slip leaves one of these pairs equal.
            let word = header[start..<at]
            guard abs(word.count - target.count) <= 3 else { continue }
            let plain = word.count > 1 && word[start] < 0x80 && word[start + 1] < 0x80 && target[0] < 0x80 && target[1] < 0x80
            if plain {
                let a = word[start], b = word[start + 1]
                guard a == target[0] || b == target[1] || a == target[1] || b == target[0] else { continue }
            }
            if term == nil {
                term = Array(needle.text)
                guard (5...48).contains(term!.count), term!.allSatisfy(\.isLetter) else { return false }
            }
            for name in String(decoding: word, as: UTF8.self).split(whereSeparator: { !$0.isLetter })
            where nearly(term!, Array(name)) { return true }
        }
        return false
    }

    private static func nearly(_ term: [Character], _ word: [Character]) -> Bool {
        guard abs(word.count - term.count) <= 1 else { return false }
        var a = term, b = word
        if b.count > a.count { swap(&a, &b) }
        let i = zip(a, b).prefix(while: { $0 == $1 }).count
        if i == b.count { return true }
        if a.count != b.count { return a.dropFirst(i + 1).elementsEqual(b.dropFirst(i)) }
        if a.dropFirst(i + 1).elementsEqual(b.dropFirst(i + 1)) { return true }
        guard i + 1 < a.count else { return false }
        a.swapAt(i, i + 1)
        return a == b
    }

    /// Searches every message and reads back the first `limit` for display.
    /// Letters already read for an earlier result can be passed in `known`.
    func results(_ mail: MailImport, newest: Bool = false, grouped: Bool = true, limit: Int = 100,
                 known: [Int: Letter] = [:]) async throws -> MailResults {
        let lanes = min(mail.chunks.count, max(1, ProcessInfo.processInfo.activeProcessorCount))
        var hits: [Hit] = try await withThrowingTaskGroup(of: [Hit].self) { group in
            for lane in 0..<lanes {
                group.addTask {
                    var found: [Hit] = []
                    for index in stride(from: lane, to: mail.chunks.count, by: lanes) {
                        try Task.checkCancellation()
                        scan(mail.chunks[index], into: &found)
                    }
                    return found
                }
            }
            return try await group.reduce(into: [Hit]()) { $0 += $1 }
        }
        try Task.checkCancellation()
        hits.sort {
            if !newest && $0.rank != $1.rank { return $0.rank > $1.rank }
            if $0.sent != $1.sent { return $0.sent > $1.sent }
            return ($0.chunk, $0.entry) < ($1.chunk, $1.entry)
        }
        try Task.checkCancellation()

        var results = MailResults()
        var positions: [UInt64: Int] = [:]
        var seen = Set<UInt64>(minimumCapacity: hits.count)
        var page: [(id: UInt64, hits: [Hit])] = []
        let chunks = Dictionary(uniqueKeysWithValues: mail.chunks.map { (Int32($0.id), $0) })
        var last: MailChunk?
        for hit in hits {
            if last?.id != Int(hit.chunk) { last = chunks[hit.chunk] }
            guard let entry = last?.entries[Int(hit.entry)], seen.insert(entry.key).inserted else { continue }
            results.messages += 1
            let group = grouped ? entry.thread : entry.key
            if let index = positions[group] {
                if index < page.count { page[index].hits.append(hit) }
            } else {
                positions[group] = positions.count
                if page.count < limit { page.append((group, [hit])) }
            }
        }
        results.threads = positions.count

        var wanted: [Int: [Int]] = [:]
        for hit in page.lazy.flatMap({ $0.hits }).prefix(limit) where known[Letter.id(chunk: Int(hit.chunk), entry: Int(hit.entry))] == nil {
            wanted[Int(hit.chunk), default: []].append(Int(hit.entry))
        }
        var letters = known
        try await withThrowingTaskGroup(of: [Letter].self) { group in
            for (id, entries) in wanted {
                guard let chunk = chunks[Int32(id)] else { continue }
                group.addTask {
                    try chunk.source.reading { read in
                        try entries.map {
                            try Task.checkCancellation()
                            return try chunk.letter($0, read: read)
                        }
                    }
                }
            }
            for try await batch in group { for letter in batch { letters[letter.id] = letter } }
        }
        for (id, hits) in page where results.shown < limit {
            let shown = try hits.prefix(limit - results.shown).compactMap { hit -> Letter? in
                try Task.checkCancellation()
                guard var letter = letters[Letter.id(chunk: Int(hit.chunk), entry: Int(hit.entry))] else { return nil }
                letter.snippet = letter.excerpt(highlights)
                return letter
            }
            results.shown += shown.count
            results.groups.append(ResultGroup(id: id, letters: shown))
        }
        return results
    }
}
