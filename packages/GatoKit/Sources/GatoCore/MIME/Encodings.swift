import CoreFoundation
import Foundation

enum Bytes {
    /// Splits on LF, stripping a trailing CR. Works on any slice without copying the lines.
    static func lines(_ bytes: ArraySlice<UInt8>) -> [ArraySlice<UInt8>] {
        var result: [ArraySlice<UInt8>] = []
        var start = bytes.startIndex
        var i = bytes.startIndex
        while i < bytes.endIndex {
            if bytes[i] == 0x0A {
                var end = i
                if end > start, bytes[end - 1] == 0x0D { end -= 1 }
                result.append(bytes[start..<end])
                start = i + 1
            }
            i += 1
        }
        if start < bytes.endIndex {
            var end = bytes.endIndex
            if end > start, bytes[end - 1] == 0x0D { end -= 1 }
            result.append(bytes[start..<end])
        }
        return result
    }

    /// Header bytes: UTF-8 when valid (RFC 6532), else Latin-1.
    static func string(_ bytes: ArraySlice<UInt8>) -> String {
        String(validating: bytes, as: UTF8.self) ?? String(data: Data(bytes), encoding: .isoLatin1) ?? ""
    }

    /// Index of the blank line that ends a header block, and where the body starts.
    static func headerBodySplit(_ bytes: ArraySlice<UInt8>) -> (headerEnd: Int, bodyStart: Int) {
        var i = bytes.startIndex
        // A part that starts with a blank line has no headers.
        if bytes.starts(with: [0x0D, 0x0A]) { return (i, i + 2) }
        if bytes.first == 0x0A { return (i, i + 1) }
        while i < bytes.endIndex {
            if bytes[i] == 0x0A {
                let next = i + 1
                if next < bytes.endIndex, bytes[next] == 0x0A { return (i + 1, next + 1) }
                if next + 1 < bytes.endIndex, bytes[next] == 0x0D, bytes[next + 1] == 0x0A { return (i + 1, next + 2) }
            }
            i += 1
        }
        return (bytes.endIndex, bytes.endIndex)
    }
}

public enum Charsets {
    /// Decodes bytes in an IANA charset. Unknown or failing charsets fall back to
    /// UTF-8 and then Windows-1252 (a superset of Latin-1 that mail clients mislabel as such).
    public static func decode(_ bytes: [UInt8], charset: String?) -> String {
        let data = Data(bytes)
        let name = (charset ?? "utf-8").trimmingCharacters(in: CharacterSet(charactersIn: "\" ")).lowercased()
        if name == "utf-8" || name == "utf8" || name == "us-ascii" || name == "ascii" {
            if let s = String(validating: bytes, as: UTF8.self) { return s }
            return String(data: data, encoding: .windowsCP1252) ?? String(decoding: bytes, as: UTF8.self)
        }
        let alias = ["latin1": "iso-8859-1", "iso8859-1": "iso-8859-1", "ks_c_5601-1987": "euc-kr",
                     "gb2312": "gbk", "x-gbk": "gbk", "cp1252": "windows-1252"][name] ?? name
        let cf = CFStringConvertIANACharSetNameToEncoding(alias as CFString)
        if cf != kCFStringEncodingInvalidId {
            let ns = CFStringConvertEncodingToNSStringEncoding(cf)
            if let s = String(data: data, encoding: String.Encoding(rawValue: ns)) { return s }
        }
        if let s = String(validating: bytes, as: UTF8.self) { return s }
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: bytes, as: UTF8.self)
    }
}

public enum TransferEncoding {
    private static let base64Table: [UInt8] = {
        var t = [UInt8](repeating: 0xFF, count: 256)
        for (i, c) in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8.enumerated() {
            t[Int(c)] = UInt8(i)
        }
        // Tolerate base64url too.
        t[Int(UInt8(ascii: "-"))] = 62
        t[Int(UInt8(ascii: "_"))] = 63
        return t
    }()

    /// Lenient base64: skips whitespace and junk, stops at padding.
    public static func decodeBase64<C: Collection>(_ input: C) -> [UInt8]? where C.Element == UInt8 {
        var out: [UInt8] = []
        out.reserveCapacity(input.count * 3 / 4)
        var acc: UInt32 = 0
        var bits = 0
        for c in input {
            if c == UInt8(ascii: "=") { break }
            let v = base64Table[Int(c)]
            if v == 0xFF { continue }
            acc = (acc << 6) | UInt32(v)
            bits += 6
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((acc >> UInt32(bits)) & 0xFF))
            }
        }
        return out
    }

    public static func decodeQuotedPrintable<C: Collection>(_ input: C, headerMode: Bool = false) -> [UInt8] where C.Element == UInt8 {
        let bytes = Array(input)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        func hex(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: c - 0x30
            case 0x41...0x46: c - 0x41 + 10
            case 0x61...0x66: c - 0x61 + 10
            default: nil
            }
        }
        while i < bytes.count {
            let c = bytes[i]
            if c == UInt8(ascii: "=") {
                // Soft line break: "=\r\n" or "=\n" (possibly with trailing whitespace before it).
                var j = i + 1
                while j < bytes.count, bytes[j] == 0x20 || bytes[j] == 0x09 { j += 1 }
                if j < bytes.count, bytes[j] == 0x0D, j + 1 < bytes.count, bytes[j + 1] == 0x0A { i = j + 2; continue }
                if j < bytes.count, bytes[j] == 0x0A { i = j + 1; continue }
                if j >= bytes.count { i = j; continue }
                if i + 2 < bytes.count, let h = hex(bytes[i + 1]), let l = hex(bytes[i + 2]) {
                    out.append(h << 4 | l)
                    i += 3
                    continue
                }
                out.append(c)
                i += 1
            } else if headerMode, c == UInt8(ascii: "_") {
                out.append(0x20)
                i += 1
            } else {
                out.append(c)
                i += 1
            }
        }
        return out
    }

    public static func decode(_ body: ArraySlice<UInt8>, encoding: String?) -> [UInt8] {
        switch encoding?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64": decodeBase64(body) ?? []
        case "quoted-printable": decodeQuotedPrintable(body)
        default: Array(body)
        }
    }
}
