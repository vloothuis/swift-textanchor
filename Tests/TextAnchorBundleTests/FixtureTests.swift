import Foundation
import Testing
import TextAnchor
@testable import TextAnchorBundle

/// What the Go package read from a bundle, written by
/// Scripts/bundle-fixtures.
struct GoComment: Codable, Equatable {
    var id: String
    var parent: String
    var author: String
    var created: String
    var updated: String
    var body: String
    var resolved: Bool
    var deleted: Bool
    var quote: String
    var prefix: String
    var suffix: String
    var containing_sentence: String
    var heading_context: String
    var paragraph_index: Int
    var has_anchor: Bool

    init(_ c: ReviewComment) {
        id = c.id
        parent = c.parent ?? ""
        author = c.author
        created = c.created.rfc3339
        updated = c.updated?.rfc3339 ?? ""
        body = c.body
        resolved = c.isResolved
        deleted = c.isDeleted
        quote = c.anchor?.quote ?? ""
        prefix = c.anchor?.prefix ?? ""
        suffix = c.anchor?.suffix ?? ""
        containing_sentence = c.anchor?.containingSentence ?? ""
        heading_context = c.anchor?.headingContext ?? ""
        paragraph_index = c.anchor?.paragraphIndex ?? -1
        has_anchor = c.anchor != nil
    }
}

struct GoBundle: Codable, Equatable {
    var document: String
    var comments: [GoComment]

    init(_ b: ReviewBundle) {
        document = b.document
        comments = b.comments.map(GoComment.init)
    }
}

func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

@Suite struct FixtureTests {
    @Test(arguments: ["go", "zip64"])
    func readsWhatGoReads(_ name: String) throws {
        let bundle = try ReviewBundle(data: fixture("\(name).mdreview"))
        let want = try JSONDecoder().decode(GoBundle.self, from: fixture("\(name).json"))
        #expect(GoBundle(bundle) == want)
    }

    @Test func rewritesGoBundleWithoutLoss() throws {
        let original = try ReviewBundle(data: fixture("go.mdreview"))
        let again = try ReviewBundle(data: original.data())
        #expect(again == original)
        #expect(again.others.map(\.entry.name) == ["attachments/a.png"])
        #expect(again.manifestExtra.fields.map(\.key) == ["generator"])
        #expect(again.fileExtra.fields.first.map { String(decoding: $0.raw, as: UTF8.self).contains(#""size": 1.50"#) } == true)
    }

    struct JSONCase: Decodable {
        var name: String
        var manifest: String
        var comments: String
        var entries: [String]?
        var error: String
        var result: [GoComment]?
    }

    /// Cases where this package fails on purpose and Go reads the bundle,
    /// with the error this package gives.
    static let differences: [String: String] = [
        // Go reads these times, but cannot write them back.
        "year before 0": "outside the years 0 to 9999",
        "year after 9999": "outside the years 0 to 9999",
        // Go reads these keys as the known field, but writes them back as
        // unknown fields.
        "upper case body": "without regard to case",
        "long s in anchor key": "without regard to case",
        "upper case comments": "without regard to case",
        "dotless i in key": "without regard to case",
        "dotted capital i in anchor key": "without regard to case",
        "upper case format": "without regard to case",
    ]

    @Test func readsJSONAsGoDoes() throws {
        let cases = try JSONDecoder().decode([JSONCase].self, from: fixture("json-cases.json"))
        #expect(cases.count > 20)
        for c in cases {
            var extra: [(String, String)] = []
            if let entries = c.entries {
                for i in stride(from: 0, to: entries.count, by: 2) { extra.append((entries[i], entries[i + 1])) }
            }
            if let want = Self.differences[c.name] {
                #expect(c.error.isEmpty, "\(c.name): Go no longer reads it")
                let manifestText = c.manifest.isEmpty ? manifest : c.manifest
                expectError(want) { _ = try read(zipOf([("manifest.json", manifestText), ("document.md", doc), ("comments.json", c.comments)] + extra)) }
                continue
            }
            let data = zipOf([("manifest.json", c.manifest.isEmpty ? manifest : c.manifest), ("document.md", "# Title\n\nThe library supports every platform that Go targets.\n\n## Risks — naïve 🙂\n\nAnchors may drift.\n"), ("comments.json", c.comments)] + extra)
            do {
                let b = try ReviewBundle(data: data)
                #expect(c.error.isEmpty, "\(c.name): read, but Go failed with \(c.error)")
                #expect(b.comments.map(GoComment.init) == (c.result ?? []), "\(c.name)")
            } catch {
                #expect(!c.error.isEmpty, "\(c.name): \(error), but Go read it")
            }
        }
    }

    struct RelocationCase: Decodable {
        var name: String
        var document: String
        var quotes: [String]
        var edited: String
        var reanchored: [Bool]
        var orphaned: [Bool]
        var after: [GoComment]
    }

    @Test func reanchorsAsGoDoes() throws {
        for c in try JSONDecoder().decode([RelocationCase].self, from: fixture("relocations.json")) {
            var b = ReviewBundle(document: c.document)
            for quote in c.quotes { try add(&b, quote, quote) }
            let relocations = b.setDocument(c.edited)
            #expect(relocations.map(\.isReanchored) == c.reanchored, "\(c.name)")
            #expect(relocations.map { $0.resolution?.isOrphaned ?? true } == c.orphaned, "\(c.name)")
            for (got, want) in zip(b.comments, c.after) {
                // Go cuts the prefix and suffix at a byte, Swift at the
                // character before it; compare the rest.
                #expect(got.anchor?.quote == want.quote && got.anchor?.paragraphIndex == want.paragraph_index
                        && got.anchor?.headingContext == want.heading_context && got.anchor?.containingSentence == want.containing_sentence, "\(c.name)")
                #expect(want.prefix.replacingOccurrences(of: "\u{FFFD}", with: "").hasSuffix(got.anchor?.prefix ?? "-"), "\(c.name)")
                #expect(want.suffix.replacingOccurrences(of: "\u{FFFD}", with: "").hasPrefix(got.anchor?.suffix ?? "-"), "\(c.name)")
            }
        }
    }

    /// Writes swift.mdreview and swift.json, which Scripts/bundle-fixtures
    /// reads with the Go package. Run with WRITE_FIXTURES=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["WRITE_FIXTURES"] != nil))
    func writeSwiftFixture() throws {
        var b = ReviewBundle(document: "# Title\n\nThe library supports every platform that Go targets.\n\n## Risks — naïve 🙂\n\nAnchors may drift, <b>&</b>.\n")
        let first = try add(&b, "The library", "First paragraph, <b>tags</b> & \"quotes\"\nnew line\u{2028}")
        try b.addReply(to: first.id, author: "Grace 🙂", body: "Yes.")
        let resolved = try add(&b, "naïve 🙂", "Unicode")
        try b.setResolved(true, of: resolved.id)
        let gone = try add(&b, "drift", "deleted")
        b.delete(gone.id)
        try add(&b, "<b>&</b>", "markup")
        for i in b.comments.indices {
            b.comments[i].id = "sw" + String(repeating: "0", count: 13) + String(i)
            b.comments[i].created = ReviewTime(seconds: 1_795_788_131, nanoseconds: 250_000_000)
            if b.comments[i].updated != nil { b.comments[i].updated = ReviewTime(seconds: 1_795_791_731) }
        }
        b.comments[1].parent = b.comments[0].id
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        try b.data(modified: ReviewTime(seconds: 1_795_788_131)).write(to: folder.appendingPathComponent("swift.mdreview"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(GoBundle(b)).write(to: folder.appendingPathComponent("swift.json"))
    }

    @Test func readsOwnFixture() throws {
        guard Bundle.module.url(forResource: "swift.mdreview", withExtension: nil, subdirectory: "Fixtures") != nil else { return }
        let data = try fixture("swift.mdreview")
        let want = try JSONDecoder().decode(GoBundle.self, from: fixture("swift.json"))
        #expect(GoBundle(try ReviewBundle(data: data)) == want)
    }
}
