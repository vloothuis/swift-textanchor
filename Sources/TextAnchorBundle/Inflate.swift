/// A raw deflate decoder (RFC 1951), written for untrusted input.
///
/// It is a port of the structure of zlib's `puff.c`: canonical Huffman codes
/// decoded bit by bit, with every table and distance checked. It stops as soon
/// as the output would pass `limit`, so a small archive cannot expand without
/// bound. It needs no system library, so it works on every platform.
enum Inflate {
    enum Failure: Error, Equatable {
        /// The output would be longer than the limit.
        case tooLarge
        /// The input ended before the last block.
        case truncated
        /// Bytes follow the end of the stream.
        case trailingData
        /// The stream breaks the format.
        case invalid(String)
    }

    /// Decodes `input`, which must hold exactly one complete stream.
    static func decode(_ input: [UInt8], limit: Int) throws(Failure) -> [UInt8] {
        var state = State(input: input, limit: limit)
        try state.run()
        // The last block may end inside a byte; the rest of that byte is
        // padding. Any further byte is not part of the stream.
        if state.position < input.count { throw .trailingData }
        return state.output
    }

    private static let lengthBase: [Int] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra: [Int] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distanceBase: [Int] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
    private static let distanceExtra: [Int] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    /// The order of the code length code lengths in a dynamic block header.
    private static let codeLengthOrder: [Int] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    private static let maxBits = 15

    /// A canonical Huffman code: how many codes have each length, and the
    /// symbols in code order.
    private struct Huffman {
        var count = [Int](repeating: 0, count: maxBits + 1)
        var symbol: [Int]

        /// Builds the code for `lengths`. As in Go's and zlib's decoders, a code
        /// with more codes than its lengths allow is rejected, and so is an
        /// incomplete code, except one that has a single code of length 1. A
        /// code with no codes is accepted; any use of it fails. `checked`
        /// is false only for the fixed distance code, which is incomplete by
        /// design.
        init(lengths: ArraySlice<Int>, checked: Bool = true) throws(Failure) {
            symbol = [Int](repeating: 0, count: lengths.count)
            for length in lengths { count[length] += 1 }
            if count[0] < lengths.count && checked {
                var left = 1
                for length in 1...maxBits {
                    left <<= 1
                    left -= count[length]
                    if left < 0 { throw .invalid("over-subscribed code") }
                }
                let single = count[1] == 1 && lengths.count - count[0] == 1
                if left > 0 && !single { throw .invalid("incomplete code") }
            }
            var offsets = [Int](repeating: 0, count: maxBits + 1)
            for length in 1..<maxBits { offsets[length + 1] = offsets[length] + count[length] }
            for (i, length) in lengths.enumerated() where length != 0 {
                symbol[offsets[length]] = i
                offsets[length] += 1
            }
        }
    }

    private static let fixedLiterals: Huffman = {
        var lengths = [Int](repeating: 8, count: 288)
        for i in 144..<256 { lengths[i] = 9 }
        for i in 256..<280 { lengths[i] = 7 }
        // The fixed code is complete; this cannot fail.
        return try! Huffman(lengths: lengths[...])
    }()

    private static let fixedDistances: Huffman = {
        // 30 codes of length 5 out of 32: incomplete by design.
        try! Huffman(lengths: [Int](repeating: 5, count: 30)[...], checked: false)
    }()

    private struct State {
        let input: [UInt8]
        let limit: Int
        var output: [UInt8] = []
        /// The next byte to read.
        var position = 0
        var bitBuffer = 0
        var bitCount = 0

        init(input: [UInt8], limit: Int) {
            self.input = input
            self.limit = limit
            output.reserveCapacity(min(limit, max(input.count * 4, 1 << 16)))
        }

        mutating func bits(_ need: Int) throws(Failure) -> Int {
            var value = bitBuffer
            while bitCount < need {
                guard position < input.count else { throw .truncated }
                value |= Int(input[position]) << bitCount
                position += 1
                bitCount += 8
            }
            bitBuffer = value >> need
            bitCount -= need
            return value & ((1 << need) - 1)
        }

        mutating func run() throws(Failure) {
            var last = false
            while !last {
                last = try bits(1) == 1
                switch try bits(2) {
                case 0: try stored()
                case 1: try codes(Inflate.fixedLiterals, Inflate.fixedDistances)
                case 2: try dynamic()
                default: throw .invalid("invalid block type")
                }
            }
        }

        mutating func append(_ byte: UInt8) throws(Failure) {
            guard output.count < limit else { throw .tooLarge }
            output.append(byte)
        }

        mutating func stored() throws(Failure) {
            bitBuffer = 0
            bitCount = 0
            guard position + 4 <= input.count else { throw .truncated }
            let length = Int(input[position]) | Int(input[position + 1]) << 8
            let complement = Int(input[position + 2]) | Int(input[position + 3]) << 8
            position += 4
            guard length == ~complement & 0xFFFF else { throw .invalid("stored block length mismatch") }
            guard position + length <= input.count else { throw .truncated }
            guard output.count + length <= limit else { throw .tooLarge }
            output.append(contentsOf: input[position..<(position + length)])
            position += length
        }

        mutating func decode(_ code: Huffman) throws(Failure) -> Int {
            var value = 0
            var first = 0
            var index = 0
            for length in 1...Inflate.maxBits {
                value |= try bits(1)
                let count = code.count[length]
                if value - count < first { return code.symbol[index + (value - first)] }
                index += count
                first += count
                first <<= 1
                value <<= 1
            }
            throw .invalid("invalid code")
        }

        mutating func codes(_ literals: Huffman, _ distances: Huffman) throws(Failure) {
            while true {
                let symbol = try decode(literals)
                if symbol < 256 {
                    try append(UInt8(symbol))
                } else if symbol == 256 {
                    return
                } else {
                    let index = symbol - 257
                    guard index < 29 else { throw .invalid("invalid length symbol") }
                    let length = Inflate.lengthBase[index] + (try bits(Inflate.lengthExtra[index]))
                    let d = try decode(distances)
                    guard d < 30 else { throw .invalid("invalid distance symbol") }
                    let distance = Inflate.distanceBase[d] + (try bits(Inflate.distanceExtra[d]))
                    guard distance <= output.count else { throw .invalid("distance too far back") }
                    guard output.count + length <= limit else { throw .tooLarge }
                    let start = output.count - distance
                    for i in 0..<length { output.append(output[start + i]) }
                }
            }
        }

        mutating func dynamic() throws(Failure) {
            let literalCount = try bits(5) + 257
            let distanceCount = try bits(5) + 1
            let codeLengthCount = try bits(4) + 4
            guard literalCount <= 286, distanceCount <= 30 else { throw .invalid("too many codes") }
            var lengths = [Int](repeating: 0, count: 19)
            for i in 0..<codeLengthCount { lengths[Inflate.codeLengthOrder[i]] = try bits(3) }
            let lengthCode = try Huffman(lengths: lengths[...])

            lengths = [Int](repeating: 0, count: literalCount + distanceCount)
            var i = 0
            while i < lengths.count {
                var symbol = try decode(lengthCode)
                if symbol < 16 {
                    lengths[i] = symbol
                    i += 1
                    continue
                }
                var repeated = 0
                if symbol == 16 {
                    guard i > 0 else { throw .invalid("repeat with no previous length") }
                    repeated = lengths[i - 1]
                    symbol = 3 + (try bits(2))
                } else if symbol == 17 {
                    symbol = 3 + (try bits(3))
                } else {
                    symbol = 11 + (try bits(7))
                }
                guard i + symbol <= lengths.count else { throw .invalid("too many lengths") }
                for _ in 0..<symbol {
                    lengths[i] = repeated
                    i += 1
                }
            }
            guard lengths[256] != 0 else { throw .invalid("no end-of-block code") }
            let literals = try Huffman(lengths: lengths[0..<literalCount])
            let distances = try Huffman(lengths: lengths[literalCount...])
            try codes(literals, distances)
        }
    }
}

/// CRC-32 as zip uses it (IEEE 802.3, reflected).
enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum<C: Collection>(_ bytes: C) -> UInt32 where C.Element == UInt8 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}
