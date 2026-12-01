import Foundation
import TextAnchor

/// Why a bundle could not be read, written or changed.
///
/// The message can quote text from the bundle, such as an entry name or an
/// id. That text is untrusted: escape it before you show it.
public struct BundleError: Error, Equatable, CustomStringConvertible, Sendable {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// A review bundle: one Markdown document and the comments made on it.
///
/// The format is version 1 of textanchor's review bundle format,
/// `docs/bundle-format.md` in the Go repository. A bundle comes from other
/// people, so reading validates everything and applies the format's
/// reference limits.
public struct ReviewBundle: Sendable, Equatable {
    public static let format = "textanchor-review"
    /// The highest version this package reads, and the version it writes.
    public static let version = 1
    /// The recommended file extension.
    public static let fileExtension = "mdreview"
    public static let mediaType = "application/vnd.textanchor.review+zip"

    static let manifestName = "manifest.json"
    static let documentName = "document.md"
    static let commentsName = "comments.json"

    // The reference limits. Text limits count UTF-8 bytes.
    public static let maxEntries = 1000
    public static let maxDocument = 16 << 20
    public static let maxCommentsFile = 16 << 20
    public static let maxManifest = 64 << 10
    public static let maxComments = 10000
    public static let maxBody = 64 << 10
    public static let maxAuthor = 1 << 10
    public static let maxID = 64
    /// The limit of an anchor's quote. Fuzzy matching costs grow with it.
    public static let maxQuote = 16 << 10
    /// The limit of each of an anchor's other text fields.
    public static let maxContext = 4 << 10
    /// The limit of the compressed size of all entries this package does not
    /// know. They are kept in memory to be copied on write.
    public static let maxOtherEntries = 64 << 20
    /// The largest file that `init(contentsOf:)` reads.
    public static let maxFile = maxDocument + maxCommentsFile + maxManifest + maxOtherEntries

    /// The Markdown source, with LF line endings and no byte order mark.
    public var document: String
    /// Comments, replies and tombstones, in the order they were created.
    public var comments: [ReviewComment]

    var manifestExtra = RawFields()
    var fileExtra = RawFields()
    var others: [RawZipEntry] = []

    /// A bundle of `document` with no comments.
    public init(document: String) {
        self.document = Self.normalize(document)
        comments = []
    }

    /// Removes a leading byte order mark and turns CRLF line endings into
    /// LF, as the format requires. It works on the bytes, as the Go package
    /// does.
    public static func normalize(_ document: String) -> String {
        var bytes = Array(document.utf8)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        guard bytes.contains(0x0D) else { return String(decoding: bytes, as: UTF8.self) }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x0D, i + 1 < bytes.count, bytes[i + 1] == 0x0A {
                i += 1
                continue
            }
            out.append(bytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: Reading

    /// Reads the bundle at `url`. A file larger than `maxFile` is refused
    /// before it is read.
    public init(contentsOf url: URL) throws {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= Self.maxFile else { throw BundleError("\(url.lastPathComponent): file is larger than \(Self.maxFile) bytes") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maxFile + 1) ?? Data()
        guard data.count <= Self.maxFile else { throw BundleError("\(url.lastPathComponent): file is larger than \(Self.maxFile) bytes") }
        do {
            try self.init(data: data)
        } catch {
            throw BundleError("\(url.lastPathComponent): \(error.description)")
        }
    }

    /// Reads a bundle from the bytes of its file.
    public init(data: Data) throws(BundleError) {
        guard data.count <= Self.maxFile else { throw BundleError("file is larger than \(Self.maxFile) bytes") }
        let zip: ZipReader
        do {
            zip = try ZipReader(Array(data), maxEntries: Self.maxEntries)
        } catch {
            throw BundleError(error.description)
        }
        var known: [String: ZipEntry] = [:]
        var seen: [[UInt8]: String] = [:]
        var others: [RawZipEntry] = []
        var otherSize = 0
        for entry in zip.entries {
            let key = Self.comparisonKey(entry.nameBytes)
            if let previous = seen[key] {
                throw BundleError("entries \(quoted(previous)) and \(quoted(entry.name)) have the same name")
            }
            seen[key] = entry.name
            if entry.isEncrypted { throw BundleError("entry \(quoted(entry.name)) is encrypted") }
            guard entry.method == ZipEntry.store || entry.method == ZipEntry.deflate else {
                throw BundleError("entry \(quoted(entry.name)) uses unsupported compression method \(entry.method)")
            }
            let name = entry.nameBytes
            if name.elementsEqual(Self.manifestName.utf8) || name.elementsEqual(Self.documentName.utf8) || name.elementsEqual(Self.commentsName.utf8) {
                known[entry.name] = entry
                continue
            }
            // Kept compressed; the writer cannot describe a size that needs
            // ZIP64, and no bundle needs one.
            guard entry.uncompressedSize < 0xFFFF_FFFF else { throw BundleError("entry \(quoted(entry.name)) is too large") }
            otherSize += entry.compressedSize
            guard otherSize <= Self.maxOtherEntries else {
                throw BundleError("\(entry.name) is larger than \(Self.maxOtherEntries) bytes (limit for unknown entries)")
            }
            do {
                others.append(RawZipEntry(entry: entry, data: try zip.rawData(entry)))
            } catch {
                throw BundleError(error.description)
            }
        }
        for name in [Self.manifestName, Self.documentName, Self.commentsName] where known[name] == nil {
            throw BundleError("missing \(name)")
        }
        func read(_ name: String, limit: Int) throws(BundleError) -> [UInt8] {
            do {
                return try zip.contents(known[name]!, limit: limit)
            } catch {
                throw BundleError(error.description)
            }
        }

        let manifest = try read(Self.manifestName, limit: Self.maxManifest)
        manifestExtra = try Self.parseManifest(manifest)

        let document = try read(Self.documentName, limit: Self.maxDocument)
        guard Self.isValidUTF8(document) else { throw BundleError("\(Self.documentName) is not valid UTF-8") }
        self.document = Self.normalize(String(decoding: document, as: UTF8.self))

        let file = try read(Self.commentsName, limit: Self.maxCommentsFile)
        do {
            (comments, fileExtra) = try Self.parseComments(file)
            self.others = others
            try validate()
        } catch {
            throw BundleError("\(Self.commentsName): \(error.description)")
        }
    }

    /// The name that two entries must not share: as Go's reader compares
    /// them, after turning backslashes into slashes, cleaning the path and
    /// lowering the case. Go lowers with simple case mapping, per scalar,
    /// and turns each byte that is not UTF-8 into U+FFFD. The key is bytes,
    /// so that names that differ only in Unicode normalization stay apart,
    /// as they do in Go.
    static func comparisonKey(_ name: [UInt8]) -> [UInt8] {
        let path = cleanPath([UInt8(ascii: "/")] + name.map { $0 == UInt8(ascii: "\\") ? UInt8(ascii: "/") : $0 })
        var scalars = String.UnicodeScalarView()
        decodeUTF8(path, 0, path.count, into: &scalars)
        var key: [UInt8] = []
        key.reserveCapacity(path.count)
        for scalar in scalars {
            // The first scalar of the full mapping is the simple mapping for
            // every scalar whose full mapping is longer.
            let lower = scalar.properties.lowercaseMapping.unicodeScalars.first ?? scalar
            key.append(contentsOf: String(lower).utf8)
        }
        return key
    }

    /// Go's `path.Clean` for a rooted path, on bytes.
    static func cleanPath(_ path: [UInt8]) -> [UInt8] {
        var parts: [ArraySlice<UInt8>] = []
        for part in path.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true) {
            if part.elementsEqual([UInt8(ascii: ".")]) { continue }
            if part.elementsEqual([UInt8(ascii: "."), UInt8(ascii: ".")]) {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(part)
        }
        return [UInt8(ascii: "/")] + Array(parts.joined(separator: [UInt8(ascii: "/")]))
    }

    static func isValidUTF8(_ bytes: [UInt8]) -> Bool {
        !transcode(bytes.makeIterator(), from: UTF8.self, to: UTF32.self, stoppingOnError: true, into: { _ in })
    }

    private static func parseManifest(_ data: [UInt8]) throws(BundleError) -> RawFields {
        let json: JSONValue
        do { json = try JSONParser.parse(data, shape: .object([("format", .scalar), ("version", .scalar)])) } catch { throw BundleError("\(manifestName): \(error.description)") }
        guard case .object(let members) = json else {
            if json == .null { throw BundleError("\(manifestName): format is \"\", want \(quoted(format))") }
            throw BundleError("\(manifestName): not an object")
        }
        var formatValue = ""
        switch json["format"] {
        case nil, .null?: break
        case .string(let s)?: formatValue = s
        default: throw BundleError("\(manifestName): cannot unmarshal format into a string")
        }
        var versionValue = 0
        switch json["version"] {
        case nil, .null?: break
        case .number(let literal)?:
            guard let v = Int(literal) else { throw BundleError("\(manifestName): cannot unmarshal number \(literal) into an int") }
            versionValue = v
        default: throw BundleError("\(manifestName): cannot unmarshal version into an int")
        }
        guard formatValue == format else { throw BundleError("\(manifestName): format is \(quoted(formatValue)), want \(quoted(format))") }
        guard versionValue >= 1 else { throw BundleError("\(manifestName): invalid version \(versionValue)") }
        guard versionValue <= version else {
            throw BundleError("bundle uses format version \(versionValue); this tool supports up to \(version)")
        }
        return RawFields(members, excluding: ["format", "version"])
    }

    private static func parseComments(_ data: [UInt8]) throws(BundleError) -> ([ReviewComment], RawFields) {
        let json: JSONValue
        do { json = try JSONParser.parse(data, shape: .object([("comments", .array(ReviewComment.shape, max: maxComments))])) } catch { throw BundleError(error.description) }
        guard case .object(let members) = json else {
            if json == .null { throw BundleError("missing \"comments\"") }
            throw BundleError("not an object")
        }
        guard let list = json["comments"] else { throw BundleError("missing \"comments\"") }
        var comments: [ReviewComment?] = []
        switch list {
        case .null: break
        case .array(let items):
            guard items.count <= maxComments else { throw BundleError("\(items.count) comments; the limit is \(maxComments)") }
            for item in items {
                comments.append(item == .null ? nil : try ReviewComment(json: item))
            }
        default: throw BundleError("\"comments\" is not an array")
        }
        if let i = comments.firstIndex(where: { $0 == nil }) { throw BundleError("comment \(i) is null") }
        return (comments.map { $0! }, RawFields(members, excluding: ["comments"]))
    }

    // MARK: Validation

    /// Checks the comments against the format's rules and limits, as the Go
    /// package does before it writes. A bundle that fails would be refused by
    /// other tools.
    public func validate() throws(BundleError) {
        guard comments.count <= Self.maxComments else { throw BundleError("\(comments.count) comments; the limit is \(Self.maxComments)") }
        var byID: [String: ReviewComment] = [:]
        byID.reserveCapacity(comments.count)
        for (i, c) in comments.enumerated() {
            guard Self.isValidID(c.id) else { throw BundleError("comment \(i): invalid id \(quoted(c.id))") }
            guard byID[c.id] == nil else { throw BundleError("duplicate id \(quoted(c.id))") }
            byID[c.id] = c
        }
        for c in comments {
            do {
                try Self.validate(c, byID)
            } catch {
                throw BundleError("comment \(c.id): \(error.description)")
            }
        }
    }

    private static func validate(_ c: ReviewComment, _ byID: [String: ReviewComment]) throws(BundleError) {
        if c.author.isEmpty { throw BundleError("missing author") }
        if c.author.utf8.count > maxAuthor { throw BundleError("author is too long") }
        if c.created == .goZero { throw BundleError("missing created") }
        for (name, time) in [("created", c.created), ("updated", c.updated)] {
            if let time, time < ReviewTime.earliest || time > ReviewTime.latest {
                throw BundleError("\(name) \(quoted(time.rfc3339)) is outside the years 0 to 9999")
            }
        }
        if c.body.utf8.count > maxBody { throw BundleError("body is larger than \(maxBody) bytes") }
        guard let parent = c.parent else {
            guard let anchor = c.anchor else {
                if c.isDeleted { return }
                throw BundleError("comment has no anchor")
            }
            try validate(anchor)
            return
        }
        if c.anchor != nil { throw BundleError("reply has an anchor") }
        if c.isResolved { throw BundleError("reply is marked resolved") }
        // An id is ASCII, so a parent that is not a valid id cannot match
        // one byte for byte. String lookup alone would match canonically
        // equivalent text, such as U+212A KELVIN SIGN for "K".
        guard Self.isValidID(parent), let p = byID[parent] else { throw BundleError("parent \(quoted(parent)) does not exist") }
        if p.parent != nil { throw BundleError("parent \(quoted(parent)) is itself a reply") }
    }

    static func validate(_ a: Anchor) throws(BundleError) {
        if a.quote.isEmpty { throw BundleError("anchor has an empty quote") }
        if a.quote.utf8.count > maxQuote { throw BundleError("anchor quote is larger than \(maxQuote) bytes") }
        for (name, value) in [("prefix", a.prefix), ("suffix", a.suffix), ("containing_sentence", a.containingSentence), ("heading_context", a.headingContext)]
        where value.utf8.count > maxContext {
            throw BundleError("anchor \(name) is larger than \(maxContext) bytes")
        }
    }

    /// Whether `id` is 1 to 64 characters from `A-Z a-z 0-9 - _`.
    public static func isValidID(_ id: String) -> Bool {
        let bytes = id.utf8
        guard !bytes.isEmpty, bytes.count <= maxID else { return false }
        return bytes.allSatisfy { c in
            (c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A) || (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x5F
        }
    }

    // MARK: Writing

    /// The bundle as the bytes of a zip file. It fails when the bundle does
    /// not pass `validate()`.
    public func data(modified: ReviewTime = .now()) throws(BundleError) -> Data {
        try validate()
        let (time, date) = ZipWriter.dosTime(secondsSince1970: modified.seconds)
        var zip = ZipWriter(time: time, date: date)

        var manifest = JSONWriter()
        manifest.object { o in
            for field in manifestExtra.fields { o.member(field.key) { $0.raw(field.raw) } }
            o.member("format") { $0.string(Self.format) }
            o.member("version") { $0.raw(Array(String(Self.version).utf8)) }
        }
        zip.add(name: Self.manifestName, data: manifest.bytes + [0x0A])
        zip.add(name: Self.documentName, data: Array(Self.normalize(document).utf8))

        var file = JSONWriter()
        file.object { o in
            for field in fileExtra.fields { o.member(field.key) { $0.raw(field.raw) } }
            o.member("comments") { json in
                json.array(comments) { json, comment in comment.write(to: &json) }
            }
        }
        zip.add(name: Self.commentsName, data: file.bytes + [0x0A])
        for entry in others { zip.add(raw: entry) }
        return Data(zip.finish())
    }

    /// Writes the bundle to `url` atomically: to a temporary file next to the
    /// target, then renamed over it. A symbolic link is followed, so the link
    /// stays, and the target's permissions are kept.
    public func write(to url: URL) throws {
        let data = try data()
        let target = url.resolvingSymlinksInPath()
        let manager = FileManager.default
        let mode = (try? manager.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.int16Value ?? 0o644
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        // The temporary file is ours to write until it is complete; it gets
        // the target's mode, which may be read-only, just before the rename.
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        func posixError(_ path: String) -> Error {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            return CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path, NSUnderlyingErrorKey: POSIXError(code)])
        }
        do {
            do {
                let handle = try FileHandle(forWritingTo: temporary)
                defer { try? handle.close() }
                try handle.write(contentsOf: data)
                try handle.synchronize()
            }
            guard chmod(temporary.path, mode_t(mode)) == 0 else { throw posixError(temporary.path) }
            guard rename(temporary.path, target.path) == 0 else { throw posixError(target.path) }
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }
}
