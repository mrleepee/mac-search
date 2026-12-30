import Foundation

// Bounded, text-only MIME reader for local exports. No WebKit, remote
// resources, attachment payload decoding, scripts or URL navigation.
struct MIME {
    let headers: [String: String]
    let payload: String

    init(_ raw: String) {
        guard let gap = raw.range(of: "\n\n"), raw[..<gap.lowerBound].utf8.count <= 65536 else {
            headers = [:]
            payload = ""
            return
        }
        let head = raw[..<gap.lowerBound].replacingOccurrences(of: #"\n[ \t]+"#, with: " ", options: .regularExpression)
        var values: [String: String] = [:]
        for line in head.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].lowercased()
            let value = String(line[line.index(after: colon)...]).trimmed
            if values[key] == nil { values[key] = value }
        }
        headers = values
        payload = String(raw[gap.upperBound...])
    }

    func header(_ name: String) -> String { Self.words(headers[name] ?? "") }

    private static func decode(_ data: Data, _ charset: String) -> String {
        switch charset.lowercased() {
        case "iso-8859-1", "latin1": return String(data: data, encoding: .isoLatin1) ?? ""
        case "windows-1252": return String(data: data, encoding: .windowsCP1252) ?? ""
        default: return String(decoding: data, as: UTF8.self)
        }
    }

    private static func quoted(_ string: String) -> Data {
        let bytes = Array(string.replacingOccurrences(of: "=\n", with: "").utf8)
        var output = Data()
        var i = 0
        while i < bytes.count {
            if bytes[i] == 61, i + 2 < bytes.count,
               let value = UInt8(String(decoding: bytes[(i+1)...(i+2)], as: UTF8.self), radix: 16) {
                output.append(value)
                i += 3
            } else {
                output.append(bytes[i])
                i += 1
            }
        }
        return output
    }

    static func words(_ input: String) -> String {
        guard input.contains("=?") else { return input }
        let input = input.replacingOccurrences(of: #"(?<=\?=)\s+(?==\?)"#, with: "", options: .regularExpression)
        return input.replacing(/=\?([^?]+)\?([BbQq])\?([^?]*)\?=/) { match in
            let text = String(match.3)
            let data = match.2.lowercased() == "b"
                ? Data(base64Encoded: text)
                : quoted(text.replacingOccurrences(of: "_", with: " "))
            return data.map { decode($0, String(match.1)) } ?? String(match.0)
        }
    }

    private func parameter(_ name: String, in value: String) -> String? {
        for part in value.split(separator: ";").dropFirst() {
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

    func text(depth: Int = 0, attachments: inout [String]) -> String {
        guard depth < 8 else { return "" }
        let type = headers["content-type"] ?? "text/plain"
        let disposition = headers["content-disposition"] ?? ""
        let filename = parameter("filename", in: disposition) ?? parameter("name", in: type)
        if filename != nil || disposition.lowercased().hasPrefix("attachment") {
            attachments.append(filename ?? "Unnamed attachment")
            return ""
        }
        let kind = type.lowercased()
        if kind.hasPrefix("multipart/") {
            guard let boundary = parameter("boundary", in: type), !boundary.isEmpty, boundary.count <= 128 else { return "" }
            let marker = "--" + boundary
            var parts: [String] = []
            var buffer: String?
            var count = 0
            for line in payload.split(separator: "\n", omittingEmptySubsequences: false) {
                if line == marker || line == marker + "--" {
                    if let raw = buffer {
                        let part = MIME(raw).text(depth: depth + 1, attachments: &attachments)
                        if !part.isEmpty { parts.append(part) }
                    }
                    count += 1
                    if line != marker || count > 256 { break }
                    buffer = ""
                } else if buffer != nil {
                    buffer?.append(contentsOf: line)
                    buffer?.append("\n")
                }
            }
            return kind.hasPrefix("multipart/alternative") ? parts.first ?? "" : parts.joined(separator: "\n")
        }
        guard kind.hasPrefix("text/plain") || kind.hasPrefix("text/html") else { return "" }
        let charset = parameter("charset", in: type) ?? "utf-8"
        var value: String
        switch headers["content-transfer-encoding"]?.lowercased() {
        case "base64":
            guard let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) else { return "" }
            value = Self.decode(data, charset)
        case "quoted-printable": value = Self.decode(Self.quoted(payload), charset)
        default: value = payload
        }
        if kind.hasPrefix("text/html") {
            value = value.replacingOccurrences(of: #"(?is)<(script|style)\b[^>]*>.*?</\1>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"<[^<>]*>"#, with: " ", options: .regularExpression)
            for (entity, character) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
                value = value.replacingOccurrences(of: entity, with: character)
            }
        }
        return value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmed
    }
}
