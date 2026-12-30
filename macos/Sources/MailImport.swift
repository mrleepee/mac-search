import Foundation
import Darwin

struct MailImport: Sendable {
    enum Failure: String, LocalizedError {
        case invalid = "Select a local .eml file or exported .mbox mailbox."
        case limit = "Choose a smaller export. The preview accepts up to 64 MiB and 25,000 messages."
        case empty = "No readable messages were found in this selection."
        var errorDescription: String? { rawValue }
    }
    var letters: [Letter] = []
    var skipped = 0
    let loaded = Date()
    var missing: Int { letters.filter { $0.body.isEmpty }.count }

    static func load(_ urls: [URL]) throws -> Self {
        var remaining = 64 * 1024 * 1024
        var batch = Self()
        for url in urls {
            try Task.checkCancellation()
            let ext = url.pathExtension.lowercased()
            guard url.isFileURL, ["mbox", "eml"].contains(ext) else { throw Failure.invalid }
            let package = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            guard !package || ext == "mbox" else { throw Failure.invalid }
            let file = package ? url.appendingPathComponent("mbox") : url
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.invalid }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var statbuf = stat()
            guard fstat(fd, &statbuf) == 0, statbuf.st_mode & S_IFMT == S_IFREG, statbuf.st_nlink == 1 else {
                throw Failure.invalid
            }
            guard statbuf.st_size <= remaining else { throw Failure.limit }
            let data = try handle.read(upToCount: remaining + 1) ?? Data()
            guard data.count <= remaining else { throw Failure.limit }
            remaining -= data.count
            try batch.parse(String(decoding: data, as: UTF8.self), mailbox: url.deletingPathExtension().lastPathComponent, mbox: ext == "mbox")
        }
        guard !batch.letters.isEmpty else { throw Failure.empty }
        return batch
    }

    mutating func parse(_ input: String, mailbox: String, mbox: Bool) throws {
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n")
        guard mbox else { return try append(normalized, mailbox: mailbox) }
        var message = ""
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("From "), line.firstMatch(of: /^From \S+ (?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) [A-Za-z]{3} +\d{1,2} \d{2}:\d{2}(?::\d{2})? (?:\S+ )?\d{4}(?: .*)?$/) != nil {
                if !message.isEmpty { try append(message, mailbox: mailbox) }
                message = ""
            } else {
                message.append(contentsOf: line.hasPrefix(">From ") ? line.dropFirst() : line)
                message.append("\n")
            }
        }
        if !message.isEmpty { try append(message, mailbox: mailbox) }
    }

    private static let formats: [DateFormatter] = ["d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm Z"].map {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = $0
        return fmt
    }

    private mutating func append(_ raw: String, mailbox: String) throws {
        try Task.checkCancellation()
        guard letters.count < 25000 else { throw Failure.limit }
        guard raw.utf8.count <= 12 * 1024 * 1024 else { skipped += 1; return }
        let part = MIME(raw)
        guard part.headers["from"] != nil || part.headers["subject"] != nil else { skipped += 1; return }
        let date = part.header("date").replacingOccurrences(of: #"^\w+,\s*|\s*\([^)]*\)$"#, with: "", options: .regularExpression)
        let sent = Self.formats.lazy.compactMap { $0.date(from: date) }.first
        func identifier(_ key: String) -> String? {
            guard let match = part.header(key).firstMatch(of: /<([^<>\s]+)>/) else { return nil }
            return String(match.1)
        }
        let mid = identifier("message-id") ?? ""
        let thread = identifier("references") ?? identifier("in-reply-to") ?? mid
        let to = ["to", "cc", "bcc"].map(part.header).filter { !$0.isEmpty }.joined(separator: ", ")
        var attachments: [String] = []
        let body = part.text(attachments: &attachments)
        let account = part.header("delivered-to")
        letters.append(Letter(messageID: mid, thread: thread, sent: sent, from: part.header("from"), to: to,
                              subject: part.header("subject"), body: body, account: account.isEmpty ? part.header("x-original-to") : account,
                              mailbox: mailbox, attachments: attachments))
    }
}
