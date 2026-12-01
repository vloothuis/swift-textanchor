import Foundation
import Testing
import TextAnchor
@testable import TextAnchorBundle

let doc = "# Title\n\nThe library supports every platform that Go targets.\n\n## Risks\n\nAnchors may drift.\n"
let manifest = #"{"format":"textanchor-review","version":1}"#

/// An archive of name and content pairs, in order.
func zipOf(_ entries: [(String, String)]) -> Data {
    var zip = ZipWriter(time: 0, date: 0x21)
    for (name, content) in entries { zip.add(name: name, data: Array(content.utf8)) }
    return Data(zip.finish())
}

func good(_ comments: String) -> [(String, String)] {
    [("manifest.json", manifest), ("document.md", doc), ("comments.json", comments)]
}

func read(_ data: Data) throws(BundleError) -> ReviewBundle { try ReviewBundle(data: data) }

func roundTrip(_ b: ReviewBundle) throws -> ReviewBundle { try ReviewBundle(data: b.data()) }

@discardableResult
func add(_ b: inout ReviewBundle, _ quote: String, _ body: String) throws -> ReviewComment {
    let bytes = Array(b.document.utf8), q = Array(quote.utf8)
    let i = try #require((0...(bytes.count - q.count)).first { bytes[$0..<($0 + q.count)].elementsEqual(q) })
    return try b.addComment(utf8Range: i..<(i + q.count), author: "Ada", body: body)
}

func expectError(_ want: String, _ body: () throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) {
    do {
        try body()
        Issue.record("no error, want \(want)", sourceLocation: sourceLocation)
    } catch {
        #expect("\(error)".contains(want), "error \(error), want \(want)", sourceLocation: sourceLocation)
    }
}

@Suite struct BundleTests {
    @Test func roundTrips() throws {
        var b = ReviewBundle(document: doc)
        let c = try add(&b, "supports every platform", "Still true?")
        let r = try b.addReply(to: c.id, author: "Grace", body: "Yes.")
        let got = try roundTrip(b)
        #expect(got.document == doc)
        #expect(got.comments.count == 2)
        let gc = try #require(got.comment(id: c.id))
        #expect(gc.body == "Still true?" && gc.anchor?.quote == "supports every platform" && gc.created == c.created)
        let gr = try #require(got.comment(id: r.id))
        #expect(gr.parent == c.id && gr.anchor == nil)
        #expect(c.id.count == 16 && ReviewBundle.isValidID(c.id))
        #expect(got == b)
    }

    @Test func writesParagraphIndexZeroAndReadsMissingAsUnknown() throws {
        var b = ReviewBundle(document: doc)
        let c = try add(&b, "The library", "first paragraph")
        #expect(c.anchor?.paragraphIndex == 0)
        var json = JSONWriter()
        c.write(to: &json)
        #expect(String(decoding: json.bytes, as: UTF8.self).contains(#""paragraph_index": 0"#))

        let d = try ReviewComment(json: JSONParser.parse(Array(#"{"id":"a","author":"x","created":"2026-01-01T00:00:00Z","body":"b","anchor":{"quote":"q"}}"#.utf8), shape: ReviewComment.shape))
        #expect(d.anchor?.paragraphIndex == -1)
        json = JSONWriter()
        d.write(to: &json)
        #expect(!String(decoding: json.bytes, as: UTF8.self).contains("paragraph_index"))
    }

    @Test func keepsUnknownData() throws {
        let comments = #"{"comments":[{"id":"a1","author":"x","created":"2026-01-01T00:00:00Z","body":"b","anchor":{"quote":"Title"},"color":"red","n":1.50}],"theme":{"dark":true}}"#
        var b = try read(zipOf([
            ("manifest.json", #"{"format":"textanchor-review","version":1,"generator":"editor 3"}"#),
            ("document.md", doc), ("comments.json", comments), ("attachments/a.png", "PNGDATA"),
        ]))
        try b.setBody("changed", of: "a1")
        let data = try roundTrip(b).data()
        let zip = try ZipReader(Array(data), maxEntries: 10)
        var all: [String: String] = [:]
        for entry in zip.entries { all[entry.name] = String(decoding: try zip.contents(entry, limit: 1 << 20), as: UTF8.self) }
        #expect(all["manifest.json"]?.contains(#""generator": "editor 3""#) == true)
        #expect(all["comments.json"]?.contains(#""color": "red""#) == true)
        #expect(all["comments.json"]?.contains(#""n": 1.50"#) == true, "numbers are kept as written")
        #expect(all["comments.json"]?.contains(#""theme": {"dark":true}"#) == true)
        #expect(all["comments.json"]?.contains(#""changed""#) == true)
        #expect(all["attachments/a.png"] == "PNGDATA")
    }

    @Test(arguments: [
        ("missing document", [("manifest.json", manifest), ("comments.json", #"{"comments":[]}"#)], "missing document.md"),
        ("wrong format", [("manifest.json", #"{"format":"other","version":1}"#), ("document.md", doc), ("comments.json", #"{"comments":[]}"#)], "format is"),
        ("newer version", [("manifest.json", #"{"format":"textanchor-review","version":2}"#), ("document.md", doc), ("comments.json", #"{"comments":[]}"#)], "version 2"),
        ("duplicate", good(#"{"comments":[]}"#) + [("document.md", "other")], "same name"),
        ("case duplicate", good(#"{"comments":[]}"#) + [("Document.MD", "other")], "same name"),
        ("dot duplicate", good(#"{"comments":[]}"#) + [("./document.md", "other")], "same name"),
        ("backslash duplicate", good(#"{"comments":[]}"#) + [(#".\document.md"#, "other")], "same name"),
        ("unicode case duplicate", good(#"{"comments":[]}"#) + [("Ä.png", "a"), ("ä.png", "b")], "same name"),
        ("no comments key", good("{}"), #"missing "comments""#),
    ] as [(String, [(String, String)], String)])
    func rejects(_ name: String, _ entries: [(String, String)], _ want: String) {
        expectError(want) { _ = try read(zipOf(entries)) }
    }

    @Test func rejectsInvalidUTF8Document() {
        var zip = ZipWriter(time: 0, date: 0x21)
        zip.add(name: "manifest.json", data: Array(manifest.utf8))
        zip.add(name: "document.md", data: [0xFF])
        zip.add(name: "comments.json", data: Array(#"{"comments":[]}"#.utf8))
        expectError("UTF-8") { _ = try read(Data(zip.finish())) }
    }

    static let base = #""author":"x","created":"2026-01-01T00:00:00Z","body":"b""#
    static func comment(_ fields: String) -> String { #"{"comments":["# + fields + "]}" }
    // A closure inside the @Test arguments crashes the Swift 6.0 compiler.
    static func manyComments() -> String {
        comment((0...ReviewBundle.maxComments).map { #"{"id":"c\#($0)","# + base + #","anchor":{"quote":"q"}}"# }.joined(separator: ","))
    }

    @Test(arguments: [
        ("bad id", comment(#"{"id":"a b","# + base + #","anchor":{"quote":"q"}}"#), "invalid id"),
        ("duplicate id", comment(#"{"id":"a","# + base + #","anchor":{"quote":"q"}},{"id":"a","# + base + #","anchor":{"quote":"q"}}"#), "duplicate id"),
        ("no anchor", comment(#"{"id":"a","# + base + "}"), "no anchor"),
        ("empty quote", comment(#"{"id":"a","# + base + #","anchor":{"quote":""}}"#), "empty quote"),
        ("orphan reply", comment(#"{"id":"a","parent":"zz","# + base + "}"), "does not exist"),
        ("reply with anchor", comment(#"{"id":"a","# + base + #","anchor":{"quote":"q"}},{"id":"b","parent":"a","# + base + #","anchor":{"quote":"q"}}"#), "reply has an anchor"),
        ("resolved reply", comment(#"{"id":"a","# + base + #","anchor":{"quote":"q"}},{"id":"b","parent":"a","resolved":true,"# + base + "}"), "reply is marked resolved"),
        ("nested reply", comment(#"{"id":"a","# + base + #","anchor":{"quote":"q"}},{"id":"b","parent":"a","# + base + #"},{"id":"c","parent":"b","# + base + "}"), "itself a reply"),
        ("no author", comment(#"{"id":"a","created":"2026-01-01T00:00:00Z","body":"b","anchor":{"quote":"q"}}"#), "missing author"),
        ("long quote", comment(#"{"id":"a","# + base + #","anchor":{"quote":""# + String(repeating: "q", count: ReviewBundle.maxQuote + 1) + #""}}"#), "quote is larger"),
        ("long multibyte quote", comment(#"{"id":"a","# + base + #","anchor":{"quote":""# + String(repeating: "é", count: ReviewBundle.maxQuote / 2 + 1) + #""}}"#), "quote is larger"),
        ("long prefix", comment(#"{"id":"a","# + base + #","anchor":{"quote":"q","prefix":""# + String(repeating: "p", count: ReviewBundle.maxContext + 1) + #""}}"#), "prefix is larger"),
        ("long body", comment(#"{"id":"a","author":"x","created":"2026-01-01T00:00:00Z","body":""# + String(repeating: "b", count: ReviewBundle.maxBody + 1) + #"","anchor":{"quote":"q"}}"#), "body is larger"),
        ("long author", comment(#"{"id":"a","author":""# + String(repeating: "x", count: 2000) + #"","created":"2026-01-01T00:00:00Z","body":"b","anchor":{"quote":"q"}}"#), "author is too long"),
        ("too many comments", manyComments(), "limit is"),
        ("no created", comment(#"{"id":"a","author":"x","body":"b","anchor":{"quote":"q"}}"#), "missing created"),
    ])
    func rejectsComments(_ name: String, _ comments: String, _ want: String) {
        expectError(want) { _ = try read(zipOf(good(comments))) }
    }

    @Test func comparesNamesByBytes() {
        // Go turns each invalid byte into U+FFFD before it lowers the case,
        // so these two names stay apart.
        #expect(ReviewBundle.comparisonKey([0x61, 0xE2, 0x82]) != ReviewBundle.comparisonKey([0x61, 0xE2]))
        #expect(ReviewBundle.comparisonKey(Array("A\\B/./C/../d.MD".utf8)) == Array("/a/b/d.md".utf8))
        #expect(ReviewBundle.comparisonKey(Array("../../x".utf8)) == Array("/x".utf8))
    }

    @Test func keepsChangesWithinTheYear9999() {
        let last = ReviewTime(seconds: 253_402_300_799)
        #expect(ReviewTime.change(after: last) == ReviewTime.latest)
        #expect(ReviewTime.change(after: .latest) == ReviewTime.latest)
        #expect(ReviewTime(rfc3339: ReviewTime.change(after: last).rfc3339) == .latest)
    }

    @Test func limitsFields() throws {
        // Unknown members of the top-level object, and repeated known ones
        // in a comment, both count.
        let tiny = String(repeating: #""a":0,"#, count: JSONParser.maxMembers) + #""comments":[]"#
        expectError("fields; the limit is") { _ = try read(zipOf(good("{" + tiny + "}"))) }
        let repeated = #"{"comments":[{"id":"a",""# + String(repeating: #"body":"b",""#, count: JSONParser.maxMembers) + #"author":"x"}]}"#
        expectError("fields; the limit is") { _ = try read(zipOf(good(repeated))) }
        let fits = String(repeating: #""a":0,"#, count: JSONParser.maxMembers - 1) + #""comments":[]"#
        _ = try read(zipOf(good("{" + fits + "}")))
    }

    /// Peak memory for the worst comments.json within the limits. Run alone,
    /// with MEASURE=1, so other tests do not raise the peak.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil))
    func measuresWorstCaseMemory() throws {
        let fields = String(repeating: #""a":0,"#, count: JSONParser.maxMembers - 1) + #""comments":[]"#
        let data = zipOf(good("{" + fields + "}"))
        #if os(Linux)
        let who = RUSAGE_SELF.rawValue
        #else
        let who = RUSAGE_SELF
        #endif
        var usage = rusage()
        getrusage(who, &usage)
        let before = usage.ru_maxrss
        let start = ContinuousClock.now
        _ = try read(data)
        let elapsed = ContinuousClock.now - start
        getrusage(who, &usage)
        print("peak memory grew by \(usage.ru_maxrss - before) (bytes on macOS, KiB on Linux) in \(elapsed)")
    }

    @Test func skipsUnknownValuesWithoutBuildingThem() throws {
        // A deep unknown value with a large leaf: the parser keeps its bytes
        // once, not once per level.
        let leaf = String(repeating: "a", count: 1 << 20)
        let deep = String(repeating: #"{"a":"#, count: 5000) + "\"" + leaf + "\"" + String(repeating: "}", count: 5000)
        let comments = #"{"x":"# + deep + #","comments":[]}"#
        let b = try read(zipOf(good(comments)))
        #expect(b.fileExtra.fields.map(\.raw.count) == [deep.utf8.count])
        #expect(try roundTrip(b).fileExtra == b.fileExtra)
    }

    /// A bundle with the most threads, re-anchored in a document of 1 MiB:
    /// the work limit stops after 64 threads. In a release build this takes
    /// under a second; in a debug build about 35 seconds.
    @Test func limitsRelocationWork() throws {
        let sentence = "The library supports every platform that Go targets, and anchors may drift. "
        let text = String(repeating: sentence, count: (1 << 20) / sentence.utf8.count)
        var b = ReviewBundle(document: "start")
        for i in 0..<ReviewBundle.maxComments {
            b.comments.append(ReviewComment(id: "c\(i)", author: "x", created: .now(), body: "b",
                                            anchor: Anchor(quote: "anchors may drift \(i)", prefix: "", suffix: "",
                                                           containingSentence: "", headingContext: "", paragraphIndex: -1)))
        }
        let start = ContinuousClock.now
        let relocations = b.setDocument(text)
        let elapsed = ContinuousClock.now - start
        let checked = relocations.filter { $0.resolution != nil }.count
        #expect(relocations.count == ReviewBundle.maxComments)
        #expect(checked == ReviewBundle.maxRelocationWork / text.utf8.count)
        print("relocated \(checked) of \(relocations.count) threads in a \(text.utf8.count)-byte document in \(elapsed)")
        #expect(elapsed < .seconds(120))

        // A small budget checks only the threads it can pay for.
        var comments = b.comments
        let few = ReviewBundle.relocate(&comments, ids: ["c0", "c1", "c2"], in: text, work: 2 * text.utf8.count)
        #expect(few.map { $0.resolution != nil } == [true, true, false])
    }

    @Test func limitsEntries() {
        var entries = good(#"{"comments":[]}"#)
        for i in 0..<ReviewBundle.maxEntries { entries.append(("extra/\(i)", "")) }
        expectError("entries") { _ = try read(zipOf(entries)) }

        // Unknown entries are kept raw; a stored entry's compressed size is
        // its full size, so this passes the cap.
        var zip = ZipWriter(time: 0, date: 0x21)
        for (name, content) in good(#"{"comments":[]}"#) { zip.add(name: name, data: Array(content.utf8)) }
        zip.add(name: "big.bin", data: [UInt8](repeating: 0, count: ReviewBundle.maxOtherEntries + 1), store: true)
        expectError("unknown entries") { _ = try read(Data(zip.finish())) }
    }

    @Test func rejectsUnsupportedMethod() throws {
        var data = Array(zipOf(good(#"{"comments":[]}"#)))
        // The method field (offset 10) of the first central directory header.
        let i = try #require((0..<(data.count - 4)).first { data[$0..<($0 + 4)].elementsEqual([0x50, 0x4B, 0x01, 0x02]) })
        data[i + 10] = 99
        expectError("compression method") { _ = try read(Data(data)) }
    }

    @Test func acceptsTombstoneWithoutAnchor() throws {
        let b = try read(zipOf(good(#"{"comments":[{"id":"a","author":"x","created":"2026-01-01T00:00:00Z","body":"","deleted":true}]}"#)))
        #expect(b.threads.isEmpty)
    }

    @Test func limitsDecompression() {
        // Highly compressible: small on disk, more than maxDocument unpacked.
        let big = String(repeating: "a", count: ReviewBundle.maxDocument + 1)
        let data = zipOf([("manifest.json", manifest), ("document.md", big), ("comments.json", #"{"comments":[]}"#)])
        #if canImport(Compression)
        #expect(data.count < 1 << 20)
        #endif
        expectError("larger than") { _ = try read(data) }
    }

    @Test func rejectsEncryptedEntry() {
        var zip = ZipWriter(time: 0, date: 0x21)
        for (name, content) in good(#"{"comments":[]}"#) {
            zip.add(name: name, data: Array(content.utf8), store: true, flags: name == "document.md" ? 0x801 : 0x800)
        }
        expectError("encrypted") { _ = try read(Data(zip.finish())) }
    }

    @Test func normalizesDocument() {
        #expect(ReviewBundle(document: "\u{FEFF}a\r\nb\r\n").document == "a\nb\n")
        #expect(ReviewBundle(document: "a\rb\r").document == "a\rb\r")
    }

    @Test func deleteTombstonesThread() throws {
        var b = ReviewBundle(document: doc)
        let c = try add(&b, "Title", "x")
        let r = try b.addReply(to: c.id, author: "Grace", body: "y")
        let other = try add(&b, "drift", "z")
        b.comments[0].extra.fields = [("note", Array(#""private""#.utf8))]
        b.delete(c.id)
        let dc = try #require(b.comment(id: c.id)), dr = try #require(b.comment(id: r.id))
        #expect(dc.isDeleted && dr.isDeleted && dc.body.isEmpty && dc.anchor == nil && dc.updated != nil)
        #expect(dc.extra.isEmpty)
        #expect(b.comment(id: other.id)?.isDeleted == false)
        let got = try roundTrip(b)
        #expect(got.comments.count == 3 && got.threads.count == 1)
        expectError("not found") { _ = try got.find(c.id) }
    }

    @Test func findsByPrefix() throws {
        var b = ReviewBundle(document: doc)
        let anchor = try Anchor(document: doc, utf8Range: 2..<7)
        b.comments = [
            ReviewComment(id: "abcd1111", author: "x", created: .now(), body: "", anchor: anchor),
            ReviewComment(id: "abcd2222", author: "x", created: .now(), body: "", anchor: anchor),
        ]
        #expect(try b.find("abcd1").id == "abcd1111")
        expectError("more than one") { _ = try b.find("abcd") }
        expectError("too short") { _ = try b.find("abc") }
        expectError("not found") { _ = try b.find("ffff") }
    }

    @Test func setDocumentReanchorsConfidentMatches() throws {
        var b = ReviewBundle(document: doc)
        let kept = try add(&b, "supports every platform", "unchanged quote, new context")
        let fuzzy = try add(&b, "Anchors may drift.", "rewritten")
        let gone = try add(&b, "## Risks", "removed")
        let edited = doc.replacingOccurrences(of: "The library supports", with: "Today the library supports")
            .replacingOccurrences(of: "Anchors may drift.", with: "Anchors might drift a bit.")
            .replacingOccurrences(of: "## Risks\n\n", with: "")
        let relocations = Dictionary(uniqueKeysWithValues: b.setDocument(edited).map { ($0.commentID, $0) })
        #expect(b.document == edited)
        #expect(relocations[kept.id]?.isReanchored == true && b.comment(id: kept.id)?.anchor?.prefix.contains("Today") == true)
        #expect(relocations[fuzzy.id]?.isReanchored == false && b.comment(id: fuzzy.id)?.anchor == fuzzy.anchor)
        #expect(relocations[gone.id]?.isReanchored == false && b.comment(id: gone.id)?.anchor?.quote == "## Risks")
    }

    @Test func merges() throws {
        var base = ReviewBundle(document: doc)
        let shared = try add(&base, "Title", "original")
        let toDelete = try add(&base, "drift", "will be deleted")
        for i in base.comments.indices { base.comments[i].created.seconds -= 3600 }

        var ours = try roundTrip(base)
        var theirs = try roundTrip(base)
        let i = theirs.comments.firstIndex { $0.id == shared.id }!
        theirs.comments[i].body = "their edit"
        theirs.comments[i].updated = ReviewTime(seconds: ReviewTime.now().seconds + 60)
        theirs.delete(toDelete.id)
        let added = try add(&theirs, "supports", "new from them")
        let j = ours.comments.firstIndex { $0.id == toDelete.id }!
        ours.comments[j].body = "our late edit"
        ours.comments[j].updated = ReviewTime(seconds: ReviewTime.now().seconds + 3600)

        let result = try ours.merge(theirs)
        #expect(result.added == 1 && result.updated == 1 && result.deleted == 1)
        #expect(ours.comment(id: shared.id)?.body == "their edit")
        #expect(ours.comment(id: toDelete.id)?.isDeleted == true, "a tombstone wins over a later edit")
        #expect(ours.comment(id: added.id) != nil)

        // Merging again changes nothing.
        let again = try ours.merge(theirs)
        #expect(again.added + again.updated + again.deleted == 0)
    }

    @Test func mergeKeepsOursOnATie() throws {
        var ours = ReviewBundle(document: doc)
        let c = try add(&ours, "Title", "ours")
        var theirs = ours
        theirs.comments[0].body = "theirs"
        try ours.merge(theirs)
        #expect(ours.comment(id: c.id)?.body == "ours")
    }

    @Test func mergeOfAnotherDocumentReanchors() throws {
        var ours = ReviewBundle(document: doc.replacingOccurrences(of: "The library", with: "Our library"))
        var theirs = ReviewBundle(document: doc)
        let c = try add(&theirs, "supports every platform", "x")
        let result = try ours.merge(theirs)
        #expect(result.relocations.count == 1 && result.relocations[0].isReanchored)
        #expect(ours.comment(id: c.id)?.anchor?.prefix.contains("Our library") == true)
    }

    @Test func changesAreStampedAfterTheLastChange() throws {
        var b = ReviewBundle(document: doc)
        let c = try add(&b, "Title", "x")
        let future = ReviewTime(seconds: ReviewTime.now().seconds + 86400, nanoseconds: 500)
        b.comments[0].updated = future
        try b.setBody("y", of: c.id)
        #expect(b.comments[0].updated == ReviewTime(seconds: future.seconds + 1))
        try b.setResolved(true, of: c.id)
        #expect(b.comments[0].isResolved && b.comments[0].updated == ReviewTime(seconds: future.seconds + 2))
    }

    @Test func refusesChangesThatBreakTheFormat() throws {
        var b = ReviewBundle(document: doc)
        let c = try add(&b, "Title", "x")
        let reply = try b.addReply(to: c.id, author: "y", body: "z")
        expectError("cannot be resolved") { try b.setResolved(true, of: reply.id) }
        expectError("body is larger") { try b.setBody(String(repeating: "é", count: ReviewBundle.maxBody / 2 + 1), of: c.id) }
        #expect(b.comment(id: c.id)?.body == "x")
        expectError("missing author") { try b.addReply(to: c.id, author: "", body: "z") }
        #expect(b.comments.count == 2)
    }

    @Test func leavesOutLongContext() throws {
        let sentence = String(repeating: "word ", count: 1000)
        var b = ReviewBundle(document: "# H\n\n" + sentence + "end.\n")
        let c = try add(&b, "end", "x")
        let anchor = try #require(c.anchor)
        #expect(anchor.containingSentence.isEmpty && anchor.headingContext == "H")
        _ = try roundTrip(b)
    }

    @Test func writesAtomicallyThroughALink() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("r.mdreview")
        var b = ReviewBundle(document: doc)
        try b.write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        let link = dir.appendingPathComponent("link.mdreview")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
        try add(&b, "Title", "x")
        try b.write(to: link)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == path.path)
        let mode = try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber
        #expect(mode?.int16Value == 0o600)
        #expect(try ReviewBundle(contentsOf: path).comments.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
    }

    @Test func writesOverAReadOnlyFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("r.mdreview")
        var b = ReviewBundle(document: doc)
        try b.write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path.path)
        try add(&b, "Title", "x")
        try b.write(to: path)
        let mode = try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber
        #expect(mode?.int16Value == 0o444)
        #expect(try ReviewBundle(contentsOf: path).comments.count == 1)
    }
}
