import Foundation
import DailyDeckCore

struct TestCard: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var groupKey: String
    var isSafeForLockScreen: Bool

    init(
        id: String,
        title: String? = nil,
        groupKey: String? = nil,
        isSafeForLockScreen: Bool = true
    ) {
        self.id = id
        self.title = title ?? "Title \(id)"
        self.groupKey = groupKey ?? id
        self.isSafeForLockScreen = isSafeForLockScreen
    }
}

struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64 = 0x1234_5678_9ABC_DEF0) {
        self.state = seed == 0 ? 1 : seed
    }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

func makeCalendar(identifier: Calendar.Identifier = .gregorian, timeZoneIdentifier: String = "UTC") -> Calendar {
    var calendar = Calendar(identifier: identifier)
    calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? TimeZone(secondsFromGMT: 0)!
    return calendar
}

func makeDate(
    year: Int,
    month: Int,
    day: Int,
    hour: Int = 10,
    minute: Int = 0,
    second: Int = 0,
    timeZoneIdentifier: String = "UTC"
) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? TimeZone(secondsFromGMT: 0)!
    return calendar.date(
        from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    )!
}

func makeTempContainer() throws -> AppGroupContainer {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("DailyDeckCoreTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return AppGroupContainer(directoryURL: dir, groupIdentifier: "group.test.dailydeck")
}
