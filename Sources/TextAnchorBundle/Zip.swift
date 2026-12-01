#if canImport(Compression)
import Compression
#endif

/// One entry of a zip archive, as the central directory describes it.
struct ZipEntry: Sendable, Equatable {
    /// The name's bytes, as stored.
    var nameBytes: [UInt8]
    var flags: UInt16
    var method: UInt16
    var modifiedTime: UInt16
    var modifiedDate: UInt16
    var crc: UInt32
    var compressedSize: Int
    var uncompressedSize: Int
    /// The offset of the local header.
    var headerOffset: Int

    /// The name, with bytes that are not UTF-8 shown as U+FFFD. Go's zip
    /// reader keeps the bytes; the bundle code compares names only with
    /// ASCII strings, so the two agree.
    var name: String { String(decoding: nameBytes, as: UTF8.self) }

    var isEncrypted: Bool { flags & 0x1 != 0 }

    static let store: UInt16 = 0
    static let deflate: UInt16 = 8
}

/// An entry kept compressed, to copy into a rewritten archive.
struct RawZipEntry: Sendable, Equatable {
    var entry: ZipEntry
    var data: [UInt8]

    /// Two copies are equal when their contents are, wherever they are in
    /// their archives.
    static func == (a: RawZipEntry, b: RawZipEntry) -> Bool {
        a.entry.nameBytes == b.entry.nameBytes && a.entry.method == b.entry.method && a.entry.crc == b.entry.crc
            && a.entry.uncompressedSize == b.entry.uncompressedSize && a.data == b.data
    }
}

/// Why an archive could not be read.
struct ZipError: Error, Equatable, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// Reads the structure of a zip archive. Every offset and length is checked
/// against the size of the archive before it is used, and no size in a
/// header is trusted for how much to decompress.
struct ZipReader {
    let bytes: [UInt8]
    let entries: [ZipEntry]

    private static let endSignature: UInt32 = 0x0605_4B50
    private static let zip64EndSignature: UInt32 = 0x0606_4B50
    private static let zip64LocatorSignature: UInt32 = 0x0706_4B50
    private static let centralSignature: UInt32 = 0x0201_4B50
    private static let localSignature: UInt32 = 0x0403_4B50

    /// Reads the central directory. `maxEntries` is checked before any
    /// entry is read.
    init(_ bytes: [UInt8], maxEntries: Int) throws(ZipError) {
        self.bytes = bytes
        let end = try Self.findEnd(bytes)
        var count = Int(bytes.u16(end + 10))
        var directorySize = Int(bytes.u32(end + 12))
        var directoryOffset = Int(bytes.u32(end + 16))
        let disk = bytes.u16(end + 4), directoryDisk = bytes.u16(end + 6)
        if count == 0xFFFF || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
            // ZIP64: the real values are in a record that a locator just
            // before the end record points at.
            let locator = end - 20
            guard locator >= 0, bytes.u32(locator) == Self.zip64LocatorSignature else { throw ZipError("missing ZIP64 end record") }
            guard bytes.u32(locator + 4) == 0, bytes.u32(locator + 16) <= 1 else { throw ZipError("archive spans several disks") }
            let record = try Self.offset(bytes.u64(locator + 8), fitting: 56, in: bytes)
            guard bytes.u32(record) == Self.zip64EndSignature else { throw ZipError("invalid ZIP64 end record") }
            guard bytes.u32(record + 16) == 0, bytes.u32(record + 20) == 0 else { throw ZipError("archive spans several disks") }
            count = try Self.size(bytes.u64(record + 32))
            directorySize = try Self.size(bytes.u64(record + 40))
            directoryOffset = try Self.size(bytes.u64(record + 48))
        } else if disk != 0 || directoryDisk != 0 {
            throw ZipError("archive spans several disks")
        }
        if count > maxEntries { throw ZipError("archive has \(count) entries; the limit is \(maxEntries)") }
        guard directoryOffset <= bytes.count, directorySize <= bytes.count - directoryOffset else {
            throw ZipError("central directory is outside the archive")
        }

        var entries: [ZipEntry] = []
        entries.reserveCapacity(count)
        var p = directoryOffset
        let directoryEnd = directoryOffset + directorySize
        for _ in 0..<count {
            guard p + 46 <= directoryEnd, bytes.u32(p) == Self.centralSignature else { throw ZipError("invalid central directory") }
            let nameLength = Int(bytes.u16(p + 28)), extraLength = Int(bytes.u16(p + 30)), commentLength = Int(bytes.u16(p + 32))
            let next = p + 46 + nameLength + extraLength + commentLength
            guard next <= directoryEnd else { throw ZipError("invalid central directory") }
            var entry = ZipEntry(
                nameBytes: Array(bytes[(p + 46)..<(p + 46 + nameLength)]),
                flags: bytes.u16(p + 8), method: bytes.u16(p + 10),
                modifiedTime: bytes.u16(p + 12), modifiedDate: bytes.u16(p + 14),
                crc: bytes.u32(p + 16),
                compressedSize: Int(bytes.u32(p + 20)), uncompressedSize: Int(bytes.u32(p + 24)),
                headerOffset: Int(bytes.u32(p + 42)))
            guard bytes.u16(p + 34) == 0 || bytes.u16(p + 34) == 0xFFFF else { throw ZipError("archive spans several disks") }
            try Self.applyZip64(&entry, extra: bytes[(p + 46 + nameLength)..<(p + 46 + nameLength + extraLength)])
            entries.append(entry)
            p = next
        }
        self.entries = entries
        try checkLayout(directoryOffset: directoryOffset)
    }

    /// The end of central directory record: the last one whose comment
    /// fits in the archive, within the last 64 KiB.
    private static func findEnd(_ bytes: [UInt8]) throws(ZipError) -> Int {
        guard bytes.count >= 22 else { throw ZipError("not a zip archive: too short") }
        let lowest = max(0, bytes.count - 22 - 0xFFFF)
        var i = bytes.count - 22
        while i >= lowest {
            if bytes.u32(i) == endSignature, i + 22 + Int(bytes.u16(i + 20)) <= bytes.count { return i }
            i -= 1
        }
        throw ZipError("not a zip archive: no end of central directory")
    }

    /// Replaces the 32-bit fields marked as too small with their values from
    /// the ZIP64 extra field, which holds them in this order.
    private static func applyZip64(_ entry: inout ZipEntry, extra: ArraySlice<UInt8>) throws(ZipError) {
        let needs = (entry.uncompressedSize == 0xFFFF_FFFF, entry.compressedSize == 0xFFFF_FFFF, entry.headerOffset == 0xFFFF_FFFF)
        guard needs.0 || needs.1 || needs.2 else { return }
        var p = extra.startIndex
        while p + 4 <= extra.endIndex {
            let id = UInt16(extra[p]) | UInt16(extra[p + 1]) << 8
            let length = Int(UInt16(extra[p + 2]) | UInt16(extra[p + 3]) << 8)
            let body = p + 4
            guard body + length <= extra.endIndex else { break }
            if id == 0x0001 {
                var q = body
                func next() throws(ZipError) -> Int {
                    guard q + 8 <= body + length else { throw ZipError("invalid ZIP64 extra field") }
                    defer { q += 8 }
                    return try size(Array(extra[q..<(q + 8)]).u64(0))
                }
                if needs.0 { entry.uncompressedSize = try next() }
                if needs.1 { entry.compressedSize = try next() }
                if needs.2 { entry.headerOffset = try next() }
                return
            }
            p = body + length
        }
        throw ZipError("missing ZIP64 extra field")
    }

    /// Checks that each entry's local header matches the central directory,
    /// and that entries neither overlap nor reach into the directory.
    private func checkLayout(directoryOffset: Int) throws(ZipError) {
        var spans: [(start: Int, end: Int)] = []
        spans.reserveCapacity(entries.count)
        for entry in entries {
            let start = try dataStart(entry)
            guard entry.compressedSize <= directoryOffset - start else { throw ZipError("entry \(quoted(entry.name)) is outside the archive") }
            spans.append((entry.headerOffset, start + entry.compressedSize))
        }
        spans.sort { $0.start < $1.start }
        for (a, b) in zip(spans, spans.dropFirst()) where a.end > b.start {
            throw ZipError("entries overlap")
        }
    }

    /// The offset of an entry's data, after its local header.
    func dataStart(_ entry: ZipEntry) throws(ZipError) -> Int {
        let p = entry.headerOffset
        guard p <= bytes.count - 30, bytes.u32(p) == Self.localSignature else { throw ZipError("entry \(quoted(entry.name)) has no local header") }
        let nameLength = Int(bytes.u16(p + 26)), extraLength = Int(bytes.u16(p + 28))
        let start = p + 30 + nameLength + extraLength
        guard start <= bytes.count else { throw ZipError("entry \(quoted(entry.name)) is outside the archive") }
        guard bytes[(p + 30)..<(p + 30 + nameLength)].elementsEqual(entry.nameBytes) else {
            throw ZipError("entry \(quoted(entry.name)) differs from its local header")
        }
        return start
    }

    /// The compressed bytes of an entry. Its local header must name the
    /// same method as the central directory.
    func rawData(_ entry: ZipEntry) throws(ZipError) -> [UInt8] {
        let start = try dataStart(entry)
        guard bytes.u16(entry.headerOffset + 8) == entry.method else { throw ZipError("entry \(quoted(entry.name)) differs from its local header") }
        return Array(bytes[start..<(start + entry.compressedSize)])
    }

    /// The contents of an entry, at most `limit` bytes. The size and the
    /// CRC-32 must match the central directory.
    func contents(_ entry: ZipEntry, limit: Int) throws(ZipError) -> [UInt8] {
        let raw = try rawData(entry)
        let data: [UInt8]
        switch entry.method {
        case ZipEntry.store:
            guard raw.count <= limit else { throw ZipError("\(entry.name) is larger than \(limit) bytes") }
            data = raw
        case ZipEntry.deflate:
            do {
                data = try Inflate.decode(raw, limit: limit)
            } catch .tooLarge {
                throw ZipError("\(entry.name) is larger than \(limit) bytes")
            } catch {
                throw ZipError("\(entry.name): invalid compressed data (\(error))")
            }
        default:
            throw ZipError("entry \(quoted(entry.name)) uses unsupported compression method \(entry.method)")
        }
        guard data.count == entry.uncompressedSize, CRC32.checksum(data) == entry.crc else {
            throw ZipError("\(entry.name): checksum error")
        }
        return data
    }

    private static func offset(_ value: UInt64, fitting length: Int, in bytes: [UInt8]) throws(ZipError) -> Int {
        guard value <= UInt64(max(0, bytes.count - length)) else { throw ZipError("invalid ZIP64 end record") }
        return Int(value)
    }

    /// A 64-bit size or offset, which must fit the archive's limits.
    private static func size(_ value: UInt64) throws(ZipError) -> Int {
        guard value < 1 << 40 else { throw ZipError("ZIP64 value is too large") }
        return Int(value)
    }
}

/// Writes a zip archive. Every entry has its sizes and CRC-32 in its local
/// header, no data descriptor, no extra fields and no file attributes.
struct ZipWriter {
    private(set) var bytes: [UInt8] = []
    private var directory: [UInt8] = []
    private var count = 0
    let time: UInt16
    let date: UInt16

    /// `time` and `date` are in MS-DOS form, for the entries this writer
    /// compresses.
    init(time: UInt16, date: UInt16) {
        self.time = time
        self.date = date
    }

    /// Adds an entry with `data`, deflated where the platform has a
    /// compressor and that makes it smaller, otherwise stored.
    mutating func add(name: String, data: [UInt8], store: Bool = false, flags: UInt16 = 0x800) {
        let crc = CRC32.checksum(data)
        var method = ZipEntry.store
        var stored = data
        if !store, let packed = Deflate.encode(data), packed.count < data.count {
            method = ZipEntry.deflate
            stored = packed
        }
        let entry = ZipEntry(nameBytes: Array(name.utf8), flags: flags, method: method,
                             modifiedTime: time, modifiedDate: date, crc: crc,
                             compressedSize: stored.count, uncompressedSize: data.count, headerOffset: bytes.count)
        append(entry, stored)
    }

    /// Copies an entry from another archive without decompressing it. Its
    /// data descriptor flag, extra fields and file attributes are dropped.
    mutating func add(raw: RawZipEntry) {
        var entry = raw.entry
        entry.flags &= 0x806 // keep the method options and the UTF-8 flag
        entry.headerOffset = bytes.count
        append(entry, raw.data)
    }

    private mutating func append(_ entry: ZipEntry, _ data: [UInt8]) {
        // Version 2.0, MS-DOS, so that no reader takes Unix modes from the
        // attributes, which are zero.
        bytes.put32(0x0403_4B50)
        bytes.put16(20)
        bytes.put16(entry.flags)
        bytes.put16(entry.method)
        bytes.put16(entry.modifiedTime)
        bytes.put16(entry.modifiedDate)
        bytes.put32(entry.crc)
        bytes.put32(UInt32(entry.compressedSize))
        bytes.put32(UInt32(entry.uncompressedSize))
        bytes.put16(UInt16(entry.nameBytes.count))
        bytes.put16(0)
        bytes.append(contentsOf: entry.nameBytes)
        bytes.append(contentsOf: data)

        directory.put32(0x0201_4B50)
        directory.put16(20)
        directory.put16(20)
        directory.put16(entry.flags)
        directory.put16(entry.method)
        directory.put16(entry.modifiedTime)
        directory.put16(entry.modifiedDate)
        directory.put32(entry.crc)
        directory.put32(UInt32(entry.compressedSize))
        directory.put32(UInt32(entry.uncompressedSize))
        directory.put16(UInt16(entry.nameBytes.count))
        directory.put16(0) // extra
        directory.put16(0) // comment
        directory.put16(0) // disk
        directory.put16(0) // internal attributes
        directory.put32(0) // external attributes
        directory.put32(UInt32(entry.headerOffset))
        directory.append(contentsOf: entry.nameBytes)
        count += 1
    }

    /// The finished archive.
    mutating func finish() -> [UInt8] {
        let offset = bytes.count
        bytes.append(contentsOf: directory)
        bytes.put32(0x0605_4B50)
        bytes.put16(0)
        bytes.put16(0)
        bytes.put16(UInt16(count))
        bytes.put16(UInt16(count))
        bytes.put32(UInt32(directory.count))
        bytes.put32(UInt32(offset))
        bytes.put16(0)
        return bytes
    }

    /// The MS-DOS time and date of a moment, in UTC, as Go's zip writer
    /// uses for the time in its headers.
    static func dosTime(secondsSince1970 seconds: Int64) -> (time: UInt16, date: UInt16) {
        // Civil date from days since 1970 (Howard Hinnant's algorithm).
        let days = seconds >= 0 ? seconds / 86400 : (seconds - 86399) / 86400
        let secondOfDay = Int(seconds - days * 86400)
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = Int(doy - (153 * mp + 2) / 5 + 1)
        let month = Int(mp < 10 ? mp + 3 : mp - 9)
        let year = Int(yoe + era * 400) + (month <= 2 ? 1 : 0)
        guard (1980...2107).contains(year) else { return (0, 0x21) } // 1980-01-01
        let time = UInt16(secondOfDay / 3600) << 11 | UInt16(secondOfDay / 60 % 60) << 5 | UInt16(secondOfDay % 60 / 2)
        let date = UInt16(year - 1980) << 9 | UInt16(month) << 5 | UInt16(day)
        return (time, date)
    }
}

/// Raw deflate compression, where the platform has a compressor.
enum Deflate {
    static func encode(_ data: [UInt8]) -> [UInt8]? {
        #if canImport(Compression)
        guard !data.isEmpty else { return nil }
        // Raw deflate grows incompressible data by a few bytes per 64 KiB.
        let capacity = data.count + data.count / 1000 + 64
        var output = [UInt8](repeating: 0, count: capacity)
        let written = output.withUnsafeMutableBufferPointer { out in
            data.withUnsafeBufferPointer { input in
                compression_encode_buffer(out.baseAddress!, capacity, input.baseAddress!, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        output.removeSubrange(written...)
        return output
        #else
        return nil
        #endif
    }
}

/// Quotes a name from an archive for an error message. The text is not
/// escaped for display; callers that show errors must do that.
func quoted(_ name: String) -> String { "\"\(name)\"" }

extension [UInt8] {
    func u16(_ i: Int) -> UInt16 { UInt16(self[i]) | UInt16(self[i + 1]) << 8 }
    func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) | UInt32(u16(i + 2)) << 16 }
    func u64(_ i: Int) -> UInt64 { UInt64(u32(i)) | UInt64(u32(i + 4)) << 32 }

    mutating func put16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func put32(_ v: UInt32) { put16(UInt16(v & 0xFFFF)); put16(UInt16(v >> 16)) }
}
