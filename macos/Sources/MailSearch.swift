import Foundation

extension String {
    var folded: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct Letter: Identifiable, Sendable {
    let id = UUID()
    let messageID: String
    let thread: String
    let sent: Date?
    let from, to, subject, body, account, mailbox: String
    let attachments: [String]
    let fields: [String: String]

    init(messageID: String, thread: String, sent: Date?, from: String, to: String,
         subject: String, body: String, account: String, mailbox: String, attachments: [String]) {
        self.messageID = messageID
        self.thread = thread.isEmpty ? id.uuidString : thread
        self.sent = sent
        self.from = from
        self.to = to
        self.subject = subject.isEmpty ? "(No subject)" : subject
        self.body = body
        self.account = account
        self.mailbox = mailbox
        self.attachments = attachments
        fields = ["from": from, "to": to, "subject": subject, "body": body,
                  "account": account, "mailbox": mailbox, "attachment": attachments.joined(separator: "\n")]
            .mapValues(\.folded)
    }

    var senderName: String {
        let name = String(from.prefix { $0 != "<" }).trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        if !name.isEmpty { return name }
        return from.isEmpty ? "Unknown sender" : from
    }

    var mailURL: URL? {
        guard messageID.contains("@"), messageID.count < 512,
              !messageID.contains(where: { $0.isWhitespace || $0.isNewline || "<>".contains($0) }),
              let escaped = messageID.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return nil }
        return URL(string: "message://%3C\(escaped)%3E")
    }
}

struct ResultGroup: Identifiable, Sendable {
    let id: String
    var letters: [Letter]
}

struct MailSearch: Sendable {
    enum Filter: Sendable {
        case text(String, String)
        case after(Date), before(Date), attached
    }
    enum Failure: String, LocalizedError {
        case quote = "Close the quotation mark to search."
        case date = "Use a valid date in YYYY-MM-DD format."
        case filter = "Use a search field with a value, or quote the phrase."
        var errorDescription: String? { rawValue }
    }
    let filters: [Filter]
    let highlights: [String]

    init(_ query: String) throws {
        var parts: [String] = []
        var token = ""
        var quoted = false
        for char in query {
            if char == "\"" { quoted.toggle() }
            else if char.isWhitespace && !quoted {
                if !token.isEmpty { parts.append(token); token = "" }
            } else { token.append(char) }
        }
        guard !quoted else { throw Failure.quote }
        if !token.isEmpty { parts.append(token) }

        var parsed: [Filter] = []
        var terms: [String] = []
        for part in parts {
            let pair = part.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let field = pair.count == 1 ? "" : String(pair[0]).lowercased()
            let value = String(pair.last!).trimmed
            guard !value.isEmpty else { throw Failure.filter }
            switch field {
            case "after", "before":
                let fmt = DateFormatter()
                fmt.locale = Locale(identifier: "en_US_POSIX")
                fmt.dateFormat = "yyyy-MM-dd"
                guard let date = fmt.date(from: value), fmt.string(from: date) == value else { throw Failure.date }
                parsed.append(field == "after" ? .after(date) : .before(date))
            case "has" where value.lowercased() == "attachment":
                parsed.append(.attached)
            case "", "from", "to", "subject", "body", "attachment", "account", "mailbox":
                terms.append(value)
                parsed.append(.text(field, value.folded))
            default: throw Failure.filter
            }
        }
        filters = parsed
        highlights = terms
    }

    private func score(_ letter: Letter) -> Int? {
        var rank = 0
        for filter in filters {
            switch filter {
            case .after(let date): guard let sent = letter.sent, sent >= date else { return nil }
            case .before(let date): guard let sent = letter.sent, sent < date else { return nil }
            case .attached: guard !letter.attachments.isEmpty else { return nil }
            case .text(let field, let value):
                let fields = field.isEmpty ? ["subject", "from", "to", "attachment", "body"] : [field]
                if let match = fields.first(where: { letter.fields[$0]?.contains(value) == true }) {
                    rank += match == "subject" ? 8 : match == "body" ? 2 : 4
                } else if (field == "from" || field == "to") && Self.similarName(value, in: letter.fields[field] ?? "") {
                    rank += 1
                } else { return nil }
            }
        }
        return rank
    }

    // Permit one insertion, deletion, substitution or adjacent transposition in a name.
    private static func similarName(_ term: String, in header: String) -> Bool {
        guard (5...48).contains(term.count), term.allSatisfy(\.isLetter) else { return false }
        return header.split(whereSeparator: { !$0.isLetter }).contains { word in
            guard abs(word.count - term.count) <= 1 else { return false }
            var a = Array(term), b = Array(word)
            if b.count > a.count { swap(&a, &b) }
            let i = zip(a, b).prefix(while: { $0 == $1 }).count
            if i == b.count { return true }
            if a.count != b.count { return a.dropFirst(i + 1).elementsEqual(b.dropFirst(i)) }
            if a.dropFirst(i + 1).elementsEqual(b.dropFirst(i + 1)) { return true }
            guard i + 1 < a.count else { return false }
            a.swapAt(i, i + 1)
            return a == b
        }
    }

    func results(_ letters: [Letter], newest: Bool = false, grouped: Bool = true) throws -> [ResultGroup] {
        var matches: [(Letter, Int)] = []
        for letter in letters {
            try Task.checkCancellation()
            if let rank = score(letter) { matches.append((letter, rank)) }
        }
        matches.sort {
            if !newest && $0.1 != $1.1 { return $0.1 > $1.1 }
            return ($0.0.sent ?? .distantPast) > ($1.0.sent ?? .distantPast)
        }
        var positions: [String: Int] = [:]
        var seen = Set<String>()
        var groups: [ResultGroup] = []
        for (letter, _) in matches {
            let key = letter.messageID.isEmpty ? letter.id.uuidString : letter.messageID
            guard seen.insert(key).inserted else { continue }
            let group = grouped ? letter.thread : key
            if let index = positions[group] {
                groups[index].letters.append(letter)
            } else {
                positions[group] = groups.count
                groups.append(ResultGroup(id: group, letters: [letter]))
            }
        }
        return groups
    }
}
