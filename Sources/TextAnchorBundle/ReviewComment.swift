import TextAnchor

/// A comment that starts a thread, or a reply to one.
public struct ReviewComment: Sendable, Equatable, Identifiable {
    public var id: String
    /// The id of the thread's first comment, or nil for a comment that
    /// starts a thread.
    public var parent: String?
    /// A display name. Nothing verifies it.
    public var author: String
    public var created: ReviewTime
    /// When `body`, `isResolved` or `isDeleted` last changed, or nil if never.
    public var updated: ReviewTime?
    public var body: String
    /// Whether the thread is closed. Only a comment that starts a thread can
    /// be resolved.
    public var isResolved = false
    /// Whether this is a tombstone: a deleted comment, kept so that a merge
    /// does not bring it back.
    public var isDeleted = false
    /// Where the comment points. Nil for replies, and may be nil for
    /// tombstones.
    public var anchor: Anchor?

    /// Fields that this package does not know, kept to be written back.
    var extra = RawFields()

    public init(id: String, parent: String? = nil, author: String, created: ReviewTime, updated: ReviewTime? = nil,
                body: String, isResolved: Bool = false, isDeleted: Bool = false, anchor: Anchor? = nil) {
        self.id = id
        self.parent = parent
        self.author = author
        self.created = created
        self.updated = updated
        self.body = body
        self.isResolved = isResolved
        self.isDeleted = isDeleted
        self.anchor = anchor
    }

    public var isReply: Bool { parent != nil }

    /// `updated`, or `created` if the comment never changed.
    public var lastChange: ReviewTime { updated ?? created }

    /// Changes the body and records the change.
    public mutating func setBody(_ body: String) {
        self.body = body
        touch()
    }

    /// Opens or closes the thread and records the change.
    public mutating func setResolved(_ resolved: Bool) {
        isResolved = resolved
        touch()
    }

    mutating func touch() { updated = .change(after: lastChange) }

    static let knownFields: Set<String> = ["id", "parent", "author", "created", "updated", "body", "resolved", "deleted", "anchor"]

    /// The parts of a comment that the reader builds.
    static let shape = JSONShape.object(
        ["id", "parent", "author", "created", "updated", "body", "resolved", "deleted"].map { ($0, .scalar) }
            + [("anchor", .object(["quote", "prefix", "suffix", "containing_sentence", "heading_context", "paragraph_index"].map { ($0, .scalar) }))])
}

// MARK: Wire form

extension ReviewComment {
    /// Reads a comment as Go's `encoding/json` would: a missing field, or
    /// `null`, leaves its zero value, and a field of the wrong type fails.
    init(json: JSONValue) throws(BundleError) {
        guard case .object(let members) = json else { throw BundleError("comment is not an object") }
        func string(_ key: String) throws(BundleError) -> String {
            switch json[key] {
            case nil, .null?: return ""
            case .string(let s)?: return s
            default: throw BundleError("cannot unmarshal \(key) into a string")
            }
        }
        func bool(_ key: String) throws(BundleError) -> Bool {
            switch json[key] {
            case nil, .null?: return false
            case .bool(let b)?: return b
            default: throw BundleError("cannot unmarshal \(key) into a bool")
            }
        }
        func time(_ key: String) throws(BundleError) -> ReviewTime? {
            switch json[key] {
            case nil, .null?: return nil
            case .string(let s)?:
                guard let t = ReviewTime(rfc3339: s) else { throw BundleError("parsing time \(quoted(s)) as RFC 3339") }
                return t == .goZero ? nil : t
            default: throw BundleError("cannot unmarshal \(key) into a time")
            }
        }
        let parent = try string("parent")
        self.init(id: try string("id"), parent: parent.isEmpty ? nil : parent, author: try string("author"),
                  created: try time("created") ?? .goZero, updated: try time("updated"), body: try string("body"),
                  isResolved: try bool("resolved"), isDeleted: try bool("deleted"), anchor: try Self.anchor(json["anchor"]))
        extra = RawFields(members, excluding: Self.knownFields)
    }

    /// The format's wire form of an anchor. Unlike `Anchor`'s own JSON, a
    /// missing `paragraph_index` means unknown (-1), and 0 is a real index.
    static func anchor(_ json: JSONValue?) throws(BundleError) -> Anchor? {
        guard let json, json != .null else { return nil }
        guard case .object = json else { throw BundleError("anchor is not an object") }
        func string(_ key: String) throws(BundleError) -> String {
            switch json[key] {
            case nil, .null?: return ""
            case .string(let s)?: return s
            default: throw BundleError("cannot unmarshal anchor \(key) into a string")
            }
        }
        var index = -1
        switch json["paragraph_index"] {
        case nil, .null?: break
        case .number(let literal)?:
            // Go reads only an integer literal into an int.
            guard let value = Int(literal) else { throw BundleError("cannot unmarshal number \(literal) into an int") }
            index = max(value, -1)
        default: throw BundleError("cannot unmarshal paragraph_index into an int")
        }
        return Anchor(quote: try string("quote"), prefix: try string("prefix"), suffix: try string("suffix"),
                      containingSentence: try string("containing_sentence"), headingContext: try string("heading_context"),
                      paragraphIndex: index)
    }

    func write(to json: inout JSONWriter) {
        json.object { o in
            o.member("id") { $0.string(id) }
            if let parent { o.member("parent") { $0.string(parent) } }
            o.member("author") { $0.string(author) }
            o.member("created") { $0.string(created.rfc3339) }
            if let updated { o.member("updated") { $0.string(updated.rfc3339) } }
            o.member("body") { $0.string(body) }
            if isResolved { o.member("resolved") { $0.raw(Array("true".utf8)) } }
            if isDeleted { o.member("deleted") { $0.raw(Array("true".utf8)) } }
            if let anchor {
                o.member("anchor") { json in
                    json.object { a in
                        a.member("quote") { $0.string(anchor.quote) }
                        if !anchor.prefix.isEmpty { a.member("prefix") { $0.string(anchor.prefix) } }
                        if !anchor.suffix.isEmpty { a.member("suffix") { $0.string(anchor.suffix) } }
                        if !anchor.containingSentence.isEmpty { a.member("containing_sentence") { $0.string(anchor.containingSentence) } }
                        if !anchor.headingContext.isEmpty { a.member("heading_context") { $0.string(anchor.headingContext) } }
                        if anchor.paragraphIndex >= 0 { a.member("paragraph_index") { $0.raw(Array(String(anchor.paragraphIndex).utf8)) } }
                    }
                }
            }
            for field in extra.fields { o.member(field.key) { $0.raw(field.raw) } }
        }
    }
}
