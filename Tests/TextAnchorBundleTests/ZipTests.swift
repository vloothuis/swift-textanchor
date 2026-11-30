import Foundation
import Testing
@testable import TextAnchorBundle

@Suite struct ZipTests {
    /// A deterministic mix of text and noise.
    static func sample(_ count: Int, seed: UInt64) -> [UInt8] {
        var state = seed
        var out: [UInt8] = []
        out.reserveCapacity(count)
        let words = Array("the quick brown fox jumps over the lazy dog ".utf8)
        while out.count < count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            if state >> 60 < 3 {
                out.append(UInt8(truncatingIfNeeded: state >> 32))
            } else {
                out.append(contentsOf: words.prefix(Int(state >> 40) % words.count + 1))
            }
        }
        return Array(out.prefix(count))
    }

    #if canImport(Compression)
    @Test(arguments: [0, 1, 100, 70_000, 1 << 20])
    func inflatesWhatTheSystemDeflates(_ size: Int) throws {
        let data = Self.sample(size, seed: UInt64(size))
        guard let packed = Deflate.encode(data) else {
            #expect(size == 0)
            return
        }
        #expect(try Inflate.decode(packed, limit: size) == data)
    }
    #endif

    // Hand-made streams: a stored block, a fixed-code block, and an empty
    // dynamic-free stream.
    @Test func inflatesStoredAndFixedBlocks() throws {
        // Final stored block with "abc".
        #expect(try Inflate.decode([0x01, 0x03, 0x00, 0xFC, 0xFF, 0x61, 0x62, 0x63], limit: 3) == Array("abc".utf8))
        // "a" in a fixed block: zlib's output for raw deflate of "a".
        #expect(try Inflate.decode([0x4B, 0x04, 0x00], limit: 10) == Array("a".utf8))
        // An empty fixed block.
        #expect(try Inflate.decode([0x03, 0x00], limit: 0) == [])
    }

    @Test func rejectsBrokenStreams() {
        #expect(throws: Inflate.Failure.truncated) { try Inflate.decode([0x4B], limit: 10) }
        #expect(throws: Inflate.Failure.trailingData) { try Inflate.decode([0x03, 0x00, 0x00], limit: 10) }
        #expect(throws: Inflate.Failure.tooLarge) { try Inflate.decode([0x01, 0x03, 0x00, 0xFC, 0xFF, 0x61, 0x62, 0x63], limit: 2) }
        #expect(throws: Inflate.Failure.invalid("stored block length mismatch")) { try Inflate.decode([0x01, 0x03, 0x00, 0x00, 0x00, 0x61, 0x62, 0x63], limit: 3) }
        #expect(throws: Inflate.Failure.invalid("invalid block type")) { try Inflate.decode([0x07], limit: 3) }
    }

    @Test func survivesRandomStreams() {
        // No crash and no output past the limit, whatever the input.
        for seed in 0..<2000 {
            let noise = Self.sample(64, seed: UInt64(seed) &* 0x9E37_79B9)
            if let out = try? Inflate.decode(noise, limit: 4096) { #expect(out.count <= 4096) }
        }
    }

    @Test func checksCRC() {
        #expect(CRC32.checksum(Array("123456789".utf8)) == 0xCBF4_3926)
        var data = Array(zipOf(good(#"{"comments":[]}"#)))
        // Change the CRC of the first central directory header (offset 16).
        let i = (0..<(data.count - 4)).first { data[$0..<($0 + 4)].elementsEqual([0x50, 0x4B, 0x01, 0x02]) }!
        data[i + 16] ^= 0xFF
        expectError("checksum") { _ = try read(Data(data)) }
    }

    @Test func survivesMutatedArchives() throws {
        let original = Array(try ReviewBundle(data: fixture("go.mdreview")).data())
        var state: UInt64 = 7
        for _ in 0..<3000 {
            var data = original
            for _ in 0..<3 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                data[Int(state >> 33) % data.count] = UInt8(truncatingIfNeeded: state >> 17)
            }
            _ = try? ReviewBundle(data: Data(data))
        }
        // Truncated at every length.
        for length in stride(from: 0, to: original.count, by: 7) {
            #expect(throws: BundleError.self) { try ReviewBundle(data: Data(original.prefix(length))) }
        }
    }

    @Test func rejectsMismatchedAndOverlappingEntries() throws {
        func headers(_ data: [UInt8]) -> [Int] {
            (0..<(data.count - 4)).filter { data[$0..<($0 + 4)].elementsEqual([0x50, 0x4B, 0x01, 0x02]) }
        }
        // The second central entry points at the first entry's local header,
        // which has another name.
        var data = Array(zipOf(good(#"{"comments":[]}"#)))
        for k in 0..<4 { data[headers(data)[1] + 42 + k] = 0 }
        expectError("local header") { _ = try read(Data(data)) }

        // Two entries of the same name share their data.
        var zip = ZipWriter(time: 0, date: 0x21)
        zip.add(name: "a", data: Array("one".utf8))
        zip.add(name: "a", data: Array("one".utf8))
        data = zip.finish()
        for k in 0..<4 { data[headers(data)[1] + 42 + k] = 0 }
        #expect(throws: ZipError("entries overlap")) { try ZipReader(data, maxEntries: 10) }
    }

    @Test func dosTime() {
        // 2026-11-27T14:02:11Z
        let (time, date) = ZipWriter.dosTime(secondsSince1970: 1_795_788_131)
        #expect(date == UInt16(2026 - 1980) << 9 | 11 << 5 | 27)
        #expect(time == 14 << 11 | 2 << 5 | 5)
    }

    @Test func writtenArchiveHasNoAttributes() throws {
        let data = Array(try ReviewBundle(data: fixture("go.mdreview")).data())
        let zip = try ZipReader(data, maxEntries: 10)
        #expect(zip.entries.allSatisfy { $0.flags & 0x8 == 0 })
        for i in 0..<(data.count - 4) where data[i..<(i + 4)].elementsEqual([0x50, 0x4B, 0x01, 0x02]) {
            #expect(data[(i + 38)..<(i + 42)].allSatisfy { $0 == 0 }, "external attributes")
        }
    }
}

@Suite struct TimeTests {
    @Test func readsAndWritesRFC3339() throws {
        let t = try #require(ReviewTime(rfc3339: "2026-11-27T15:02:11.5+01:00"))
        #expect(t.rfc3339 == "2026-11-27T14:02:11.5Z")
        #expect(ReviewTime(rfc3339: "1970-01-01T00:00:00Z") == ReviewTime(seconds: 0))
        #expect(ReviewTime(rfc3339: "1969-12-31T23:59:59.999999999Z") == ReviewTime(seconds: -1, nanoseconds: 999_999_999))
        #expect(ReviewTime(seconds: -1, nanoseconds: 999_999_999).rfc3339 == "1969-12-31T23:59:59.999999999Z")
        #expect(ReviewTime(rfc3339: "0001-01-01T00:00:00Z") == ReviewTime.goZero)
        #expect(ReviewTime(rfc3339: "2024-02-29T00:00:00Z") != nil)
        for bad in ["2023-02-29T00:00:00Z", "2026-11-27T24:00:00Z", "2026-11-27T14:02:60Z", "2026-11-27 14:02:11Z", "2026-11-27T14:02:11", "2026-11-27T14:02:11.Z", "2026-11-27T14:02:11z", "2026-11-27T14:02:11+0100"] {
            #expect(ReviewTime(rfc3339: bad) == nil, "\(bad)")
        }
    }

    @Test func comparesAtFullPrecision() {
        #expect(ReviewTime(seconds: 5, nanoseconds: 1) > ReviewTime(seconds: 5))
        #expect(ReviewTime.change(after: ReviewTime(seconds: 1)).seconds == ReviewTime.now().seconds)
    }
}
