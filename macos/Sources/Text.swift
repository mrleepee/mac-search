import Foundation

// Byte-level helpers for the mail index. Message text and queries go through
// the same fold, so a search is a plain byte comparison.
enum TextBytes {
    /// Folded UTF-8 for scalars 0x80 to 0x1FFF: length in the low byte, then
    /// up to seven bytes of text. Combining marks fold to nothing.
    private static let table: [UInt64] = (UInt32(0x80)..<0x2000).map { code in
        guard let scalar = Unicode.Scalar(code) else { return 0 }
        if (0x300...0x36F).contains(code) || code == 0xAD { return 0 }
        let original = Array(String(scalar).utf8)
        var bytes = Array(String(scalar).folded.utf8)
        if bytes.count > 7 { bytes = original }
        return bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) } << 8 | UInt64(bytes.count)
    }

    static func fold(_ string: String, into out: inout [UInt8]) {
        let table = Self.table
        var string = string
        string.withUTF8 { src in
            var i = 0
            while i < src.count {
                let byte = src[i]
                if byte < 0x80 {
                    out.append(byte &- 65 < 26 ? byte + 32 : byte)
                    i += 1
                    continue
                }
                // A String holds valid UTF-8, so the whole sequence is present.
                let width = byte < 0xE0 ? 2 : byte < 0xF0 ? 3 : 4
                let end = i + width
                var code = UInt32(byte) & (width == 2 ? 0x1F : width == 3 ? 0x0F : 0x07)
                for next in (i + 1)..<end { code = code << 6 | UInt32(src[next] & 0x3F) }
                if code < 0x2000 {
                    var packed = table[Int(code) - 0x80]
                    for _ in 0..<(packed & 0xFF) {
                        packed >>= 8
                        out.append(UInt8(packed & 0xFF))
                    }
                } else if !((0x200B...0x200F).contains(code) || code == 0x2060 || code == 0xFEFF) {
                    for at in i..<end { out.append(src[at]) }
                }
                i = end
            }
        }
    }

    static func fold(_ string: String) -> [UInt8] {
        var out: [UInt8] = []
        fold(string, into: &out)
        return out
    }

    /// Index of the next `byte` at or after `start`.
    @inline(__always)
    static func find(_ byte: UInt8, in buffer: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        guard start < buffer.count, let base = buffer.baseAddress,
              let hit = memchr(base + start, Int32(byte), buffer.count - start) else { return nil }
        return UnsafeRawPointer(hit) - UnsafeRawPointer(base)
    }

    static func isSpace(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }

    /// Collapses each run of white space, including no-break and other Unicode
    /// spaces, to one space and trims the ends.
    static func collapse(_ bytes: [UInt8]) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var gap = false
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            var width = isSpace(byte) ? 1 : 0
            if byte == 0xC2, i + 1 < bytes.count, bytes[i + 1] == 0xA0 { width = 2 }
            if byte == 0xE2 || byte == 0xE3, i + 2 < bytes.count {
                let a = bytes[i + 1], b = bytes[i + 2]
                if byte == 0xE2 && a == 0x80 && ((0x80...0x8A).contains(b) || b == 0xA8 || b == 0xA9 || b == 0xAF)
                    || byte == 0xE3 && a == 0x80 && b == 0x80 { width = 3 }
            }
            if width > 0 {
                gap = true
                i += width
                continue
            }
            if gap && !out.isEmpty { out.append(32) }
            gap = false
            out.append(byte)
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// A folded search term. Looks for its least common byte with memchr, which
/// skips through ordinary text many bytes at a time, then compares the rest.
struct Needle: Sendable {
    let text: String
    let bytes: [UInt8]
    private let pivot: Int

    init(_ term: String) { self.init(bytes: TextBytes.fold(term)) }

    /// Matches `text` as written, without folding.
    init(exactly text: String) { self.init(bytes: Array(text.utf8)) }

    private init(bytes: [UInt8]) {
        self.bytes = bytes
        text = String(decoding: bytes, as: UTF8.self)
        // Most to least frequent in folded English mail. Anything else is rarer.
        let common = Array(" etaoinsrhldcumfpgwybvk.,-0123456789xjqz".utf8)
        pivot = bytes.indices.max { a, b in
            (common.firstIndex(of: bytes[a]) ?? common.count) < (common.firstIndex(of: bytes[b]) ?? common.count)
        } ?? 0
    }

    func found(in buffer: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Bool {
        bytes.isEmpty || place(in: buffer, range) != nil
    }

    /// Where it first stands in `range`.
    func place(in buffer: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> Int? {
        guard !bytes.isEmpty, range.count >= bytes.count, let base = buffer.baseAddress else { return nil }
        return bytes.withUnsafeBufferPointer { term in
            let end = range.upperBound - (term.count - 1 - pivot)
            var at = range.lowerBound + pivot
            while at < end, let hit = memchr(base + at, Int32(term[pivot]), end - at) {
                let position = UnsafeRawPointer(hit) - UnsafeRawPointer(base)
                if memcmp(base + position - pivot, term.baseAddress!, term.count) == 0 { return position - pivot }
                at = position + 1
            }
            return nil
        }
    }
}
