import TextAnchor

/// What happened to one comment's anchor when the document changed.
public struct Relocation: Sendable {
    public var commentID: String
    /// Where the anchor resolved in the new document, or nil when it was not
    /// checked, because the work for one change reached
    /// `ReviewBundle.maxRelocationWork`.
    public var resolution: Resolution?
    /// Whether the anchor was replaced by one made from the new document.
    public var isReanchored: Bool
}

/// What `ReviewBundle.merge(_:)` changed.
public struct MergeResult: Sendable, Equatable {
    public var added = 0
    public var updated = 0
    public var deleted = 0
    /// For another bundle with a different document: how each added thread
    /// was anchored in this bundle's document.
    public var relocations: [Relocation] = []

    public static func == (a: MergeResult, b: MergeResult) -> Bool {
        a.added == b.added && a.updated == b.updated && a.deleted == b.deleted && a.relocations.map(\.commentID) == b.relocations.map(\.commentID)
    }
}

extension ReviewBundle {
    /// The confidence at or above which an anchor whose quote changed is
    /// replaced by one made from the new document. Below it the old anchor
    /// stays, so a weak match cannot overwrite the original quote. An anchor
    /// whose quote is found unchanged is always replaced.
    public static let reanchorConfidence = 0.9

    /// A random 64-bit id, in hexadecimal, that no comment in the bundle
    /// uses. The system generator is cryptographically secure.
    public func newID() -> String {
        var generator = SystemRandomNumberGenerator()
        while true {
            let hex = String(generator.next() as UInt64, radix: 16)
            let id = String(repeating: "0", count: 16 - hex.count) + hex
            if comment(id: id) == nil { return id }
        }
    }

    /// The comment with exactly this id, tombstones included.
    public func comment(id: String) -> ReviewComment? { comments.first { $0.id == id } }

    /// The live comment whose id is `prefix` or starts with it. It fails
    /// when `prefix` is shorter than `minPrefix` and not a full id, or when
    /// no comment or more than one matches.
    public func find(_ prefix: String, minPrefix: Int = 4) throws(BundleError) -> ReviewComment {
        if let c = comment(id: prefix), !c.isDeleted { return c }
        guard prefix.utf8.count >= minPrefix else {
            throw BundleError("id \(quoted(prefix)) is too short; give at least \(minPrefix) characters")
        }
        let matches = comments.filter { !$0.isDeleted && $0.id.hasPrefix(prefix) }
        guard matches.count <= 1 else { throw BundleError("id \(quoted(prefix)) matches more than one comment") }
        guard let match = matches.first else { throw BundleError("comment not found: \(quoted(prefix))") }
        return match
    }

    /// The live comments that start threads, in bundle order.
    public var threads: [ReviewComment] { comments.filter { $0.parent == nil && !$0.isDeleted } }

    /// The live replies to the comment with this id, in bundle order.
    public func replies(to id: String) -> [ReviewComment] { comments.filter { $0.parent == id && !$0.isDeleted } }

    /// Starts a thread on a range of UTF-8 byte offsets in the document.
    @discardableResult
    public mutating func addComment(utf8Range: Range<Int>, author: String, body: String) throws -> ReviewComment {
        let anchor = Self.fitted(try Anchor(document: document, utf8Range: utf8Range))
        return try add(ReviewComment(id: newID(), author: author, created: .now(), body: body, anchor: anchor))
    }

    /// Starts a thread on a range of UTF-16 offsets in the document, the
    /// unit of `NSRange`.
    @discardableResult
    public mutating func addComment(utf16Range: Range<Int>, author: String, body: String) throws -> ReviewComment {
        let anchor = Self.fitted(try Anchor(document: document, utf16Range: utf16Range))
        return try add(ReviewComment(id: newID(), author: author, created: .now(), body: body, anchor: anchor))
    }

    /// Adds a reply to the thread that the comment with this id belongs to.
    @discardableResult
    public mutating func addReply(to id: String, author: String, body: String) throws -> ReviewComment {
        guard let parent = comment(id: id), !parent.isDeleted else { throw BundleError("comment not found: \(quoted(id))") }
        return try add(ReviewComment(id: newID(), parent: parent.parent ?? parent.id, author: author, created: .now(), body: body))
    }

    private mutating func add(_ comment: ReviewComment) throws(BundleError) -> ReviewComment {
        comments.append(comment)
        do {
            try validate()
        } catch {
            comments.removeLast()
            throw error
        }
        return comment
    }

    /// Changes a comment's body and records the change.
    public mutating func setBody(_ body: String, of id: String) throws(BundleError) {
        try change(id) { $0.setBody(body) }
    }

    /// Opens or closes a thread and records the change.
    public mutating func setResolved(_ resolved: Bool, of id: String) throws(BundleError) {
        try change(id) { comment throws(BundleError) in
            guard !comment.isReply else { throw BundleError("a reply cannot be resolved") }
            comment.setResolved(resolved)
        }
    }

    private mutating func change(_ id: String, _ body: (inout ReviewComment) throws(BundleError) -> Void) throws(BundleError) {
        guard let i = comments.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { throw BundleError("comment not found: \(quoted(id))") }
        var comment = comments[i]
        try body(&comment)
        let before = comments[i]
        comments[i] = comment
        do {
            try validate()
        } catch {
            comments[i] = before
            throw error
        }
    }

    /// Turns the comment into a tombstone. Deleting a comment that starts a
    /// thread also deletes its replies.
    public mutating func delete(_ id: String) {
        guard let target = comment(id: id) else { return }
        for i in comments.indices where comments[i].id == id || (target.parent == nil && comments[i].parent == id) {
            comments[i].isDeleted = true
            comments[i].body = ""
            comments[i].isResolved = false
            comments[i].anchor = nil
            // Fields from other tools may hold content too; a tombstone
            // keeps none. Go keeps them.
            comments[i].extra = RawFields()
            comments[i].touch()
        }
    }

    /// The most document bytes that one change searches to re-anchor
    /// threads. Each thread searches the whole document, so a bundle with
    /// many threads and a large document could otherwise take hours. Threads
    /// past the limit keep their anchor, and their `Relocation` has no
    /// resolution. The Go package has no such limit.
    public static let maxRelocationWork = 64 << 20

    /// Replaces the document, and re-anchors every live thread whose quote
    /// it finds unchanged, or changed with a confidence of at least
    /// `reanchorConfidence`. Other threads keep their anchor. The work is
    /// limited by `maxRelocationWork`.
    @discardableResult
    public mutating func setDocument(_ text: String) -> [Relocation] {
        let text = Self.normalize(text)
        let ids = Set(threads.map(\.id))
        let out = Self.relocate(&comments, ids: ids, in: text)
        document = text
        return out
    }

    /// Re-anchors the comments with these ids in `text`.
    static func relocate(_ comments: inout [ReviewComment], ids: Set<String>, in text: String,
                         work: Int = maxRelocationWork) -> [Relocation] {
        let indices = comments.indices.filter { ids.contains(comments[$0].id) && comments[$0].anchor != nil }
        let prepared = AnchorDocument(text)
        let bytes = Array(text.utf8)
        var out: [Relocation] = []
        var left = work
        for i in indices {
            let anchor = comments[i].anchor!
            let cost = max(bytes.count, 1)
            guard left >= cost else {
                out.append(Relocation(commentID: comments[i].id, resolution: nil, isReanchored: false))
                continue
            }
            left -= cost
            let resolution = prepared.resolve(anchor)
            var relocation = Relocation(commentID: comments[i].id, resolution: resolution, isReanchored: false)
            defer { out.append(relocation) }
            guard let range = resolution.utf8Range else { continue }
            // An unchanged quote loses nothing when re-anchored; only its
            // context is refreshed. A changed quote needs a confident match.
            let same = bytes[range].elementsEqual(anchor.quote.utf8)
            guard same || resolution.confidence >= reanchorConfidence,
                  let fresh = try? Anchor(document: text, utf8Range: range) else { continue }
            let fitted = fitted(fresh)
            guard (try? validate(fitted)) != nil else { continue }
            comments[i].anchor = fitted
            relocation.isReanchored = true
        }
        return out
    }

    /// Leaves out an anchor's sentence or heading when it is longer than the
    /// format allows. A long paragraph without a full stop gives a long
    /// sentence. Without its heading, the paragraph position has no meaning,
    /// so it goes too.
    static func fitted(_ anchor: Anchor) -> Anchor {
        var anchor = anchor
        if anchor.containingSentence.utf8.count > maxContext { anchor.containingSentence = "" }
        if anchor.headingContext.utf8.count > maxContext {
            anchor.headingContext = ""
            anchor.paragraphIndex = -1
        }
        return anchor
    }

    /// Adds the comments of `other`. Comments are matched by id. When both
    /// hold the same id, a tombstone wins; otherwise the copy that changed
    /// last wins, and on a tie this bundle's copy stays. When `other` has a
    /// different document, added threads are re-anchored in this one, as
    /// `setDocument(_:)` does, and a newer copy of a comment keeps this
    /// bundle's anchor.
    @discardableResult
    public mutating func merge(_ other: ReviewBundle) throws(BundleError) -> MergeResult {
        var result = MergeResult()
        var merged = comments
        var index: [String: Int] = [:]
        for (i, c) in merged.enumerated() { index[c.id] = i }
        let sameDocument = document.utf8.elementsEqual(other.document.utf8)
        var added: Set<String> = []
        for theirs in other.comments {
            guard let i = index[theirs.id] else {
                index[theirs.id] = merged.count
                merged.append(theirs)
                result.added += 1
                if theirs.parent == nil && !theirs.isDeleted { added.insert(theirs.id) }
                continue
            }
            let ours = merged[i]
            if ours.isDeleted { continue }
            if theirs.isDeleted {
                merged[i] = theirs
                result.deleted += 1
            } else if theirs.lastChange > ours.lastChange {
                var c = theirs
                // Their anchor points into their document; ours into ours.
                if !sameDocument, let anchor = ours.anchor { c.anchor = anchor }
                merged[i] = c
                result.updated += 1
            }
        }
        let before = comments
        comments = merged
        do {
            try validate()
        } catch {
            comments = before
            throw error
        }
        if !sameDocument && !added.isEmpty {
            result.relocations = Self.relocate(&comments, ids: added, in: document)
        }
        return result
    }
}
