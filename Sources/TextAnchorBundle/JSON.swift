/// A JSON value, read the way Go's `encoding/json` reads it, with the raw
/// bytes of every member kept, so that fields this package does not know can
/// be written back unchanged.
///
/// Go's rules that matter for bundles, and that `JSONSerialization` and
/// `JSONDecoder` do not all share:
/// - Each byte that does not start valid UTF-8, inside a string, becomes
///   U+FFFD.
/// - An escaped surrogate without its pair becomes U+FFFD.
/// - When a key repeats, the last value wins.
/// - An integer field takes only an integer literal: `1.0` and `1e0` fail.
/// - Nesting stops at 10,000 levels.
/// - Keys are compared byte by byte, not by canonical equivalence.
///
/// One difference remains: Go matches struct fields without regard to case,
/// so it reads `"Body"` as `body`. This reader rejects a key that matches a
/// known field only that way. Keeping it as an unknown field would let one
/// file say different things to Go and to this package. No writer of the
/// format produces such a key.
indirect enum JSONValue: Sendable, Equatable {
    case object([JSONMember])
    case array([JSONValue])
    case string(String)
    /// The literal, as written.
    case number(String)
    case bool(Bool)
    case null
    /// A value that the shape did not ask for. Its syntax was checked; only
    /// its bytes, in the member that holds it, are kept.
    case skipped

    /// The last value of `key` in an object.
    subscript(key: String) -> JSONValue? {
        guard case .object(let members) = self else { return nil }
        return members.last { $0.key.utf8.elementsEqual(key.utf8) }?.value
    }
}

/// The parts of a JSON document that a reader needs. The parser builds
/// values only for these; it checks the syntax of everything else and keeps
/// its bytes. This bounds the memory that a hostile file can take.
indirect enum JSONShape: Sendable {
    /// A string, number, bool or null. A container here is skipped.
    case scalar
    /// An object with these known members. Other members are skipped.
    case object([(String, JSONShape)])
    /// An array of at most `max` items.
    case array(JSONShape, max: Int)
}

struct JSONMember: Sendable, Equatable {
    var key: String
    var value: JSONValue
    /// The bytes of the value in the input. A slice shares the input's
    /// storage.
    var raw: ArraySlice<UInt8>
}

struct JSONError: Error, Equatable, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// The fields of an object that a type does not know, as raw JSON. A key
/// that repeats, byte for byte, is kept once, with its last value.
struct RawFields: Sendable, Equatable {
    var fields: [(key: String, raw: [UInt8])] = []

    init() {}

    init(_ members: [JSONMember], excluding known: Set<String>) {
        var seen: [[UInt8]: Int] = [:]
        for member in members where !known.contains(where: { $0.utf8.elementsEqual(member.key.utf8) }) {
            let key = Array(member.key.utf8)
            if let i = seen[key] {
                fields[i].raw = Array(member.raw)
            } else {
                seen[key] = fields.count
                fields.append((member.key, Array(member.raw)))
            }
        }
    }

    var isEmpty: Bool { fields.isEmpty }

    static func == (a: RawFields, b: RawFields) -> Bool {
        a.fields.count == b.fields.count && zip(a.fields, b.fields).allSatisfy { $0.key.utf8.elementsEqual($1.key.utf8) && $0.raw == $1.raw }
    }
}

/// Decodes UTF-8 as Go does: a byte that does not start a valid sequence
/// becomes U+FFFD, and decoding goes on at the next byte. Swift's own
/// decoder replaces a whole invalid sequence with one U+FFFD.
func decodeUTF8(_ b: [UInt8], _ from: Int, _ to: Int, into out: inout String.UnicodeScalarView) {
    var i = from
    while i < to {
        let c = b[i]
        if c < 0x80 { out.append(Unicode.Scalar(c)); i += 1; continue }
        var n = 0, value: UInt32 = 0, low: UInt8 = 0x80, high: UInt8 = 0xBF
        switch c {
        case 0xC2...0xDF: n = 1; value = UInt32(c & 0x1F)
        case 0xE0: n = 2; value = UInt32(c & 0x0F); low = 0xA0
        case 0xE1...0xEC, 0xEE...0xEF: n = 2; value = UInt32(c & 0x0F)
        case 0xED: n = 2; value = UInt32(c & 0x0F); high = 0x9F
        case 0xF0: n = 3; value = UInt32(c & 0x07); low = 0x90
        case 0xF1...0xF3: n = 3; value = UInt32(c & 0x07)
        case 0xF4: n = 3; value = UInt32(c & 0x07); high = 0x8F
        default: break
        }
        var valid = n > 0 && i + n < to
        if valid {
            for k in 1...n {
                let d = b[i + k]
                if d < (k == 1 ? low : 0x80) || d > (k == 1 ? high : 0xBF) { valid = false; break }
                value = value << 6 | UInt32(d & 0x3F)
            }
        }
        if valid, let scalar = Unicode.Scalar(value) {
            out.append(scalar)
            i += n + 1
        } else {
            out.append("\u{FFFD}")
            i += 1
        }
    }
}

struct JSONParser {
    /// Go's decoder allows 10,000 levels of nesting. Values that the shape
    /// does not ask for are checked without recursion, so this depth does
    /// not reach the stack.
    static let maxDepth = 10_000

    /// The most object members that one parse builds. Each costs a few
    /// hundred bytes, so a file of tiny members could otherwise take 30
    /// times its size in memory. The largest valid bundle needs about
    /// 150,000: 10,000 comments with 15 known fields. Go has no such limit.
    static let maxMembers = 300_000
    private var memberCount = 0

    private let bytes: [UInt8]
    private var p = 0

    static func parse(_ bytes: [UInt8], shape: JSONShape) throws(JSONError) -> JSONValue {
        var parser = JSONParser(bytes: bytes)
        parser.skipSpace()
        let value = try parser.value(depth: 0, shape: shape)
        parser.skipSpace()
        guard parser.p == bytes.count else { throw JSONError("invalid character after top-level value") }
        return value
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private mutating func skipSpace() {
        while p < bytes.count, bytes[p] == 0x20 || bytes[p] == 0x09 || bytes[p] == 0x0A || bytes[p] == 0x0D { p += 1 }
    }

    private static let eof = JSONError("unexpected end of JSON input")

    /// Reads a value. `depth` counts the containers around it.
    private mutating func value(depth: Int, shape: JSONShape?) throws(JSONError) -> JSONValue {
        guard p < bytes.count else { throw Self.eof }
        switch (bytes[p], shape) {
        case (UInt8(ascii: "{"), .object(let members)?):
            return try object(depth: depth, members: members)
        case (UInt8(ascii: "["), .array(let item, let max)?):
            return try array(depth: depth, item: item, max: max)
        case (UInt8(ascii: "\""), _?): return .string(try string())
        case (UInt8(ascii: "t"), _?): try literal("true"); return .bool(true)
        case (UInt8(ascii: "f"), _?): try literal("false"); return .bool(false)
        case (UInt8(ascii: "n"), _?): try literal("null"); return .null
        case (UInt8(ascii: "-"), _?), (UInt8(ascii: "0")...UInt8(ascii: "9"), _?): return .number(try number())
        default:
            try skip(depth: depth)
            return .skipped
        }
    }

    private mutating func literal(_ word: String) throws(JSONError) {
        let w = Array(word.utf8)
        guard p + w.count <= bytes.count, bytes[p..<(p + w.count)].elementsEqual(w) else { throw JSONError("invalid literal") }
        p += w.count
    }

    private mutating func object(depth: Int, members shape: [(String, JSONShape)]) throws(JSONError) -> JSONValue {
        guard depth < Self.maxDepth else { throw JSONError("exceeded max depth") }
        p += 1
        var members: [JSONMember] = []
        skipSpace()
        if p < bytes.count, bytes[p] == UInt8(ascii: "}") { p += 1; return .object(members) }
        while true {
            skipSpace()
            guard p < bytes.count, bytes[p] == UInt8(ascii: "\"") else { throw JSONError("invalid character looking for beginning of object key string") }
            let key = try string()
            skipSpace()
            guard p < bytes.count, bytes[p] == UInt8(ascii: ":") else { throw JSONError("invalid character after object key") }
            p += 1
            skipSpace()
            memberCount += 1
            guard memberCount <= Self.maxMembers else { throw JSONError("more than \(Self.maxMembers) fields; the limit is \(Self.maxMembers)") }
            let start = p
            let known = shape.first { $0.0.utf8.elementsEqual(key.utf8) }?.1
            if known == nil, let field = shape.first(where: { Self.foldsEqual(key, $0.0) })?.0 {
                throw JSONError("key \(quoted(key)) matches \(quoted(field)) only without regard to case")
            }
            let value = try value(depth: depth + 1, shape: known)
            members.append(JSONMember(key: key, value: value, raw: bytes[start..<p]))
            skipSpace()
            guard p < bytes.count else { throw Self.eof }
            if bytes[p] == UInt8(ascii: ",") { p += 1; continue }
            if bytes[p] == UInt8(ascii: "}") { p += 1; return .object(members) }
            throw JSONError("invalid character after object key:value pair")
        }
    }

    /// Whether `key` matches the ASCII field name `field` as Go matches
    /// struct fields: ASCII letters without regard to case, and the only
    /// other scalars that `ToUpper(ToLower(r))` maps into ASCII: U+0130 and
    /// U+0131 as `i`, U+017F as `s`, and U+212A as `k`. Go 1.26 matches
    /// only the last two; all four are rejected, whichever Go reads the file.
    static func foldsEqual(_ key: String, _ field: String) -> Bool {
        var a = key.unicodeScalars.makeIterator()
        var b = field.unicodeScalars.makeIterator()
        while true {
            switch (a.next(), b.next()) {
            case (nil, nil): return true
            case (let x?, let y?):
                let folded: Unicode.Scalar = switch x.value {
                case 0x130, 0x131: "i"
                case 0x17F: "s"
                case 0x212A: "k"
                case 0x41...0x5A: Unicode.Scalar(x.value + 0x20)!
                default: x
                }
                guard folded == y else { return false }
            default: return false
            }
        }
    }

    private mutating func array(depth: Int, item: JSONShape, max: Int) throws(JSONError) -> JSONValue {
        guard depth < Self.maxDepth else { throw JSONError("exceeded max depth") }
        p += 1
        var items: [JSONValue] = []
        skipSpace()
        if p < bytes.count, bytes[p] == UInt8(ascii: "]") { p += 1; return .array(items) }
        while true {
            guard items.count < max else { throw JSONError("more than \(max) items; the limit is \(max)") }
            skipSpace()
            items.append(try value(depth: depth + 1, shape: item))
            skipSpace()
            guard p < bytes.count else { throw Self.eof }
            if bytes[p] == UInt8(ascii: ",") { p += 1; continue }
            if bytes[p] == UInt8(ascii: "]") { p += 1; return .array(items) }
            throw JSONError("invalid character after array element")
        }
    }

    /// Checks the syntax of one value and moves past it, without building
    /// it. It keeps its own stack of open containers, so deep nesting does
    /// not recurse.
    private mutating func skip(depth: Int) throws(JSONError) {
        var open: [UInt8] = []
        while true {
            // At the start of a value.
            skipSpace()
            guard p < bytes.count else { throw Self.eof }
            let c = bytes[p]
            switch c {
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                guard depth + open.count < Self.maxDepth else { throw JSONError("exceeded max depth") }
                p += 1
                skipSpace()
                if p < bytes.count, bytes[p] == (c == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")) {
                    p += 1
                } else {
                    open.append(c)
                    if c == UInt8(ascii: "{") { try skipKey() }
                    continue
                }
            case UInt8(ascii: "\""): try skipString()
            case UInt8(ascii: "t"): try literal("true")
            case UInt8(ascii: "f"): try literal("false")
            case UInt8(ascii: "n"): try literal("null")
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): _ = try number()
            default: throw JSONError("invalid character looking for beginning of value")
            }
            // After a value: close containers until one takes another value.
            while let top = open.last {
                skipSpace()
                guard p < bytes.count else { throw Self.eof }
                let isObject = top == UInt8(ascii: "{")
                if bytes[p] == UInt8(ascii: ",") {
                    p += 1
                    if isObject { try skipKey() }
                    break
                }
                if bytes[p] == (isObject ? UInt8(ascii: "}") : UInt8(ascii: "]")) {
                    p += 1
                    open.removeLast()
                    continue
                }
                throw JSONError(isObject ? "invalid character after object key:value pair" : "invalid character after array element")
            }
            if open.isEmpty { return }
        }
    }

    private mutating func skipKey() throws(JSONError) {
        skipSpace()
        guard p < bytes.count, bytes[p] == UInt8(ascii: "\"") else { throw JSONError("invalid character looking for beginning of object key string") }
        try skipString()
        skipSpace()
        guard p < bytes.count, bytes[p] == UInt8(ascii: ":") else { throw JSONError("invalid character after object key") }
        p += 1
    }

    private mutating func skipString() throws(JSONError) {
        p += 1
        while true {
            guard p < bytes.count else { throw Self.eof }
            let c = bytes[p]
            p += 1
            if c == UInt8(ascii: "\"") { return }
            if c < 0x20 { throw JSONError("invalid character in string literal") }
            guard c == UInt8(ascii: "\\") else { continue }
            guard p < bytes.count else { throw Self.eof }
            let e = bytes[p]
            p += 1
            switch e {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"), UInt8(ascii: "f"),
                 UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"): break
            case UInt8(ascii: "u"): _ = try hex4()
            default: throw JSONError("invalid character in string escape code")
            }
        }
    }

    private mutating func number() throws(JSONError) -> String {
        let start = p
        func digits(_ p: inout Int, _ bytes: [UInt8]) -> Int {
            let s = p
            while p < bytes.count, bytes[p] >= UInt8(ascii: "0"), bytes[p] <= UInt8(ascii: "9") { p += 1 }
            return p - s
        }
        if bytes[p] == UInt8(ascii: "-") { p += 1 }
        guard p < bytes.count else { throw JSONError("invalid number") }
        if bytes[p] == UInt8(ascii: "0") {
            p += 1
        } else if digits(&p, bytes) == 0 {
            throw JSONError("invalid number")
        }
        if p < bytes.count, bytes[p] == UInt8(ascii: ".") {
            p += 1
            guard digits(&p, bytes) > 0 else { throw JSONError("invalid number") }
        }
        if p < bytes.count, bytes[p] == UInt8(ascii: "e") || bytes[p] == UInt8(ascii: "E") {
            p += 1
            if p < bytes.count, bytes[p] == UInt8(ascii: "+") || bytes[p] == UInt8(ascii: "-") { p += 1 }
            guard digits(&p, bytes) > 0 else { throw JSONError("invalid number") }
        }
        return String(decoding: bytes[start..<p], as: UTF8.self)
    }

    private mutating func hex4() throws(JSONError) -> UInt32 {
        guard p + 4 <= bytes.count else { throw JSONError("invalid escape") }
        var v: UInt32 = 0
        for _ in 0..<4 {
            let c = bytes[p]
            let d: UInt8
            switch c {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): d = c - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): d = c - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): d = c - UInt8(ascii: "A") + 10
            default: throw JSONError("invalid character in \\u hexadecimal character escape")
            }
            v = v << 4 | UInt32(d)
            p += 1
        }
        return v
    }

    private mutating func string() throws(JSONError) -> String {
        p += 1
        var out = String.UnicodeScalarView()
        var run = p
        func flush(_ out: inout String.UnicodeScalarView, _ bytes: [UInt8], _ from: Int, _ to: Int) {
            decodeUTF8(bytes, from, to, into: &out)
        }
        while true {
            guard p < bytes.count else { throw JSONError("unexpected end of JSON input") }
            let c = bytes[p]
            if c == UInt8(ascii: "\"") {
                flush(&out, bytes, run, p)
                p += 1
                return String(out)
            }
            if c < 0x20 { throw JSONError("invalid character in string literal") }
            guard c == UInt8(ascii: "\\") else { p += 1; continue }
            flush(&out, bytes, run, p)
            p += 1
            guard p < bytes.count else { throw JSONError("unexpected end of JSON input") }
            let e = bytes[p]
            p += 1
            switch e {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(Unicode.Scalar(e))
            case UInt8(ascii: "b"): out.append("\u{08}")
            case UInt8(ascii: "f"): out.append("\u{0C}")
            case UInt8(ascii: "n"): out.append("\n")
            case UInt8(ascii: "r"): out.append("\r")
            case UInt8(ascii: "t"): out.append("\t")
            case UInt8(ascii: "u"):
                let first = try hex4()
                if (0xD800..<0xDC00).contains(first) {
                    // A high surrogate needs a low one right after it. If the
                    // next escape is not one, it is read on its own.
                    let save = p
                    if p + 6 <= bytes.count, bytes[p] == UInt8(ascii: "\\"), bytes[p + 1] == UInt8(ascii: "u") {
                        p += 2
                        let second = try hex4()
                        if (0xDC00..<0xE000).contains(second) {
                            out.append(Unicode.Scalar(0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00))!)
                            run = p
                            continue
                        }
                    }
                    p = save
                    out.append("\u{FFFD}")
                } else if let scalar = Unicode.Scalar(first) {
                    out.append(scalar)
                } else {
                    out.append("\u{FFFD}")
                }
            default:
                throw JSONError("invalid character in string escape code")
            }
            run = p
        }
    }
}

/// Writes JSON with two-space indents, as Go's `MarshalIndent` does.
struct JSONWriter {
    private(set) var bytes: [UInt8] = []
    private var depth = 0

    mutating func raw(_ data: [UInt8]) { bytes.append(contentsOf: data) }

    mutating func string(_ s: String) {
        bytes.append(UInt8(ascii: "\""))
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": raw(Array("\\\"".utf8))
            case "\\": raw(Array("\\\\".utf8))
            case "\n": raw(Array("\\n".utf8))
            case "\r": raw(Array("\\r".utf8))
            case "\t": raw(Array("\\t".utf8))
            // Go escapes these three for HTML, and the line separators for
            // JavaScript, so known fields match Go's output byte for byte.
            // Unknown fields are written as they were read.
            case "<", ">", "&", "\u{2028}", "\u{2029}":
                raw(Array(hexEscape(scalar.value).utf8))
            default:
                if scalar.value < 0x20 {
                    raw(Array(hexEscape(scalar.value).utf8))
                } else {
                    bytes.append(contentsOf: Array(String(scalar).utf8))
                }
            }
        }
        bytes.append(UInt8(ascii: "\""))
    }

    private func hexEscape(_ v: UInt32) -> String {
        let hex = String(v, radix: 16)
        return "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
    }

    mutating func newline() {
        bytes.append(0x0A)
        bytes.append(contentsOf: [UInt8](repeating: 0x20, count: depth * 2))
    }

    /// Writes an object; `body` adds its members with `member`.
    mutating func object(_ body: (inout ObjectWriter) -> Void) {
        bytes.append(UInt8(ascii: "{"))
        depth += 1
        var writer = ObjectWriter(json: self)
        body(&writer)
        self = writer.json
        depth -= 1
        if writer.count > 0 { newline() }
        bytes.append(UInt8(ascii: "}"))
    }

    mutating func array<T>(_ items: [T], _ write: (inout JSONWriter, T) -> Void) {
        bytes.append(UInt8(ascii: "["))
        guard !items.isEmpty else { bytes.append(UInt8(ascii: "]")); return }
        depth += 1
        for (i, item) in items.enumerated() {
            if i > 0 { bytes.append(UInt8(ascii: ",")) }
            newline()
            write(&self, item)
        }
        depth -= 1
        newline()
        bytes.append(UInt8(ascii: "]"))
    }

    struct ObjectWriter {
        var json: JSONWriter
        var count = 0

        mutating func member(_ key: String, _ write: (inout JSONWriter) -> Void) {
            if count > 0 { json.bytes.append(UInt8(ascii: ",")) }
            json.newline()
            json.string(key)
            json.raw(Array(": ".utf8))
            write(&json)
            count += 1
        }
    }
}
