import Foundation
import Testing
@testable import DailyDeckCore

@Suite("LocalDay")
struct LocalDayTests {
    @Test("Extracts Gregorian civil date even when user calendar is Buddhist, Islamic, or Japanese")
    func immuneToNonGregorianCalendars() {
        let utcDate = makeDate(year: 2026, month: 3, day: 15, hour: 14, timeZoneIdentifier: "Asia/Bangkok")

        let buddhist = makeCalendar(identifier: .buddhist, timeZoneIdentifier: "Asia/Bangkok")
        let japanese = makeCalendar(identifier: .japanese, timeZoneIdentifier: "Asia/Bangkok")
        let islamic = makeCalendar(identifier: .islamicCivil, timeZoneIdentifier: "Asia/Bangkok")

        let expected = LocalDay(year: 2026, month: 3, day: 15)
        #expect(LocalDay(date: utcDate, calendar: buddhist) == expected)
        #expect(LocalDay(date: utcDate, calendar: japanese) == expected)
        #expect(LocalDay(date: utcDate, calendar: islamic) == expected)
        #expect(LocalDay(date: utcDate, calendar: buddhist).isoString == "2026-03-15")
    }

    @Test("DST spring-forward 23-hour day computes exact 1-day delta and valid startOfDay")
    func dstSpringForward() {
        // America/Los_Angeles springs forward on 2026-03-08 (02:00 -> 03:00).
        let laCalendar = makeCalendar(timeZoneIdentifier: "America/Los_Angeles")
        let beforeDST = makeDate(year: 2026, month: 3, day: 7, hour: 23, minute: 30, timeZoneIdentifier: "America/Los_Angeles")
        let onDST = makeDate(year: 2026, month: 3, day: 8, hour: 10, minute: 0, timeZoneIdentifier: "America/Los_Angeles")
        let afterDST = makeDate(year: 2026, month: 3, day: 9, hour: 0, minute: 30, timeZoneIdentifier: "America/Los_Angeles")

        let day7 = LocalDay(date: beforeDST, calendar: laCalendar)
        let day8 = LocalDay(date: onDST, calendar: laCalendar)
        let day9 = LocalDay(date: afterDST, calendar: laCalendar)

        #expect(day7 == LocalDay(year: 2026, month: 3, day: 7))
        #expect(day8 == LocalDay(year: 2026, month: 3, day: 8))
        #expect(day9 == LocalDay(year: 2026, month: 3, day: 9))
        #expect(day7.daysUntil(day8) == 1)
        #expect(day8.daysUntil(day9) == 1)
        #expect(day7.daysUntil(day9) == 2)
        #expect(day7.adding(days: 1) == day8)
        #expect(day8.adding(days: 1) == day9)

        let start8 = day8.startOfDay(in: laCalendar)
        let start9 = day9.startOfDay(in: laCalendar)
        // 23-hour day in Los Angeles
        #expect(Int(start9.timeIntervalSince(start8)) == 23 * 3600)
        #expect(LocalDay(date: start8, calendar: laCalendar) == day8)
        #expect(LocalDay(date: start9, calendar: laCalendar) == day9)
    }

    @Test("America/Santiago midnight-DST spring-forward resolves valid startOfDay without drifting to prior day")
    func midnightDSTSantiago() {
        // America/Santiago transitions at local midnight (00:00 -> 01:00) on the first Sunday of September (2025-09-07).
        let santiago = makeCalendar(timeZoneIdentifier: "America/Santiago")
        let dstDay = LocalDay(year: 2025, month: 9, day: 7)
        let prevDay = dstDay.adding(days: -1)
        let nextDay = dstDay.adding(days: 1)

        let prevStart = prevDay.startOfDay(in: santiago)
        let dstStart = dstDay.startOfDay(in: santiago)
        let nextStart = nextDay.startOfDay(in: santiago)

        #expect(LocalDay(date: dstStart, calendar: santiago) == dstDay)
        #expect(prevStart < dstStart)
        #expect(dstStart < nextStart)
        #expect(prevDay.daysUntil(dstDay) == 1)
        #expect(dstDay.daysUntil(nextDay) == 1)
    }

    @Test("Pure integer civil math handles leap years, non-leap years, and century boundaries")
    func leapYearAndCenturyMath() {
        let feb28Leap = LocalDay(year: 2024, month: 2, day: 28)
        let feb29Leap = LocalDay(year: 2024, month: 2, day: 29)
        let mar1Leap = LocalDay(year: 2024, month: 3, day: 1)
        #expect(feb28Leap.adding(days: 1) == feb29Leap)
        #expect(feb29Leap.adding(days: 1) == mar1Leap)
        #expect(feb28Leap.daysUntil(mar1Leap) == 2)

        let feb28NonLeap = LocalDay(year: 2025, month: 2, day: 28)
        let mar1NonLeap = LocalDay(year: 2025, month: 3, day: 1)
        #expect(feb28NonLeap.adding(days: 1) == mar1NonLeap)
        #expect(feb28NonLeap.daysUntil(mar1NonLeap) == 1)

        // 1900 is NOT a leap year; 2000 IS a leap year.
        #expect(LocalDay(year: 1900, month: 2, day: 28).adding(days: 1) == LocalDay(year: 1900, month: 3, day: 1))
        #expect(LocalDay(year: 2000, month: 2, day: 28).adding(days: 1) == LocalDay(year: 2000, month: 2, day: 29))
        #expect(LocalDay(year: 1970, month: 1, day: 1).adding(days: -1) == LocalDay(year: 1969, month: 12, day: 31))
    }

    @Test("Codable encodes zero-padded ASCII yyyy-MM-dd and decodes both string and keyed object formats")
    func codableFormatsAndValidation() throws {
        let day = LocalDay(year: 2026, month: 4, day: 5)
        let encoded = try JSONEncoder().encode(day)
        let jsonString = String(decoding: encoded, as: UTF8.self)
        #expect(jsonString == "\"2026-04-05\"")

        let decodedFromString = try JSONDecoder().decode(LocalDay.self, from: encoded)
        #expect(decodedFromString == day)

        let objectJSON = Data(#"{"year":2024,"month":2,"day":29}"#.utf8)
        let decodedFromObject = try JSONDecoder().decode(LocalDay.self, from: objectJSON)
        #expect(decodedFromObject == LocalDay(year: 2024, month: 2, day: 29))

        // Invalid leap day rejected in both string and object forms
        let invalidString = Data("\"2025-02-29\"".utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(LocalDay.self, from: invalidString)
        }

        let invalidObject = Data(#"{"year":2025,"month":2,"day":29}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(LocalDay.self, from: invalidObject)
        }
    }

    @Test("Extreme out-of-range years throw DecodingError instead of trapping")
    func extremeYearsThrowDecodingError() {
        let maxIntObject = Data(#"{"year":9223372036854775807,"month":1,"day":1}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(LocalDay.self, from: maxIntObject)
        }

        let aboveBoundObject = Data(#"{"year":1000000,"month":1,"day":1}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(LocalDay.self, from: aboveBoundObject)
        }

        let belowBoundString = Data("\"-1000000-01-01\"".utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(LocalDay.self, from: belowBoundString)
        }

        let extremePositiveString = Data("\"9999999999-01-01\"".utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(LocalDay.self, from: extremePositiveString)
        }
    }

    @Test("Comparable ordering matches chronological order")
    func comparableOrdering() {
        let d1 = LocalDay(year: 2025, month: 12, day: 31)
        let d2 = LocalDay(year: 2026, month: 1, day: 1)
        let d3 = LocalDay(year: 2026, month: 1, day: 2)
        #expect(d1 < d2)
        #expect(d2 < d3)
        #expect(!(d3 < d1))
    }
}
