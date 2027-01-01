import Foundation

/// A question, and the words to look for.
struct Question: Sendable {
    struct Term: Sendable, Equatable {
        /// The start of the word, in lower case. It also finds longer forms: `agree` finds `agreement`.
        let stem: String
        let folded: [UInt8]
        /// Short words must stand whole, or `car` would find `care`.
        let whole: Bool
        /// Suggested by the model, not typed.
        let suggested: Bool

        init(_ stem: String, suggested: Bool) {
            self.stem = stem
            folded = TextBytes.fold(stem)
            whole = stem.count < 4
            self.suggested = suggested
        }

        /// The plural of a short word.
        var plural: String { stem + (["s", "x", "z", "ch", "sh"].contains(where: stem.hasSuffix) ? "es" : "s") }

        func matches(_ word: [UInt8]) -> Bool {
            guard word.starts(with: folded) else { return false }
            return !whole || word.count == folded.count || word == TextBytes.fold(plural)
        }
    }
    private static let mostTyped = 12, mostSuggested = 8
    /// Words that say how something is asked, not what about.
    private static let common = Set("""
    a about after again all also am an and any anything are as ask at be because been before being but by can could did do does doing don done each else ever \
    every find for from get give given go going got had has have having he her here hers him his how i if in into is isn it its just know let like ll long look many \
    may me might mine more most much must my need no not now of off on once one only or other our ours out over own please re s said say says search send sent shall \
    she should show since so some someone something still such t tell than that the their them then there these they thing things this those to told too under until \
    up us ve very want was wasn we were what when where which while who whom whose why will with won would wrote yes yet you your yours \
    answer document documents email emails file files mail mails message messages pdf pdfs question
    """.split(separator: " ").map(String.init))

    let text: String
    private(set) var terms: [Term] = []

    /// nil when there is nothing to look for.
    init?(_ text: String) {
        self.text = text.trimmed
        add(text, suggested: false, most: Self.mostTyped)
        if terms.isEmpty { return nil }
    }

    /// Words that are not in the question but may be in its answer.
    mutating func add(suggestions: [String]) { add(suggestions.joined(separator: " "), suggested: true, most: Self.mostSuggested) }

    private mutating func add(_ text: String, suggested: Bool, most: Int) {
        let start = terms.count
        for word in text.capped(4000).lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where terms.count - start < most {
            guard !Self.common.contains(String(word)), word.count > 1 || word.allSatisfy(\.isNumber) else { continue }
            let term = Term(Self.stem(String(word)), suggested: suggested)
            if !term.folded.isEmpty, !terms.contains(where: { $0.matches(term.folded) }) { terms.append(term) }
        }
    }

    /// Takes off common English endings, when enough is left.
    private static func stem(_ word: String) -> String {
        if word == "news" || ["ss", "us", "is"].contains(where: word.hasSuffix) { return word }
        if ["xes", "sses", "ches", "shes"].contains(where: word.hasSuffix), word.count > 4 { return String(word.dropLast(2)) }
        for (ending, kept) in [("ies", 4), ("ing", 4), ("ed", 4), ("s", 3)] where word.hasSuffix(ending) && word.count - ending.count >= kept {
            let stem = word.dropLast(ending.count)
            // planning, cancelled
            let doubled = ending.first != "s" && ending != "ies" && stem.count > 4 && stem.last == stem.dropLast().last
            return String(doubled ? stem.dropLast() : stem)
        }
        return word
    }

    /// Typed as a question, so Return asks it.
    static func asks(_ text: String) -> Bool {
        let text = text.trimmed
        return text.hasSuffix("?") && text.contains(" ") && Question(text) != nil
    }
}

/// A page, a text file or a message that may hold the answer.
struct Candidate: Sendable {
    enum Origin: Sendable {
        case file(FileHit)
        case mail(Letter)
    }
    let origin: Origin
    /// The page of a PDF or scan.
    var page: Int?
    let text: String

    var id: String {
        switch origin {
        case .file(let hit): "file:" + hit.path
        case .mail(let letter): "mail:\(letter.id)"
        }
    }

    /// What is known about it besides its text, on one line.
    var heading: String {
        var parts: [String]
        switch origin {
        case .file(let hit):
            parts = ["File \(hit.name)", "in folder \((hit.path as NSString).deletingLastPathComponent.components(separatedBy: "/").last ?? "")"]
            if let page { parts.append("page \(page)") }
            if let date = hit.modified { parts.append("changed \(Self.day(date))") }
        case .mail(let letter):
            parts = ["Email from \(letter.from.capped(200))", "to \(letter.to.capped(200))"]
            if let date = letter.sent { parts.append("sent \(Self.day(date))") }
            parts.append("subject: \(letter.subject.capped(300))")
            if !letter.attachments.isEmpty { parts.append("attached: \(letter.attachments.prefix(5).joined(separator: ", "))") }
        }
        return TextBytes.collapse(Array(parts.joined(separator: ", ").utf8))
    }

    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).day().month(.wide).year().locale(Locale(identifier: "en_GB")))
    }
}

/// What one source found.
struct Found: Sendable {
    var candidates: [Candidate] = []
    /// How many pages, files or messages hold each term, in the order of the question's terms.
    var counts: [Int] = []
    var total = 0
    /// Not everything was looked at.
    var partial = false
}

/// A text as words, each with its place.
struct Words {
    struct Word {
        let range: Range<String.Index>
        let folded: [UInt8]
    }
    let all: [Word]

    init(_ text: String) {
        all = text.split { !$0.isLetter && !$0.isNumber }.map { Word(range: $0.startIndex..<$0.endIndex, folded: TextBytes.fold(String($0))) }
            .filter { !$0.folded.isEmpty }
    }
}

/// A piece of a candidate, short enough that several fit in the model's view.
struct Passage: Sendable {
    let candidate: Candidate
    let text: String
    /// The line of the file it starts on.
    let line: Int
    fileprivate(set) var score: Double

    private static let wide = 120, step = 30
    /// A book that mentions everything must not keep the others out.
    private static let perSource = 3

    /// The pieces that hold most of the question's words, rare words counting for more.
    static func best(_ found: [Found], _ terms: [Question.Term], most: Int = 10, tokens: Int = 6000) throws -> [Passage] {
        let total = Double(found.reduce(0) { $0 + $1.total })
        let weights = terms.indices.map { index in
            let count = Double(found.reduce(0) { $0 + ($1.counts.indices.contains(index) ? $1.counts[index] : 0) })
            return (terms[index].suggested ? 0.5 : 1) * log(1 + (total + 1) / (count + 1))
        }
        var seen = Set<[[UInt8]]>(), used: [String: Int] = [:], left = tokens
        var picked: [Passage] = []
        let all = try found.flatMap(\.candidates).flatMap {
            try Task.checkCancellation()
            return pieces($0, terms, weights)
        }
        for (passage, words) in all.sorted(by: { $0.0.score > $1.0.score }) {
            guard picked.count < most else { break }
            let id = passage.candidate.id
            // Copies of a file, and quoted replies.
            guard used[id, default: 0] < perSource, cost(passage) <= left, seen.insert(words).inserted else { continue }
            used[id, default: 0] += 1
            left -= cost(passage)
            picked.append(passage)
        }
        return picked
    }

    /// Tokens, on the high side. Common words take one for about four letters, but each digit, sign and Chinese character may take its own.
    private static func cost(_ passage: Passage) -> Int {
        let scalars = (passage.candidate.heading + passage.text).unicodeScalars
        let plain = scalars.count { $0 == " " || ($0.isASCII && $0.properties.isAlphabetic) }
        return plain / 3 + (scalars.count - plain) + 8
    }

    private static func pieces(_ candidate: Candidate, _ terms: [Question.Term], _ weights: [Double]) -> [(Passage, [[UInt8]])] {
        let text = candidate.text, words = Words(text).all
        let named = Set(Words(candidate.heading).all.compactMap { word in terms.firstIndex { $0.matches(word.folded) } })
        let hits = words.map { word in terms.firstIndex { $0.matches(word.folded) } }
        guard !words.isEmpty, !named.isEmpty || hits.contains(where: { $0 != nil }) else { return [] }
        var windows: [(start: Int, score: Double)] = []
        for start in stride(from: 0, to: max(1, words.count - wide + step), by: step) {
            let inside = hits[start..<min(start + wide, words.count)].compactMap { $0 }, distinct = Set(inside)
            guard !distinct.isEmpty || start == 0 else { continue }
            let score = distinct.reduce(0) { $0 + weights[$1] } + named.subtracting(distinct).reduce(0) { $0 + 0.6 * weights[$1] }
            windows.append((start, score + 0.02 * Double(min(inside.count, 10))))
        }
        windows.sort { $0.score != $1.score ? $0.score > $1.score : $0.start < $1.start }
        var taken: [(Passage, [[UInt8]])] = [], starts: [Int] = []
        for window in windows where taken.count < perSource && !starts.contains(where: { abs($0 - window.start) < wide }) {
            starts.append(window.start)
            let piece = words[window.start..<min(window.start + wide, words.count)]
            guard let first = piece.first, let last = piece.last else { continue }
            // With the signs around the words, such as a currency or a full stop.
            var from = first.range.lowerBound, to = last.range.upperBound
            while from > text.startIndex, !text[text.index(before: from)].isWhitespace { from = text.index(before: from) }
            while to < text.endIndex, !text[to].isWhitespace { to = text.index(after: to) }
            let line = candidate.page == nil ? 1 + text[..<from].count { $0.isNewline } : 1
            taken.append((Passage(candidate: candidate, text: String(text[from..<to].prefix(1500)), line: line, score: window.score), piece.map(\.folded)))
        }
        return taken
    }

    /// The place in the passage where the words of `quote` stand in order. Models change spaces and signs when they copy.
    func place(of quote: String) -> Range<String.Index>? { Self.place(of: quote, in: text) }

    static func place(of quote: String, in text: String) -> Range<String.Index>? {
        // A quote with something left out has every part in the text. The longest stands for it.
        let parts = quote.replacingOccurrences(of: "...", with: "…").split(separator: "…").map { Words(String($0)).all.map(\.folded) }
            .filter { !$0.isEmpty }
        let words = Words(text).all, places = parts.map { place(of: $0, in: words, text) }
        guard places.allSatisfy({ $0 != nil }), let longest = parts.indices.max(by: { parts[$0].count < parts[$1].count }) else { return nil }
        return places[longest]
    }

    private static func place(of wanted: [[UInt8]], in words: [Words.Word], _ text: String) -> Range<String.Index>? {
        guard words.count >= wanted.count else { return nil }
        for start in 0...(words.count - wanted.count) where words[start].folded == wanted[0] {
            if zip(words[start...], wanted).allSatisfy({ $0.folded == $1 }) {
                var from = words[start].range.lowerBound, to = words[start + wanted.count - 1].range.upperBound
                // An amount without its sign says less.
                if from > text.startIndex, text[text.index(before: from)].isCurrencySymbol { from = text.index(before: from) }
                if to < text.endIndex, text[to].isCurrencySymbol || text[to] == "%" { to = text.index(after: to) }
                return from..<to
            }
        }
        return nil
    }
}
