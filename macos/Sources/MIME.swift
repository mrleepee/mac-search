import Foundation

// Bounded MIME reader for local exports. No WebKit, remote resources, scripts
// or URL navigation. Works on bytes so that large attachments are stepped over
// without being copied. They are decoded only to trace a document.
struct MIME {
    let headers: [String: String]
    let payload: ArraySlice<UInt8>

    private static let wanted: Set<String> = [
        "from", "to", "cc", "bcc", "subject", "date", "message-id", "references", "in-reply-to",
        "delivered-to", "x-original-to", "content-type", "content-disposition", "content-transfer-encoding"
    ]
    private static let headerLimit = 256 * 1024

    init(_ raw: String) { self.init(Array(raw.utf8)[...]) }

    /// `raw` uses LF line endings. Without a blank line it is all headers.
    init(_ raw: ArraySlice<UInt8>) {
        var values: [String: String] = [:]
        let start: Int = raw.withUnsafeBufferPointer { buffer in
            var key: String?
            var value: [UInt8] = []
            func flush() {
                if let key { values[key] = String(decoding: value, as: UTF8.self).trimmed }
                key = nil
            }
            var at = 0
            while at < buffer.count {
                guard at <= Self.headerLimit else {
                    values = [:]
                    return buffer.count
                }
                let end = TextBytes.find(10, in: buffer, from: at) ?? buffer.count
                if at == end {
                    flush()
                    return end + 1
                }
                if buffer[at] == 32 || buffer[at] == 9 {
                    if key != nil {
                        value.append(32)
                        value.append(contentsOf: buffer[at..<end].drop { $0 == 32 || $0 == 9 })
                    }
                } else {
                    flush()
                    // Look no further than this line, or a long body is
                    // searched again for every header without a colon.
                    if let colon = buffer[at..<end].firstIndex(of: 58) {
                        let name = String(decoding: buffer[at..<colon], as: UTF8.self).lowercased()
                        if Self.wanted.contains(name), values[name] == nil {
                            key = name
                            value = Array(buffer[(colon + 1)..<end])
                        }
                    }
                }
                at = end + 1
            }
            flush()
            return buffer.count
        }
        headers = values
        payload = raw[min(raw.startIndex + start, raw.endIndex)...]
    }

    func header(_ name: String) -> String { Self.words(headers[name] ?? "") }

    /// First `<identifier>` in a header such as References.
    func identifier(_ name: String) -> String? {
        guard let value = headers[name]?.utf8 else { return nil }
        var start: String.Index?
        for index in value.indices {
            switch value[index] {
            case 60: start = value.index(after: index)
            case 62:
                if let from = start, from < index { return String(decoding: value[from..<index], as: UTF8.self) }
                start = nil
            case 9...13, 32: start = nil
            default: break
            }
        }
        return nil
    }

    /// RFC 5322 date, with an optional weekday and the older named zones.
    static func date(_ value: String) -> Date? {
        var parts = value.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\t" })
        if let first = parts.first, Int(first) == nil { parts.removeFirst() }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard parts.count >= 4, let day = Int(parts[0]), (1...31).contains(day),
              let month = months.firstIndex(of: parts[1].prefix(3).lowercased()),
              var year = Int(parts[2]), (0...9999).contains(year) else { return nil }
        if year < 50 { year += 2000 } else if year < 1000 { year += 1900 }
        let clock = parts[3].split(separator: ":").map { Int($0) ?? -1 }
        guard (2...3).contains(clock.count), (0..<24).contains(clock[0]), (0..<60).contains(clock[1]),
              clock.count == 2 || (0...60).contains(clock[2]) else { return nil }
        var offset = 0
        if parts.count > 4 {
            let zone = parts[4]
            let named = ["EST": -5, "EDT": -4, "CST": -6, "CDT": -5, "MST": -7, "MDT": -6, "PST": -8, "PDT": -7]
            if zone.count == 5, zone.first == "+" || zone.first == "-", let digits = Int(zone.dropFirst()) {
                offset = (digits / 100 * 60 + digits % 100) * (zone.first == "-" ? -60 : 60)
            } else if let hours = named[zone.uppercased()] { offset = hours * 3600 }
        }
        // Days since 1970 in the Gregorian calendar, counting years from March.
        let shifted = month < 2 ? year - 1 : year
        let era = (shifted >= 0 ? shifted : shifted - 399) / 400
        let yearOfEra = shifted - era * 400
        let dayOfYear = (153 * ((month + 10) % 12) + 2) / 5 + day - 1
        let days = era * 146097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719468
        let seconds = days * 86400 + clock[0] * 3600 + clock[1] * 60 + (clock.count == 3 ? clock[2] : 0)
        return Date(timeIntervalSince1970: Double(seconds - offset))
    }

    private static func decode(_ bytes: some Collection<UInt8>, _ charset: String) -> String {
        let name = charset.lowercased().prefix { $0 != "*" }
        switch name {
        case "utf-8", "utf8", "us-ascii", "": return String(decoding: bytes, as: UTF8.self)
        case "iso-8859-1", "latin1": return String(data: Data(bytes), encoding: .isoLatin1) ?? ""
        default:
            let encoding = CFStringConvertIANACharSetNameToEncoding(String(name) as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: Data(bytes), encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) {
                return text
            }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// Tolerates missing padding, a cut-off end and text added after the end.
    private static func base64(_ bytes: ArraySlice<UInt8>) -> Data {
        if let data = Data(base64Encoded: Data(bytes), options: .ignoreUnknownCharacters) { return data }
        var valid = bytes.prefix { $0 != 61 }.filter {
            ($0 | 32) &- 97 < 26 || $0 &- 48 < 10 || $0 == 43 || $0 == 47
        }
        if valid.count % 4 == 1 { valid.removeLast() }
        valid += [UInt8](repeating: 61, count: (4 - valid.count % 4) % 4)
        return Data(base64Encoded: Data(valid)) ?? Data()
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }

    private static func quoted(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var i = bytes.startIndex
        while i < bytes.endIndex {
            if bytes[i] == 61, i + 1 < bytes.endIndex {
                if bytes[i + 1] == 10 {
                    i += 2
                    continue
                }
                if i + 2 < bytes.endIndex, let high = hex(bytes[i + 1]), let low = hex(bytes[i + 2]) {
                    output.append(high << 4 | low)
                    i += 3
                    continue
                }
            }
            output.append(bytes[i])
            i += 1
        }
        return output
    }

    /// One encoded word, `=?charset?B or Q?text?=`, starting at `start`.
    private static func word(_ bytes: [UInt8], at start: Int) -> (charset: String, data: [UInt8], end: Int)? {
        guard start + 1 < bytes.count, bytes[start] == 61, bytes[start + 1] == 63,
              let mark = bytes[(start + 2)...].firstIndex(of: 63), mark > start + 2, mark + 3 < bytes.count,
              bytes[mark + 2] == 63,
              let close = bytes[(mark + 3)...].firstIndex(of: 63), close + 1 < bytes.count, bytes[close + 1] == 61
        else { return nil }
        let charset = String(decoding: bytes[(start + 2)..<mark], as: UTF8.self).lowercased()
        let text = bytes[(mark + 3)..<close]
        switch bytes[mark + 1] {
        case 66, 98:
            let bare = text.filter { $0 != 61 && !TextBytes.isSpace($0) }
            let padded = bare + [UInt8](repeating: 61, count: (4 - bare.count % 4) % 4)
            guard let data = Data(base64Encoded: Data(padded)) else { return nil }
            return (charset, Array(data), close + 2)
        case 81, 113: return (charset, quoted(text.map { $0 == 95 ? 32 : $0 }[...]), close + 2)
        default: return nil
        }
    }

    static func words(_ input: String) -> String {
        guard input.contains("=?") else { return input }
        let bytes = Array(input.utf8)
        var output = ""
        // Neighbouring words are joined before decoding, since some senders
        // split one character across two of them.
        var pending: [UInt8] = []
        var charset: String?
        func flush() {
            if let charset { output += decode(pending, charset) }
            pending = []
            charset = nil
        }
        var literal = 0
        var at = 0
        while at < bytes.count {
            guard bytes[at] == 61, let found = word(bytes, at: at) else {
                at += 1
                continue
            }
            let gap = bytes[literal..<at]
            if charset == nil || !gap.allSatisfy(TextBytes.isSpace) {
                flush()
                output += String(decoding: gap, as: UTF8.self)
            }
            if charset != found.charset {
                flush()
                charset = found.charset
            }
            pending += found.data
            at = found.end
            literal = at
        }
        flush()
        return output + String(decoding: bytes[literal...], as: UTF8.self)
    }

    private func parameter(_ name: String, in value: String) -> String? {
        var quoted = false
        let parts = value.split(omittingEmptySubsequences: false) { char in
            if char == "\"" { quoted.toggle() }
            return char == ";" && !quoted
        }
        for part in parts.dropFirst() {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = String(pair[0]).trimmed.lowercased()
            let text = String(pair[1]).trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if key == name { return Self.words(text) }
            if key == name + "*" {
                let encoded = String(text.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false).last ?? "")
                return encoded.removingPercentEncoding ?? encoded
            }
        }
        return nil
    }

    /// A file that came with a message, still encoded.
    struct Attachment {
        let name: String
        fileprivate let payload: ArraySlice<UInt8>
        fileprivate let encoding: String

        /// The file as it was sent.
        var data: Data {
            switch encoding {
            case "base64": MIME.base64(payload)
            case "quoted-printable": Data(MIME.quoted(payload))
            default: Data(payload)
            }
        }

        /// The size that the decoded file can have, without decoding it.
        var size: ClosedRange<Int> {
            guard encoding == "base64" else {
                // A byte may be written as three. Line endings may have been two bytes, and the last one may not belong to the file.
                return max(0, (encoding == "quoted-printable" ? payload.count / 4 : payload.count) - 2)...payload.count * 2
            }
            let text = payload.drop(while: TextBytes.isSpace)
            guard let last = text.lastIndex(where: { !TextBytes.isSpace($0) }) else { return 0...0 }
            let count = last - text.startIndex + 1
            // Lines are of one length, all but the last.
            let line = text.prefix(4096).firstIndex(of: 10).map { $0 - text.startIndex + 1 } ?? count + 1
            let letters = count - count / line, padding = text[...last].suffix(2).count { $0 == 61 }
            let size = letters / 4 * 3 - padding
            return max(0, size - 64)...size + 64
        }
    }

    func text(attachments: inout [String]) -> String {
        var end = payload.startIndex, files: [Attachment] = []
        defer { attachments += files.map(\.name) }
        return text(files: &files, end: &end)
    }

    /// Readable text. `end` moves to where the last part used for it stops, so
    /// the message can later be shown without reading its attachments again.
    func text(files: inout [Attachment], end: inout Int) -> String {
        text(depth: 0, skip: false, files: &files, end: &end)
    }

    private func text(depth: Int, skip: Bool, files: inout [Attachment], end: inout Int) -> String {
        guard depth < 8 else { return "" }
        let type = headers["content-type"] ?? "text/plain"
        let disposition = headers["content-disposition"] ?? ""
        let filename = parameter("filename", in: disposition) ?? parameter("name", in: type)
        if filename != nil || disposition.lowercased().hasPrefix("attachment") {
            files.append(Attachment(name: filename ?? "Unnamed attachment", payload: payload,
                                    encoding: (headers["content-transfer-encoding"] ?? "").lowercased()))
            return ""
        }
        let kind = type.lowercased()
        if kind.hasPrefix("multipart/") {
            guard let boundary = parameter("boundary", in: type), !boundary.isEmpty, boundary.count <= 128 else { return "" }
            let alternative = kind.hasPrefix("multipart/alternative")
            var parts: [String] = []
            for range in sections(Array(("--" + boundary).utf8)) {
                let part = MIME(payload[range]).text(depth: depth + 1, skip: skip || alternative && !parts.isEmpty,
                                                     files: &files, end: &end)
                if !part.isEmpty { parts.append(part) }
            }
            return parts.joined(separator: "\n")
        }
        guard !skip, kind.hasPrefix("text/plain") || kind.hasPrefix("text/html") else { return "" }
        end = max(end, payload.endIndex)
        let charset = parameter("charset", in: type) ?? "utf-8"
        let value: String
        switch headers["content-transfer-encoding"]?.lowercased() {
        case "base64":
            value = Self.decode(Self.base64(payload), charset)
        case "quoted-printable": value = Self.decode(Self.quoted(payload), charset)
        default: value = Self.decode(payload, charset)
        }
        let bytes = Array(value.utf8)
        return TextBytes.collapse(kind.hasPrefix("text/html") ? Self.strip(bytes) : bytes)
    }

    /// Ranges of the parts between boundary lines. An unclosed last part, as
    /// in a truncated message, runs to the end.
    private func sections(_ marker: [UInt8]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        let base = payload.startIndex
        payload.withUnsafeBufferPointer { buffer in
            var open: Int?
            var at = 0
            while at < buffer.count {
                let end = TextBytes.find(10, in: buffer, from: at) ?? buffer.count
                if buffer[at] == 45, end - at >= marker.count, buffer[at..<(at + marker.count)].elementsEqual(marker) {
                    var rest = buffer[(at + marker.count)..<end]
                    let closing = rest.starts(with: [45, 45])
                    if closing { rest = rest.dropFirst(2) }
                    if rest.allSatisfy(TextBytes.isSpace) {
                        if let from = open { ranges.append((base + from)..<(base + at)) }
                        open = nil
                        if closing || ranges.count >= 256 { return }
                        open = min(end + 1, buffer.count)
                    }
                }
                at = end + 1
            }
            if let from = open { ranges.append((base + from)..<(base + buffer.count)) }
        }
        return ranges
    }

    private static let entities: [String: String] = [
        "nbsp": " ", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "amp": "&", "rsquo": "’", "lsquo": "‘",
        "ldquo": "“", "rdquo": "”", "ndash": "–", "mdash": "—", "hellip": "…", "pound": "£", "euro": "€",
        "copy": "©", "zwnj": "", "shy": ""
    ]

    private static func entity(_ name: String) -> String? {
        guard name.hasPrefix("#") else { return entities[name] }
        let digits = name.dropFirst()
        let code = digits.lowercased().hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
        return code.flatMap(Unicode.Scalar.init).map { $0.value < 32 ? " " : String($0) }
    }

    /// HTML without tags, comments, scripts or styles. Nothing is rendered.
    private static func strip(_ html: [UInt8]) -> [UInt8] {
        html.withUnsafeBufferPointer { src in
            var out: [UInt8] = []
            out.reserveCapacity(src.count / 2)
            func matches(_ word: String, at start: Int) -> Bool {
                let bytes = word.utf8
                return start + bytes.count <= src.count && zip(src[start...], bytes).allSatisfy { $0 | 32 == $1 | 32 }
            }
            var closed = true
            var i = 0
            while i < src.count {
                let byte = src[i]
                if byte == 60, closed, i + 1 < src.count {
                    if matches("!--", at: i + 1) {
                        var at = i + 4
                        while let end = TextBytes.find(62, in: src, from: at), !(src[end - 1] == 45 && src[end - 2] == 45) { at = end + 1 }
                        i = (TextBytes.find(62, in: src, from: at) ?? src.count) + 1
                        continue
                    }
                    let next = src[i + 1]
                    if (next | 32) &- 97 < 26 || next == 47 || next == 33 || next == 63 {
                        guard let end = TextBytes.find(62, in: src, from: i + 1) else {
                            closed = false
                            continue
                        }
                        let hidden = ["script", "style"].first {
                            matches($0, at: i + 1) && !((src[i + 1 + $0.utf8.count] | 32) &- 97 < 26)
                        }
                        i = end + 1
                        if let hidden {
                            while let open = TextBytes.find(60, in: src, from: i) {
                                i = open + 1
                                if matches("/" + hidden, at: i) { break }
                            }
                            i = (TextBytes.find(62, in: src, from: i) ?? src.count) + 1
                        } else { out.append(32) }
                        continue
                    }
                }
                if byte == 38, let end = src[(i + 1)..<min(i + 12, src.count)].firstIndex(of: 59),
                   let text = entity(String(decoding: src[(i + 1)..<end], as: UTF8.self)) {
                    out.append(contentsOf: text.utf8)
                    i = end + 1
                    continue
                }
                out.append(byte)
                i += 1
            }
            return out
        }
    }
}
