import CryptoKit
import Foundation

/// What a file name is about, and what it says about which copy this is.
struct DocumentName: Sendable, Equatable {
    enum Mark: Sendable { case draft, old, final, signed }

    /// The name without extension, version, copy number and the like. Empty when nothing is left.
    private(set) var words: [String] = []
    private(set) var version: [Int]?
    private(set) var marks: Set<Mark> = []
    let kind: String

    /// Two names with the same family may be versions of one document.
    var family: String { String(decoding: TextBytes.fold(words.joined(separator: " ")), as: UTF8.self) }

    private static let numbered: Set<String> = ["v", "ver", "vers", "version", "rev", "revision"]
    private static let telling: [String: Mark] = [
        "final": .final, "finalised": .final, "finalized": .final, "approved": .final, "signed": .signed, "executed": .signed, "countersigned": .signed,
        "draft": .draft, "unsigned": .draft, "wip": .draft, "old": .old, "superseded": .old, "outdated": .old, "previous": .old,
    ]
    private static let plain: Set<String> = [
        "copy", "revised", "updated", "edited", "edit", "amended", "new", "latest", "clean", "tracked", "redline", "comments", "commented",
    ]
    private static let negating: Set<String> = ["not", "be", "half", "part", "partly", "nearly", "almost"]

    init(_ name: String) {
        var stem = name as NSString
        kind = stem.pathExtension.lowercased()
        stem = stem.deletingPathExtension as NSString
        // `lease.docx.pdf`
        if DocumentText.kinds.contains(stem.pathExtension.lowercased()) { stem = stem.deletingPathExtension as NSString }
        var parts = Self.split(stem as String)

        func number(_ at: Int) -> [Int]? {
            guard parts.indices.contains(at) else { return nil }
            let numbers = parts[at].text.split(separator: ".").map { Int($0) }
            return numbers.isEmpty || numbers.contains(nil) ? nil : numbers.compactMap { $0 }
        }
        // `v2`, wherever it stands.
        if let at = parts.indices.last(where: { Self.numbered.contains(parts[$0].text.lowercased()) && number($0 + 1) != nil }) {
            version = number(at + 1)
            parts.removeSubrange(at...(at + 1))
        }
        func take(_ word: String, anywhere: Bool) -> Bool {
            let word = word.lowercased()
            if let mark = Self.telling[word], anywhere || mark != .old {
                marks.insert(mark)
                return true
            }
            return anywhere && Self.plain.contains(word)
        }
        // From the end: `lease final (1)`. A word such as `new` at the start belongs to the name.
        while let last = parts.last {
            let before = parts.count - 2
            // `2026-11` is a month, and `2026 (1)` a copy.
            if before >= 0, last.apart, last.text.count <= 2, !last.text.hasPrefix("0"), number(before + 1) != nil, last.bracketed || number(before) == nil { parts.removeLast() }
            else if take(last.text, anywhere: true) {
                parts.removeLast()
                // `part copy` is about a part.
                guard Self.telling[last.text.lowercased()] != nil else { continue }
                // `not final`, `to be signed`
                if let word = parts.last?.text.lowercased(), Self.negating.contains(word) {
                    marks.insert(.draft)
                    parts.removeLast()
                    if word == "be", parts.last?.text.lowercased() == "to" { parts.removeLast() }
                }
            } else { break }
        }
        if let first = parts.first, take(first.text, anywhere: false) { parts.removeFirst() }
        // A final draft is a draft.
        if marks.contains(.draft) { marks.subtract([.final, .signed]) }
        words = parts.map(\.text)
    }

    /// Words and numbers. `apart`: something stands between this one and the one before.
    private static func split(_ text: String) -> [(text: String, apart: Bool, bracketed: Bool)] {
        enum Class { case lower, upper, digit, other }
        var parts: [(text: String, apart: Bool, bracketed: Bool)] = [], last = Class.other
        let text = Array(text.precomposedStringWithCanonicalMapping)
        for (index, character) in text.enumerated() {
            var now: Class = character.isNumber ? .digit : character.isLetter ? (character.isUppercase ? .upper : .lower) : .other
            // `v1.2`
            if character == ".", last == .digit, index + 1 < text.count, text[index + 1].isNumber { now = .digit }
            defer { last = now }
            guard now != .other else { continue }
            let joins = last == now || (last == .upper && now == .lower)
            if joins, !parts.isEmpty { parts[parts.count - 1].text.append(character) } else {
                parts.append((String(character), last == .other, index > 0 && text[index - 1] == "("))
            }
        }
        return parts
    }

    /// What may stand between two words, a version number included.
    private static let between = "[^a-z0-9]{0,4}(?:(?:version|vers|ver|v|revision|rev)[^a-z0-9]{0,4}[0-9][0-9.]{0,8}[^a-z0-9]{0,4})?"

    /// For the engine: names that hold the words in order. nil when there is too little to go by.
    var pattern: String? {
        guard family.utf8.count >= 3 else { return nil }
        return words.prefix(12).map { word in
            word.reduce(into: "") { out, character in
                // Accents are stored in more than one way.
                let whole = String(character).precomposedStringWithCanonicalMapping, apart = String(character).decomposedStringWithCanonicalMapping
                if character.isASCII, !character.isLetter, !character.isNumber { out += "\\" + whole }
                else if Array(whole.utf8) == Array(apart.utf8) { out += whole }
                else {
                    // `Café` is often typed as `Cafe`.
                    let plain = whole.folded
                    out += "(?:\(whole)|\(apart)" + (plain.allSatisfy { $0.isASCII && $0.isLetter } ? "|\(plain))" : ")")
                }
            }
        }.joined(separator: Self.between)
    }
}

/// What a file holds, for telling whether two are the same.
struct Fingerprint: Hashable, Sendable {
    fileprivate let digest: [UInt8]

    init(_ data: Data) {
        var maker = Maker()
        maker.add([UInt8](data))
        self = maker.finish()
    }

    private init(digest: [UInt8]) { self.digest = digest }

    /// Mail changes the line endings of plain text, and may add one at the end. That does not make another document.
    struct Maker {
        private var sha = SHA256()
        private var text: Bool?
        private var lines = 0

        /// The first piece must be at least 8 KB, or all there is.
        mutating func add(_ bytes: [UInt8]) {
            if text == nil { text = !bytes.prefix(8192).contains(0) }
            guard text == true else { return sha.update(data: bytes) }
            var kept: [UInt8] = []
            kept.reserveCapacity(bytes.count)
            for byte in bytes where byte != 13 {
                if byte == 10 {
                    lines += 1
                    continue
                }
                while lines > 0 {
                    kept.append(10)
                    lines -= 1
                }
                kept.append(byte)
            }
            sha.update(data: kept)
        }

        func finish() -> Fingerprint { Fingerprint(digest: Array(sha.finalize())) }
    }
}

/// The words of a document, reduced to what is needed to compare them.
struct DocumentText: Sendable {
    private static let plain: Set<String> = ["txt", "md", "markdown", "csv", "tex"]
    private static let office: Set<String> = ["doc", "docx", "rtf", "odt"]
    /// One document may be saved as several of these.
    static let kinds: Set<String> = plain.union(office).union(["pdf", "pages"])
    private static let longest = 32 << 20

    /// Every run of three words.
    private let runs: Set<UInt64>
    /// Some of the document could not be read.
    private(set) var partial = false

    /// nil when there are too few words to tell anything.
    init?(_ text: String) {
        var words: [UInt64] = [], word: UInt64 = 0
        func mix(_ hash: UInt64, _ next: UInt64) -> UInt64 { (hash ^ next) &* 0x100000001B3 }
        let start: UInt64 = 0xCBF29CE484222325
        for byte in TextBytes.fold(DocumentStore.spaced(DocumentStore.tidy(text))) + [32] {
            if byte >= 0x80 || byte &- 97 < 26 || byte &- 48 < 10 { word = mix(word == 0 ? start : word, UInt64(byte)) }
            else if word != 0 {
                words.append(word)
                word = 0
            }
        }
        guard words.count >= 12 else { return nil }
        runs = Set((2..<words.count).map { mix(mix(words[$0 - 2], words[$0 - 1]), words[$0]) })
    }

    /// How much of the wording two documents share, from 0 to 1.
    func shared(with other: Self) -> Double {
        let both = runs.intersection(other.runs).count
        let all = Double(both) / Double(runs.count + other.runs.count - both)
        // A page added to a short letter leaves most of the letter in place.
        let most = Double(both) / Double(min(runs.count, other.runs.count))
        return min(runs.count, other.runs.count) >= 30 && most >= 0.8 && all >= 0.2 ? max(all, 0.5) : all
    }

    /// The words of a file. nil when they cannot be read.
    static func read(_ file: URL, kind: String, pages: PageReader?) async -> Self? {
        guard let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber, size.intValue <= longest else { return nil }
        if plain.contains(kind) {
            return (try? Data(contentsOf: file)).flatMap { Self(String(decoding: $0, as: UTF8.self)) }
        }
        if office.contains(kind) { return await convert(file).flatMap { Self(String(decoding: $0, as: UTF8.self)) } }
        guard kind == "pdf", let pages else { return nil }
        var text = "", whole = false
        for await reply in pages.read(PageJob(path: file.path, scan: false, from: 1)) {
            if let page = reply.text { text += page + "\n" }
            if text.utf8.count > 4 << 20 { break }
            whole = reply.end == .read
        }
        var found = Self(text)
        found?.partial = !whole
        return found
    }

    /// Apple’s converter, which comes with macOS. It runs apart from the app, so a broken file cannot harm it.
    private static func convert(_ file: URL) async -> Data? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process(), output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
                process.arguments = ["-noload", "-convert", "txt", "-encoding", "UTF-8", "-stdout", file.path]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return done.resume(returning: nil) }
                let id = process.processIdentifier
                let watchdog = DispatchWorkItem { kill(id, SIGKILL) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: watchdog)
                let text = try? output.fileHandleForReading.readToEnd()
                // Before the process is collected, after which its number could be another's.
                watchdog.cancel()
                process.waitUntilExit()
                done.resume(returning: process.terminationStatus == 0 ? text : nil)
            }
        }
    }
}

/// Where a document has been: its versions, their copies, and the messages that carried them.
struct DocumentHistory: Sendable {
    enum Origin: Sendable, Equatable {
        /// Saved from a message, as macOS noted when it was saved.
        case mail(sender: String, subject: String)
        case web(String)
    }
    struct Copy: Sendable, Identifiable {
        let path: String
        let created, modified: Date?
        var origin: Origin?
        var id: String { path }
        var hit: FileHit { FileHit(path: path, isFolder: false, size: nil, modified: modified) }
        var name: String { (path as NSString).lastPathComponent }
    }
    struct Sending: Sendable, Identifiable {
        let letter: Letter
        let name: String
        let index: Int
        var id: String { "\(letter.id) \(index)" }
    }
    struct Version: Sendable, Identifiable {
        var id = 0
        var copies: [Copy] = []
        var sendings: [Sending] = []
        /// Its name, with a date when another version has the same one.
        var label = ""

        var names: [String] { copies.map(\.name) + sendings.map(\.name) }
        /// The earliest sign of these contents. Copying a file may give it a later date.
        var since: Date? { (copies.compactMap(\.modified) + sendings.compactMap(\.letter.sent)).min() }
        var lastSent: Sending? { sendings.filter { $0.letter.sent != nil }.max { $0.letter.sent! < $1.letter.sent! } }
    }
    struct Event: Sendable, Identifiable {
        enum Kind: Sendable { case sent, saved, changed }
        let id: Int
        let kind: Kind
        let date: Date
        let title, detail: String
        let version: Int
    }
    /// Something that may belong to this document, and why that is not sure.
    struct Maybe: Sendable, Identifiable {
        let version: Version
        /// The share of the wording that is the same. nil when it could not be compared.
        let shared: Double?
        var id: String { version.copies.first?.path ?? version.sendings.first?.id ?? "" }
    }
    enum Verdict: Sendable, Equatable {
        /// All copies are the same.
        case same
        case likely(Int, [String])
        case unclear([String])
    }

    /// Oldest first.
    var versions: [Version]
    /// The version that was asked about.
    var asked = 0
    var maybe: [Maybe] = []
    /// Files with the same name and other contents.
    var others = 0
    /// Names of files with a similar name that could not be opened, such as those only in iCloud.
    var unopened: [String] = []
    /// What was not looked at.
    var gaps: [String] = []
    /// Worked out once, because there may be hundreds of copies.
    private(set) var verdict = Verdict.same
    /// Everything that can be dated, oldest first.
    private(set) var events: [Event] = []

    /// Call again after a change to `maybe` or `unopened`.
    mutating func settle() {
        verdict = judged()
        events = dated()
    }

    init(versions found: [Version], asked at: Int) {
        let order = found.indices.sorted { (found[$0].since ?? .distantPast, $0) < (found[$1].since ?? .distantPast, $1) }
        versions = order.enumerated().map { index, old in
            var version = found[old]
            version.id = index
            version.copies.sort { ($0.created ?? .distantPast, $0.path) < ($1.created ?? .distantPast, $1.path) }
            version.sendings.sort { ($0.letter.sent ?? .distantPast, $0.id) < ($1.letter.sent ?? .distantPast, $1.id) }
            return version
        }
        asked = order.firstIndex(of: at) ?? 0
        // The name that says most about which version this is.
        let names = versions.map { version in
            version.names.enumerated().max { a, b in
                func weight(_ name: String) -> Int { DocumentName(name).marks.count * 2 + (DocumentName(name).version == nil ? 0 : 1) }
                let (left, right) = (weight(a.element), weight(b.element))
                return left != right ? left < right : a.offset > b.offset
            }?.element ?? ""
        }
        for index in versions.indices {
            let twice = names.count { $0 == names[index] } > 1
            let date = twice ? versions[index].since.map { ", \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "" : ""
            versions[index].label = names[index] + date
        }
        settle()
    }

    private func dated() -> [Event] {
        var found: [(kind: Event.Kind, date: Date, title: String, detail: String, version: Int)] = []
        for version in versions {
            for sending in version.sendings {
                guard let date = sending.letter.sent else { continue }
                let to = sending.letter.recipients
                found.append((.sent, date, "\(sending.letter.senderName) sent it" + (to.isEmpty ? "" : " to \(to)"), sending.letter.subject, version.id))
            }
            for copy in version.copies {
                let folder = copy.hit.folder
                if let date = copy.created {
                    let origin = switch copy.origin {
                    case .mail(let sender, _): " from a message by \(sender)"
                    case .web(let host): " from \(host)"
                    case nil: ""
                    }
                    found.append((.saved, date, "Saved in \(folder)\(origin)", copy.name, version.id))
                }
                if let date = copy.modified, date > (copy.created ?? .distantFuture).addingTimeInterval(60) {
                    found.append((.changed, date, "Last changed in \(folder)", copy.name, version.id))
                }
            }
        }
        return found.sorted { ($0.date, $0.title) < ($1.date, $1.title) }.enumerated().map {
            Event(id: $0, kind: $1.kind, date: $1.date, title: $1.title, detail: $1.detail, version: $1.version)
        }
    }

    /// Which version is final, as far as names, dates and mail tell. Signs that disagree are laid out, not weighed.
    private func judged() -> Verdict {
        guard versions.count > 1 else {
            if maybe.isEmpty { return unopened.isEmpty ? .same : .unclear(["A file with a similar name could not be opened: \(unopened[0])."]) }
            return .unclear([maybe.count == 1 ? "One more document may be a version of it. See below." : "\(maybe.count) more documents may be versions of it. See below."])
        }
        func day(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .omitted) }
        func told(_ version: Version) -> Set<DocumentName.Mark> {
            let marks = version.names.reduce(into: Set<DocumentName.Mark>()) { $0.formUnion(DocumentName($1).marks) }
            // A draft that somebody saved again as the final one.
            return marks.isDisjoint(with: [.final, .signed]) ? marks : marks.subtracting([.draft])
        }
        func number(_ version: Version) -> [Int]? { version.names.compactMap { DocumentName($0).version }.max { $0.lexicographicallyPrecedes($1) } }
        let marks = versions.map(told), numbers = versions.map(number)
        var signs: [(version: Int, text: String)] = []

        // A signed copy counts for more than one that is called final, and that for more than a number.
        let signed = versions.indices.filter { marks[$0].contains(.signed) }, final = versions.indices.filter { marks[$0].contains(.final) }
        let pool = !signed.isEmpty ? signed : !final.isEmpty ? final : Array(versions.indices)
        let word = !signed.isEmpty ? "signed" : !final.isEmpty ? "final" : nil
        func highest(_ among: [Int]) -> [Int] {
            let top = among.compactMap { numbers[$0] }.max { $0.lexicographicallyPrecedes($1) }
            return top.map { top in among.filter { numbers[$0] == top } } ?? []
        }
        let leaders = highest(Array(versions.indices))
        if let word, let last = pool.last {
            // Numbers decide only when each has one.
            let best = pool.allSatisfy { numbers[$0] != nil } ? highest(pool) : [], pick = best.count == 1 ? best[0] : last
            if pool.count > 1, best.count != 1 {
                guard let late = versions[last].since, let early = versions[pool[pool.count - 2]].since, early < late else {
                    return .unclear(["\(pool.count) versions say \(word) in their names, and neither numbers nor dates tell them apart."])
                }
            }
            signs.append((pick, pool.count > 1 ? "is the last of \(pool.count) whose names say \(word)" : "says \(word) in its name"))
        }
        // `lease signed` need not have a number to come after `lease v3`.
        if leaders.count == 1, let top = numbers[leaders[0]], signs.first.map({ numbers[$0.version] != nil }) ?? true {
            signs.append((leaders[0], "has the highest version number, \(top.map(String.init).joined(separator: "."))"))
        }
        let last = versions.count - 1
        if let date = versions[last].since, versions[last - 1].since.map({ $0 < date }) ?? false {
            signs.append((last, "has the newest contents, from \(day(date))"))
        }
        guard let first = signs.first?.version else { return .unclear(["Nothing in the names or dates tells the versions apart."]) }
        guard signs.allSatisfy({ $0.version == first }) else { return .unclear(signs.map { "\(versions[$0.version].label) \($0.text)." }) }
        if let mark = marks[first].contains(.draft) ? "a draft" : marks[first].contains(.old) ? "old" : nil {
            return .unclear(signs.map { "\(versions[first].label) \($0.text)." } + ["Its name also says that it is \(mark)."])
        }
        // Something that could not be compared may still be the one that was signed, or a later one.
        for other in maybe.map(\.version) + unopened.map({ Version(copies: [Copy(path: $0, created: nil, modified: nil)]) }) {
            let its = told(other), name = other.names.first ?? ""
            let more = its.contains(.signed) && !marks[first].contains(.signed) ? "says signed in its name"
                : its.contains(.final) && marks[first].isDisjoint(with: [.final, .signed]) ? "says final in its name"
                : number(other).map { (numbers[first] ?? []).lexicographicallyPrecedes($0) } == true && word == nil ? "has a higher version number"
                : (other.since ?? .distantPast) > (versions[first].since ?? .distantPast) ? "is newer" : nil
            if let more { return .unclear(signs.map { "\(versions[first].label) \($0.text)." } + ["\(name.capped(300)) \(more), but it is not sure that it is a version of this document."]) }
        }
        let latest = versions.compactMap(\.lastSent).max { $0.letter.sent! < $1.letter.sent! }
        // An older version that was sent after the newest was made may be the one agreed on.
        if word == nil, let latest, let date = latest.letter.sent, date > versions[first].since ?? .distantFuture,
           let other = versions.first(where: { $0.sendings.contains { $0.id == latest.id } }), other.id != first {
            return .unclear(signs.map { "\(versions[first].label) \($0.text)." } + ["\(other.label) was sent after that, on \(day(date))."])
        }
        var reasons = signs.map { "It \($0.text)." }
        if signs.count == 1, word == nil, leaders.isEmpty { reasons.append("No name says which one is final, so this goes by date alone.") }
        if let sent = latest, let date = sent.letter.sent {
            let to = sent.letter.recipients
            if versions[first].sendings.contains(where: { $0.id == sent.id }) {
                reasons.append("It was also the last one sent" + (to.isEmpty ? "" : ", to \(to)") + " on \(day(date)).")
            } else if let other = versions.first(where: { $0.sendings.contains { $0.id == sent.id } }) {
                reasons.append("The last one sent was another: \(other.label)" + (to.isEmpty ? "" : ", to \(to)") + " on \(day(date)).")
            }
        }
        return .likely(first, reasons)
    }
}

extension Letter {
    /// The people it went to, by name where there is one.
    var recipients: String {
        var people: [String] = [], person = "", quoted = false
        func finish() {
            let name = String(person.prefix { $0 != "<" }).trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).trimmed
            let shown = name.isEmpty ? person.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "<>")) : name
            if !shown.isEmpty { people.append(shown) }
            person = ""
        }
        for character in to {
            if character == "\"" { quoted.toggle() }
            if character == ",", !quoted { finish() } else { person.append(character) }
        }
        finish()
        return people.count > 4 ? people.prefix(3).joined(separator: ", ") + " and \(people.count - 3) others" : people.joined(separator: ", ")
    }
}

enum DocumentSeed: Sendable, Equatable {
    case file(String)
    /// A letter's id, and the place among its attachments.
    case attachment(Int, Int)
}

/// Finds the copies and versions of one document among files and mail. Keeps nothing afterwards.
struct DocumentTracer: Sendable {
    typealias Engine = @Sendable (Data) async throws -> Data
    /// Asks the search engine for files. nil leaves files out.
    var engine: Engine?
    var mail: MailImport?
    /// The program that reads PDFs.
    var helper: URL?
    /// At most this many files and as many messages are opened at each step, newest first.
    var most = 400
    /// Files that programs keep for themselves, which are left out.
    var machinery: @Sendable (String) -> Bool = { Ranking.isMachinery($0) }

    /// Two versions share at least this much of their wording.
    private static let alike = 0.5
    /// Messages are read whole to get at what is attached, so there is a limit to that too.
    private static let mostBytes = 2 << 30

    /// One attachment of one message.
    private struct Post {
        let chunk, entry, index: Int
        let name: DocumentName
        let size: ClosedRange<Int>
        let thread: UInt64
        let sent: Double
        var place: [Int] { [chunk, entry, index] }
    }

    /// A file this large is opened for its name alone only when it could be compared.
    private static let large = 100 << 20
    private static let folder = "mac-search-history-"

    private enum Tie { case size, thread, name }

    /// What is known so far.
    private struct Found {
        var copies: [String: (copy: DocumentHistory.Copy, print: Fingerprint, size: Int)] = [:]
        var sendings: [[Int]: (sending: DocumentHistory.Sending, print: Fingerprint, size: Int, thread: UInt64)] = [:]
        /// Files and attachments already opened, or found to be out of reach.
        var tried = Set<String>(), opened = Set<[Int]>()
        var texts: [Fingerprint: DocumentText] = [:]
        var compared = Set<Fingerprint>()
        /// The versions, in the order found.
        var sure: [Fingerprint] = []
        /// Why the others were looked at.
        var ties: [Fingerprint: Tie] = [:]
        var away = 0, closed = 0, long = 0, bytes = 0
        var large = Set<String>()
        var unopened: [String] = []
        var cut = false, mailChanged = false
        var problem: String?
    }

    func trace(_ seed: DocumentSeed) async throws -> DocumentHistory {
        let pages = helper.map { PageReader(executable: $0, patience: 20) }
        defer { pages?.stop() }
        let posts = listed(seed)
        var found = Found()
        let first: Fingerprint?
        switch seed {
        case .file(let shown):
            // The engine lists the file itself, and not links to it.
            let path = Self.real(shown)
            await take([path], .name, pages, &found)
            first = found.copies[path]?.print
            if first == nil {
                throw DocumentFailure(found.away > 0 ? "This file is only in iCloud. Download it in Finder, then try again." : "This file could not be read. It may have been moved, or Mac Search may not be allowed to open it.")
            }
            if found.copies[path]?.size == 0 { throw DocumentFailure("This file is empty, so there is nothing to follow.") }
        case .attachment(let letter, let index):
            guard let post = posts.first(where: { Letter.id(chunk: $0.chunk, entry: $0.entry) == letter && $0.index == index }) else { throw DocumentFailure("This attachment is no longer open.") }
            try await take([post], .name, pages, &found)
            first = found.sendings[post.place]?.print
            if first == nil {
                throw DocumentFailure(found.mailChanged ? MailImport.Failure.changed.rawValue : "This attachment could not be read whole, so its copies cannot be found.")
            }
            if found.sendings[post.place]?.size == 0 { throw DocumentFailure("This attachment is empty, so there is nothing to follow.") }
        }
        guard let first else { throw DocumentFailure("This document could not be read.") }
        found.sure = [first]

        // Each version may have names, sizes and conversations of its own to follow. So may a copy of one that was followed before.
        var families = Set<String>(), sizes = Set<Int>(), threads = Set<UInt64>()
        for round in 0...5 {
            try Task.checkCancellation()
            let sure = Set(found.sure)
            var names: [DocumentName] = [], lengths = Set<Int>(), talks = Set<UInt64>()
            for item in found.copies.values where sure.contains(item.print) {
                names.append(DocumentName(item.copy.name))
                lengths.insert(item.size)
            }
            for item in found.sendings.values where sure.contains(item.print) {
                names.append(DocumentName(item.sending.name))
                lengths.insert(item.size)
                talks.insert(item.thread)
            }
            names = names.filter { $0.pattern != nil && families.insert(Self.group($0)).inserted }
            lengths = lengths.filter { sizes.insert($0).inserted }
            talks = talks.filter { threads.insert($0).inserted }
            if names.isEmpty, lengths.isEmpty, talks.isEmpty { break }
            guard round < 5 else {
                found.cut = true
                break
            }

            for name in names {
                try Task.checkCancellation()
                let kinds = DocumentText.kinds.contains(name.kind) ? DocumentText.kinds.sorted().joined(separator: ",") : name.kind
                var fields = ["re": name.pattern ?? ""]
                if !kinds.isEmpty { fields["ext"] = kinds }
                let hits = await list(fields, &found).filter { Self.group(DocumentName(($0 as NSString).lastPathComponent)) == Self.group(name) }
                await take(hits, .name, pages, &found)
                try await take(posts.filter { Self.group($0.name) == Self.group(name) }, .name, pages, &found)
            }
            for size in lengths.sorted() {
                try Task.checkCancellation()
                // Mail may have added or taken a line ending of plain text.
                let hits = await list(["size": "\(max(1, size - 2))..\(size + 2)"], &found)
                await take(hits, .size, pages, &found)
            }
            try await take(posts.filter { post in lengths.contains { post.size.overlaps($0 - 2...$0 + 2) } }, .size, pages, &found)
            try await take(posts.filter { talks.contains($0.thread) && DocumentText.kinds.contains($0.name.kind) }, .thread, pages, &found)

            // A version may be closer to another version than to the one that was asked about.
            var grew = true
            while grew {
                try Task.checkCancellation()
                grew = false
                for (print, tie) in found.ties where tie == .name && !found.sure.contains(print) {
                    if let shared = Self.closest(print, found), shared >= Self.alike {
                        found.sure.append(print)
                        grew = true
                    }
                }
            }
        }
        try Task.checkCancellation()
        return report(found)
    }

    /// Names that may be versions of each other. A document may be saved in another format.
    private static func group(_ name: DocumentName) -> String {
        name.family + "/" + (DocumentText.kinds.contains(name.kind) ? "text" : name.kind)
    }

    /// The most that `print` shares with any version. nil when nothing could be compared.
    private static func closest(_ print: Fingerprint, _ found: Found) -> Double? {
        guard let text = found.texts[print] else { return nil }
        return found.sure.compactMap { found.texts[$0]?.shared(with: text) }.max()
    }

    private func report(_ found: Found) -> DocumentHistory {
        func version(_ print: Fingerprint) -> DocumentHistory.Version {
            DocumentHistory.Version(copies: found.copies.values.filter { $0.print == print }.map(\.copy),
                                    sendings: found.sendings.values.filter { $0.print == print }.map(\.sending))
        }
        var history = DocumentHistory(versions: found.sure.map(version), asked: 0)
        for (print, tie) in found.ties where tie != .size && !found.sure.contains(print) {
            let shared = Self.closest(print, found)
            let partly = found.texts[print]?.partial == true || found.sure.allSatisfy { found.texts[$0]?.partial != false }
            if tie == .name, shared == nil || partly { history.maybe.append(.init(version: version(print), shared: nil)) }
            else if tie == .name { history.others += 1 }
            // Went along in the same conversation, under another name.
            else if let shared, shared >= Self.alike { history.maybe.append(.init(version: version(print), shared: shared)) }
        }
        history.maybe.sort { ($0.version.since ?? .distantPast, $0.id) > ($1.version.since ?? .distantPast, $1.id) }
        history.unopened = found.unopened.sorted()
        history.settle()
        func counted(_ count: Int, _ one: String, _ more: String) { if count > 0 { history.gaps.append("\(count) \(count == 1 ? one : more)") } }
        if let problem = found.problem { history.gaps.append(problem) }
        counted(found.away, "file that is only in iCloud", "files that are only in iCloud")
        counted(found.closed, "file that could not be opened", "files that could not be opened")
        counted(found.large.subtracting(found.copies.keys).count, "large file with a similar name and another size", "large files with a similar name and another size")
        counted(found.long, "message over 64 MB", "messages over 64 MB")
        if found.mailChanged { history.gaps.append("mail from an export that was moved or changed") }
        if found.cut { history.gaps.append("some files or messages, because there were too many to compare") }
        return history
    }

    // MARK: Files

    /// Files that the engine lists, newest first, without those that programs keep for themselves.
    private func list(_ fields: [String: String], _ found: inout Found) async -> [String] {
        guard let engine else { return [] }
        var request: [String: Any] = ["q": "", "kind": "file", "limit": 5000]
        for (key, value) in fields { request[key] = value }
        do {
            let hits = try FileRequest.reply(await engine(JSONSerialization.data(withJSONObject: request))).hits
            if hits.count >= 5000 { found.cut = true }
            return hits.filter { !$0.isFolder && !machinery($0.path) }
                .sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }.map(\.path)
        } catch FileFailure.indexing {
            found.problem = "files that are still being listed"
        } catch { found.problem = "some files, because file search failed" }
        return []
    }

    private func take(_ paths: [String], _ tie: Tie, _ pages: PageReader?, _ found: inout Found) async {
        var left = most
        for path in paths {
            if Task.isCancelled { return }
            let kind = (path as NSString).pathExtension.lowercased()
            if !found.tried.contains(path) {
                // Reading it would take long and say only that it is another one. If it is the same, its size leads to it.
                if tie == .name, !found.copies.isEmpty || !found.sendings.isEmpty, !DocumentText.kinds.contains(kind), Self.size(path) > Self.large {
                    found.large.insert(path)
                    continue
                }
                guard left > 0 else {
                    found.cut = true
                    return
                }
                left -= 1
                found.tried.insert(path)
                // Opening it could download it.
                if DocumentStore.isAway(path) {
                    found.away += 1
                    if tie == .name { found.unopened.append((path as NSString).lastPathComponent) }
                    continue
                }
                switch Self.open(path) {
                case .gone: continue
                case .closed:
                    found.closed += 1
                    if tie == .name { found.unopened.append((path as NSString).lastPathComponent) }
                case .read(let copy, let print, let size): found.copies[path] = (copy, print, size)
                }
            }
            guard let print = found.copies[path]?.print else { continue }
            note(print, tie, &found)
            if tie != .size, DocumentText.kinds.contains(kind), found.compared.insert(print).inserted {
                found.texts[print] = await DocumentText.read(URL(fileURLWithPath: path), kind: kind, pages: pages)
            }
        }
    }

    private func note(_ print: Fingerprint, _ tie: Tie, _ found: inout Found) {
        // A shared name says more than a shared conversation, and that more than a size.
        switch (found.ties[print], tie) {
        case (nil, _), (.size, _), (_, .name): found.ties[print] = tie
        default: break
        }
    }

    private enum Opened { case gone, closed, read(DocumentHistory.Copy, Fingerprint, Int) }

    private static func real(_ path: String) -> String {
        guard let found = realpath(path, nil) else { return path }
        defer { free(found) }
        return String(cString: found)
    }

    private static func size(_ path: String) -> Int {
        var about = stat()
        return lstat(path, &about) == 0 ? Int(about.st_size) : 0
    }

    private static func open(_ path: String) -> Opened {
        // iCloud may have taken the file back just now. Reading it must fail then, and not download it.
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT) }
        let file = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        // A link is not a copy.
        guard file >= 0 else { return [ENOENT, ENOTDIR, ELOOP].contains(errno) ? .gone : .closed }
        defer { close(file) }
        var about = stat()
        guard fstat(file, &about) == 0, about.st_mode & S_IFMT == S_IFREG else { return .closed }
        var maker = Fingerprint.Maker(), size = 0
        while true {
            if Task.isCancelled { return .gone }
            var failed = false
            let bytes = [UInt8](unsafeUninitializedCapacity: 1 << 20) { buffer, filled in
                while filled < buffer.count {
                    let got = Darwin.read(file, buffer.baseAddress! + filled, buffer.count - filled)
                    if got < 0, errno == EINTR { continue }
                    if got < 0 { failed = true }
                    if got <= 0 { break }
                    filled += got
                }
            }
            if failed { return .closed }
            if bytes.isEmpty { break }
            maker.add(bytes)
            size += bytes.count
        }
        /// Files without a date have one near 1970.
        func date(_ time: timespec) -> Date? { time.tv_sec > 315_532_800 ? Date(timeIntervalSince1970: Double(time.tv_sec)) : nil }
        return .read(DocumentHistory.Copy(path: path, created: date(about.st_birthtimespec), modified: date(about.st_mtimespec), origin: origin(file)), maker.finish(), size)
    }

    /// Where macOS noted that a saved file came from.
    private static func origin(_ file: Int32) -> DocumentHistory.Origin? {
        let name = "com.apple.metadata:kMDItemWhereFroms"
        let size = fgetxattr(file, name, nil, 0, 0, 0)
        guard size > 0, size < 65536 else { return nil }
        var data = Data(count: size)
        let got = data.withUnsafeMutableBytes { fgetxattr(file, name, $0.baseAddress, size, 0, 0) }
        guard got == size else { return nil }
        return origin(data)
    }

    static func origin(_ data: Data) -> DocumentHistory.Origin? {
        guard let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String] else { return nil }
        if values.count >= 3, values[2].hasPrefix("message:") {
            let sender = String(values[0].prefix { $0 != "<" }).trimmed
            return .mail(sender: (sender.isEmpty ? values[0] : sender).capped(200), subject: values[1].capped(200))
        }
        // Only the site: the rest of an address may hold a key.
        return values.lazy.compactMap { value in URL(string: value).flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0.host : nil } }.first.map { .web($0) }
    }

    // MARK: Mail

    /// Every attachment, newest first. A message that is in two mailboxes counts once.
    private func listed(_ seed: DocumentSeed) -> [Post] {
        guard let mail else { return [] }
        var posts: [Post] = [], seen = Set<UInt64>()
        func add(_ chunk: MailChunk, _ entry: Int) {
            guard let names = chunk.attachments[entry], let sizes = chunk.sizes[entry] else { return }
            for (index, name) in names.enumerated() {
                posts.append(Post(chunk: chunk.id, entry: entry, index: index, name: DocumentName(name), size: sizes[index],
                                  thread: chunk.entries[entry].thread, sent: chunk.entries[entry].sent))
            }
        }
        if case .attachment(let letter, _) = seed, let chunk = mail.chunks.first(where: { $0.id == letter >> 32 }) {
            // The one on show is the one to keep.
            let entry = letter & 0xFFFF_FFFF
            if chunk.entries.indices.contains(entry) {
                seen.insert(chunk.entries[entry].key)
                add(chunk, entry)
            }
        }
        for chunk in mail.chunks {
            for entry in chunk.attachments.keys.sorted() where seen.insert(chunk.entries[entry].key).inserted { add(chunk, entry) }
        }
        return posts.sorted { $0.sent > $1.sent }
    }

    private func take(_ posts: [Post], _ tie: Tie, _ pages: PageReader?, _ found: inout Found) async throws {
        guard let mail else { return }
        var left = most
        var wanted: [[Int]: [Post]] = [:], order: [[Int]] = []
        for post in posts {
            if found.opened.contains(post.place), tie == .size || !DocumentText.kinds.contains(post.name.kind) || found.sendings[post.place].map({ found.compared.contains($0.print) }) ?? true {
                if let print = found.sendings[post.place]?.print { note(print, tie, &found) }
                continue
            }
            let message = [post.chunk, post.entry]
            if wanted[message] == nil { order.append(message) }
            wanted[message, default: []].append(post)
        }
        for message in order {
            try Task.checkCancellation()
            guard left > 0, found.bytes < Self.mostBytes else {
                found.cut = true
                return
            }
            left -= 1
            guard let chunk = mail.chunks.first(where: { $0.id == message[0] }), let posts = wanted[message] else { continue }
            for post in posts { found.opened.insert(post.place) }
            found.bytes += chunk.entries[message[1]].span
            var texts: [(Fingerprint, Data, String)] = []
            do {
                try chunk.source.reading { read in
                    guard let files = try chunk.files(message[1], read: read) else {
                        found.long += 1
                        return
                    }
                    let letter = try chunk.letter(message[1], read: read)
                    for post in posts where files.indices.contains(post.index) {
                        let data = files[post.index].data, print = Fingerprint(data)
                        found.sendings[post.place] = (.init(letter: letter, name: files[post.index].name.capped(300), index: post.index), print, data.count, post.thread)
                        note(print, tie, &found)
                        if tie != .size, DocumentText.kinds.contains(post.name.kind), found.compared.insert(print).inserted { texts.append((print, data, post.name.kind)) }
                    }
                }
            } catch is MailImport.Failure {
                found.mailChanged = true
                continue
            }
            for (print, data, kind) in texts { found.texts[print] = await Self.read(data, kind, pages) }
        }
    }

    /// Remove what a comparison left behind when the app ended in the middle of it.
    static func sweep() {
        let files = FileManager.default, place = files.temporaryDirectory
        for name in (try? files.contentsOfDirectory(atPath: place.path)) ?? [] where name.hasPrefix(folder) {
            try? files.removeItem(at: place.appendingPathComponent(name))
        }
    }

    /// The readers take files, so an attachment is put in one for as long as that takes. Only this user can open it.
    private static func read(_ data: Data, _ kind: String, _ pages: PageReader?) async -> DocumentText? {
        guard DocumentText.kinds.contains(kind), kind != "pages" else { return nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(Self.folder + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("attachment." + kind)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil,
              FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return nil }
        return await DocumentText.read(file, kind: kind, pages: pages)
    }
}
