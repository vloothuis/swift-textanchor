import Foundation

/// A moment in time, to the nanosecond, as RFC 3339 writes it.
///
/// `Date` holds a `Double`, which cannot keep every nanosecond, so a time
/// read from a bundle would not compare or write back exactly. This type
/// keeps the precision that the file had.
public struct ReviewTime: Sendable, Hashable, Comparable, CustomStringConvertible {
    /// Seconds since 1970-01-01T00:00:00Z.
    public var seconds: Int64
    /// Nanoseconds within the second, from 0 to 999,999,999.
    public var nanoseconds: Int32

    public init(seconds: Int64, nanoseconds: Int32 = 0) {
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }

    public init(_ date: Date) {
        let interval = date.timeIntervalSince1970
        let whole = interval.rounded(.down)
        seconds = Int64(whole)
        nanoseconds = Int32(min(999_999_999, ((interval - whole) * 1e9).rounded()))
    }

    public var date: Date { Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1e9) }

    /// The current time in whole seconds, as the Go package writes it.
    public static func now() -> ReviewTime { ReviewTime(seconds: ReviewTime(Date()).seconds) }

    /// The time of a change to a comment that last changed at `last`: now,
    /// or one second after `last` when that is later. A copy that claims a
    /// time in the future then cannot win every merge against later local
    /// changes.
    /// It never passes `latest`.
    public static func change(after last: ReviewTime) -> ReviewTime {
        min(max(now(), ReviewTime(seconds: last.seconds + 1)), max(last, latest))
    }

    /// 0000-01-01T00:00:00Z and 9999-12-31T23:59:59.999999999Z: the range
    /// that RFC 3339, and Go's writer, can hold. Go reads a time outside it
    /// but refuses to write it.
    public static let earliest = ReviewTime(seconds: -62_167_219_200)
    public static let latest = ReviewTime(seconds: 253_402_300_799, nanoseconds: 999_999_999)

    /// Go's zero time, 0001-01-01T00:00:00Z, which Go treats as "not set".
    static let goZero = ReviewTime(seconds: -62_135_596_800)

    public static func < (a: ReviewTime, b: ReviewTime) -> Bool {
        (a.seconds, a.nanoseconds) < (b.seconds, b.nanoseconds)
    }

    public var description: String { rfc3339 }

    /// The time in UTC, with as many fractional digits as it needs, as Go's
    /// `time.RFC3339Nano` writes it.
    public var rfc3339: String {
        let days = seconds >= 0 ? seconds / 86400 : (seconds - 86399) / 86400
        let secondOfDay = seconds - days * 86400
        let (year, month, day) = Self.civil(days: days)
        var s = Self.pad(year, 4) + "-" + Self.pad(month, 2) + "-" + Self.pad(day, 2) + "T"
        s += Self.pad(Int(secondOfDay / 3600), 2) + ":" + Self.pad(Int(secondOfDay / 60 % 60), 2) + ":" + Self.pad(Int(secondOfDay % 60), 2)
        if nanoseconds > 0 {
            var fraction = Self.pad(Int(nanoseconds), 9)
            while fraction.hasSuffix("0") { fraction.removeLast() }
            s += "." + fraction
        }
        return s + "Z"
    }

    /// Reads an RFC 3339 time: `2026-11-27T14:02:11Z`, with fractional
    /// digits (nine are kept) and an offset of `Z` or `+hh:mm`, as Go reads it.
    public init?(rfc3339 text: String) {
        let b = Array(text.utf8)
        func num(_ i: Int, _ n: Int) -> Int? {
            guard i + n <= b.count else { return nil }
            var v = 0
            for c in b[i..<(i + n)] {
                guard c >= 48, c <= 57 else { return nil }
                v = v * 10 + Int(c - 48)
            }
            return v
        }
        func at(_ i: Int, _ c: Character) -> Bool { i < b.count && b[i] == c.asciiValue! }
        guard let year = num(0, 4), at(4, "-"), let month = num(5, 2), at(7, "-"), let day = num(8, 2), at(10, "T"),
              let hour = num(11, 2), at(13, ":"), let minute = num(14, 2), at(16, ":"), let second = num(17, 2) else { return nil }
        guard (1...12).contains(month), day >= 1, day <= Self.daysIn(month: month, year: year),
              hour < 24, minute < 60, second < 60 else { return nil }
        var i = 19
        var nanos = 0
        if at(i, ".") {
            i += 1
            var digits = 0
            while i < b.count, b[i] >= 48, b[i] <= 57 {
                // Go keeps nine digits and ignores the rest.
                if digits < 9 { nanos = nanos * 10 + Int(b[i] - 48) }
                digits += 1
                i += 1
            }
            guard digits > 0 else { return nil }
            if digits < 9 { for _ in digits..<9 { nanos *= 10 } }
        }
        var offset = 0
        if at(i, "Z") {
            i += 1
        } else if at(i, "+") || at(i, "-") {
            let sign = at(i, "-") ? -1 : 1
            guard let h = num(i + 1, 2), at(i + 3, ":"), let m = num(i + 4, 2), h < 24, m < 60 else { return nil }
            offset = sign * (h * 3600 + m * 60)
            i += 6
        } else {
            return nil
        }
        guard i == b.count else { return nil }
        let days = Self.days(year: year, month: month, day: day)
        self.init(seconds: days * 86400 + Int64(hour * 3600 + minute * 60 + second - offset), nanoseconds: Int32(nanos))
    }

    private static func pad(_ v: Int, _ n: Int) -> String {
        let s = String(v)
        return s.count >= n ? s : String(repeating: "0", count: n - s.count) + s
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Days since 1970-01-01 (Howard Hinnant's algorithm).
    private static func days(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(month <= 2 ? year - 1 : year)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = Int64(month > 2 ? month - 3 : month + 9)
        let doy = (153 * mp + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func civil(days: Int64) -> (Int, Int, Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = Int(doy - (153 * mp + 2) / 5 + 1)
        let month = Int(mp < 10 ? mp + 3 : mp - 9)
        return (Int(yoe + era * 400) + (month <= 2 ? 1 : 0), month, day)
    }
}
