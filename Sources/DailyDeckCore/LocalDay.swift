import Foundation

/// A Gregorian civil calendar day (`year`, `month`, `day`) decoupled from time-of-day,
/// DST transitions, and non-Gregorian user calendar settings.
public struct LocalDay: Codable, Equatable, Hashable, Comparable, CustomStringConvertible, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// Extracts the Gregorian `(year, month, day)` in `calendar.timeZone`.
    /// Immune to non-Gregorian user calendars (e.g. Buddhist, Islamic, Japanese).
    public init(date: Date, calendar: Calendar = .current) {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let components = gregorian.dateComponents([.year, .month, .day], from: date)
        self.year = components.year ?? 1970
        self.month = components.month ?? 1
        self.day = components.day ?? 1
    }

    /// Zero-padded ASCII `"yyyy-MM-dd"` representation (no `DateFormatter`).
    public var isoString: String {
        "\(Self.zeroPad(year, width: 4))-\(Self.zeroPad(month, width: 2))-\(Self.zeroPad(day, width: 2))"
    }

    public var description: String {
        isoString
    }

    /// Signed number of civil days from `self` to `other` (`other - self`).
    /// Computed via pure integer arithmetic (immune to DST and leap years).
    public func daysUntil(_ other: LocalDay) -> Int {
        Self.daysFromCivil(year: other.year, month: other.month, day: other.day)
            - Self.daysFromCivil(year: year, month: month, day: day)
    }

    /// Returns the civil day offset by `days` (positive or negative) using pure integer math.
    public func adding(days: Int) -> LocalDay {
        let serial = Self.daysFromCivil(year: year, month: month, day: day) + days
        return Self.civilFromDays(serial)
    }

    /// Resolves the earliest valid local instant of this civil day in `calendar.timeZone`,
    /// safely handling midnight-DST spring-forward transitions (e.g. `America/Santiago`).
    public func startOfDay(in calendar: Calendar = .current) -> Date {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone

        // Anchor via local noon, which never falls inside a midnight-DST spring-forward gap,
        // then ask Calendar for the exact start of that civil day.
        let noonComponents = DateComponents(year: year, month: month, day: day, hour: 12, minute: 0, second: 0)
        if let noon = gregorian.date(from: noonComponents) {
            return gregorian.startOfDay(for: noon)
        }

        let midnightComponents = DateComponents(year: year, month: month, day: day, hour: 0, minute: 0, second: 0)
        if let midnight = gregorian.date(from: midnightComponents) {
            return gregorian.startOfDay(for: midnight)
        }

        return Date(timeIntervalSince1970: Double(Self.daysFromCivil(year: year, month: month, day: day)) * 86_400)
    }

    public static func < (lhs: LocalDay, rhs: LocalDay) -> Bool {
        if lhs.year != rhs.year { return lhs.year < rhs.year }
        if lhs.month != rhs.month { return lhs.month < rhs.month }
        return lhs.day < rhs.day
    }

    // MARK: - Howard Hinnant Civil Day Math

    /// Returns days since 1970-01-01 (Unix epoch civil day 0).
    static func daysFromCivil(year y: Int, month m: Int, day d: Int) -> Int {
        let adjustedYear = y - (m <= 2 ? 1 : 0)
        let era = (adjustedYear >= 0 ? adjustedYear : adjustedYear - 399) / 400
        let yoe = adjustedYear - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    /// Converts days since 1970-01-01 back to a Gregorian `LocalDay`.
    static func civilFromDays(_ z: Int) -> LocalDay {
        let shifted = z + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let doe = shifted - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        let finalYear = y + (m <= 2 ? 1 : 0)
        return LocalDay(year: finalYear, month: m, day: d)
    }

    private static func isValidCivilDate(year: Int, month: Int, day: Int) -> Bool {
        guard (-999_999...999_999).contains(year),
              (1...12).contains(month),
              (1...31).contains(day)
        else {
            return false
        }
        let roundTrip = civilFromDays(daysFromCivil(year: year, month: month, day: day))
        return roundTrip.year == year && roundTrip.month == month && roundTrip.day == day
    }

    private static func zeroPad(_ value: Int, width: Int) -> String {
        let isNegative = value < 0
        let digits = String(abs(value))
        let padded = digits.count < width
            ? String(repeating: "0", count: width - digits.count) + digits
            : digits
        return isNegative ? "-" + padded : padded
    }

    private static func parseASCIIInt(_ substring: Substring) -> Int? {
        guard !substring.isEmpty else { return nil }
        var result = 0
        for scalar in substring.unicodeScalars {
            guard scalar.value >= 48 && scalar.value <= 57 else { return nil }
            let digit = Int(scalar.value - 48)
            let (multiplied, overflow1) = result.multipliedReportingOverflow(by: 10)
            if overflow1 { return nil }
            let (added, overflow2) = multiplied.addingReportingOverflow(digit)
            if overflow2 { return nil }
            result = added
        }
        return result
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case year
        case month
        case day
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(isoString)
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let raw = try? single.decode(String.self)
        {
            guard let parsed = Self.parseISOString(raw) else {
                throw DecodingError.dataCorruptedError(
                    in: single,
                    debugDescription: "Invalid LocalDay ISO string '\(raw)'. Expected 'yyyy-MM-dd'."
                )
            }
            self = parsed
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        let year = try container.decode(Int.self, forKey: .year)
        let month = try container.decode(Int.self, forKey: .month)
        let day = try container.decode(Int.self, forKey: .day)
        guard Self.isValidCivilDate(year: year, month: month, day: day) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Invalid Gregorian LocalDay components (\(year)-\(month)-\(day))."
                )
            )
        }
        self.init(year: year, month: month, day: day)
    }

    private static func parseISOString(_ raw: String) -> LocalDay? {
        let isNegativeYear = raw.hasPrefix("-")
        let body = isNegativeYear ? raw.dropFirst() : raw[...]
        let parts = body.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count >= 4,
              parts[1].count == 2,
              parts[2].count == 2,
              let absYear = parseASCIIInt(parts[0]),
              let month = parseASCIIInt(parts[1]),
              let day = parseASCIIInt(parts[2])
        else {
            return nil
        }
        let year = isNegativeYear ? -absYear : absYear
        guard isValidCivilDate(year: year, month: month, day: day) else {
            return nil
        }
        return LocalDay(year: year, month: month, day: day)
    }
}
