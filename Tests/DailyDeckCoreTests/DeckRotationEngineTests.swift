import Foundation
import Testing
@testable import DailyDeckCore

@Suite("DeckRotationEngine")
struct DeckRotationEngineTests {
    @Test("Westward travel (-1 day) vs clock rollback (< -1 day)")
    func westwardTravelAndClockRollback() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let anchor = LocalDay(year: 2026, month: 6, day: 10)
        let westwardDay = LocalDay(year: 2026, month: 6, day: 9)
        let rollbackDay = LocalDay(year: 2026, month: 6, day: 5)

        // Westward travel across dateline: raw == -1, effective == 0, NOT a clock rollback
        let westDelta = DeckRotationEngine.dayDelta(from: anchor, to: westwardDay)
        #expect(westDelta.rawDays == -1)
        #expect(westDelta.effectiveDays == 0)
        #expect(westDelta.isClockRollback == false)
        #expect(DeckRotationEngine.effectiveDaysElapsed(from: anchor, to: westwardDay) == 0)
        #expect(DeckRotationEngine.isClockRollback(from: anchor, to: westwardDay) == false)

        // Clock rollback > 1 day: raw == -5, effective == 0, IS a clock rollback
        let backDelta = DeckRotationEngine.dayDelta(from: anchor, to: rollbackDay)
        #expect(backDelta.rawDays == -5)
        #expect(backDelta.effectiveDays == 0)
        #expect(backDelta.isClockRollback == true)
        #expect(DeckRotationEngine.isClockRollback(from: anchor, to: rollbackDay) == true)

        let cards = (0..<10).map { TestCard(id: "c-\($0)") }
        let snap = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: makeDate(year: 2026, month: 6, day: 1),
            decks: ["default": ScopedDeck(startIndex: 0, items: cards)]
        )
        let futureCursor = DeckCursorState(
            generationId: "gen-1",
            baseIndex: 2,
            anchorDay: anchor,
            currentItemId: "c-2"
        )

        // Timeline built after clock rollback (> 1 day) does NOT freeze all 14 days on c-2
        let rollbackStart = makeDate(year: 2026, month: 6, day: 5, hour: 8)
        let rollbackTimeline = DeckRotationEngine.buildTimeline(
            snapshot: snap,
            cursor: futureCursor,
            from: rollbackStart,
            daysAhead: 5,
            calendar: cal
        )
        #expect(rollbackTimeline.map(\.item.id) == ["c-2", "c-3", "c-4", "c-5", "c-6"])

        // Westward travel (-1 day): stays on c-2 on June 9 and June 10, then advances to c-3 on June 11
        let westStart = makeDate(year: 2026, month: 6, day: 9, hour: 8)
        let westTimeline = DeckRotationEngine.buildTimeline(
            snapshot: snap,
            cursor: futureCursor,
            from: westStart,
            daysAhead: 4,
            calendar: cal
        )
        #expect(westTimeline.map(\.item.id) == ["c-2", "c-2", "c-3", "c-4"])

        // Any interactive write after clock rollback re-anchors to today so writes never stay frozen
        let healed = DeckRotationEngine.stepNext(
            snapshot: snap,
            cursor: futureCursor,
            now: rollbackStart,
            calendar: cal
        )
        #expect(healed?.anchorDay == rollbackDay)
        #expect(healed?.baseIndex == 3)
        #expect(healed?.currentItemId == "c-3")

        // Passive cursor == nil with future-dated snapshot.generatedAt (> 1 day ahead):
        // buildTimeline heals the rollback unconditionally so future entries advance instead of freezing.
        let futureSnapshot = DeckSnapshot(
            generationId: "gen-future-clock",
            generatedAt: makeDate(year: 2026, month: 6, day: 20),
            decks: ["default": ScopedDeck(startIndex: 1, items: cards)]
        )
        let passiveRollbackTimeline = DeckRotationEngine.buildTimeline(
            snapshot: futureSnapshot,
            cursor: nil,
            from: rollbackStart,
            daysAhead: 5,
            calendar: cal
        )
        #expect(passiveRollbackTimeline.map(\.item.id) == ["c-1", "c-2", "c-3", "c-4", "c-5"])
    }

    @Test("Linear vs circular step modes control boundaries and canGoBack/canGoNext")
    func linearVsCircularStepModes() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let now = makeDate(year: 2026, month: 6, day: 1, hour: 10)
        let cards = [TestCard(id: "a"), TestCard(id: "b"), TestCard(id: "c")]
        let snap = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: now,
            decks: ["default": ScopedDeck(startIndex: 0, items: cards)]
        )

        // Linear mode at index 0: canGoBack == false, canGoNext == true
        let linearStart = DeckRotationEngine.resolvedEntry(snapshot: snap, cursor: nil, at: now, calendar: cal, stepMode: .linear)
        #expect(linearStart?.item.id == "a")
        #expect(linearStart?.canGoBack == false)
        #expect(linearStart?.canGoNext == true)

        // Linear stepPrevious at 0 clamps at 0
        let linearPrevAt0 = DeckRotationEngine.stepPrevious(snapshot: snap, cursor: nil, now: now, calendar: cal, stepMode: .linear)
        #expect(linearPrevAt0?.baseIndex == 0)

        // Linear stepNext to end clamps at 2
        let c1 = DeckRotationEngine.stepNext(snapshot: snap, cursor: nil, now: now, calendar: cal, stepMode: .linear)
        let c2 = DeckRotationEngine.stepNext(snapshot: snap, cursor: c1, now: now, calendar: cal, stepMode: .linear)
        let c3 = DeckRotationEngine.stepNext(snapshot: snap, cursor: c2, now: now, calendar: cal, stepMode: .linear)
        #expect(c2?.baseIndex == 2)
        #expect(c3?.baseIndex == 2)
        let linearEnd = DeckRotationEngine.resolvedEntry(snapshot: snap, cursor: c2, at: now, calendar: cal, stepMode: .linear)
        #expect(linearEnd?.canGoBack == true)
        #expect(linearEnd?.canGoNext == false)

        // Circular mode wraps cleanly in both directions
        let circStart = DeckRotationEngine.resolvedEntry(snapshot: snap, cursor: nil, at: now, calendar: cal, stepMode: .circular)
        #expect(circStart?.canGoBack == true)
        #expect(circStart?.canGoNext == true)

        let wrappedBack = DeckRotationEngine.stepPrevious(snapshot: snap, cursor: nil, now: now, calendar: cal, stepMode: .circular)
        #expect(wrappedBack?.baseIndex == 2)
        #expect(wrappedBack?.currentItemId == "c")

        let wrappedForward = DeckRotationEngine.stepNext(snapshot: snap, cursor: wrappedBack, now: now, calendar: cal, stepMode: .circular)
        #expect(wrappedForward?.baseIndex == 0)
        #expect(wrappedForward?.currentItemId == "a")
    }

    @Test("No midnight replay of skipped items")
    func noMidnightReplayOfSkippedItems() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let day1 = makeDate(year: 2026, month: 6, day: 1, hour: 15)
        let day2 = makeDate(year: 2026, month: 6, day: 2, hour: 0, minute: 1)

        let cards = (0..<6).map { TestCard(id: "c-\($0)") }
        let snap = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: day1,
            decks: ["default": ScopedDeck(startIndex: 0, items: cards)]
        )

        // User skips c-0 -> c-1 -> c-2 on Day 1
        let afterSkip1 = DeckRotationEngine.stepNext(snapshot: snap, cursor: nil, now: day1, calendar: cal)
        let afterSkip2 = DeckRotationEngine.stepNext(snapshot: snap, cursor: afterSkip1, now: day1, calendar: cal)
        #expect(afterSkip2?.currentItemId == "c-2")
        #expect(afterSkip2?.recentlySeenIds == ["c-0", "c-1"])

        // At midnight on Day 2, engine advances to c-3 (never replaying c-0, c-1, or c-2)
        let morningEntry = DeckRotationEngine.resolvedEntry(snapshot: snap, cursor: afterSkip2, at: day2, calendar: cal)
        #expect(morningEntry?.item.id == "c-3")
        #expect(morningEntry?.index == 3)
    }

    @Test("Morning spoiler prevention clears ephemeralFlags when daysElapsed > 0 or generation changes to different item, while persistentFlags survive")
    func morningSpoilerPreventionAndPersistentFlags() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let day1 = makeDate(year: 2026, month: 6, day: 1, hour: 18)
        let day2 = makeDate(year: 2026, month: 6, day: 2, hour: 7)

        let cards = [TestCard(id: "a"), TestCard(id: "b"), TestCard(id: "c")]
        let snap1 = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: day1,
            decks: ["default": ScopedDeck(startIndex: 0, items: cards)]
        )

        // Reveal answer (ephemeral) and enable compact mode (persistent) on Day 1
        var cursor = DeckRotationEngine.toggleEphemeralFlag("revealed", snapshot: snap1, cursor: nil, now: day1, calendar: cal)
        cursor = DeckRotationEngine.setPersistentFlag("compact", value: true, snapshot: snap1, cursor: cursor, now: day1, calendar: cal)

        let sameDay = DeckRotationEngine.resolvedEntry(snapshot: snap1, cursor: cursor, at: day1, calendar: cal)
        #expect(sameDay?.item.id == "a")
        #expect(sameDay?.ephemeralFlags["revealed"] == true)
        #expect(sameDay?.persistentFlags["compact"] == true)

        // Next morning (daysElapsed == 1): ephemeralFlags MUST be empty, persistentFlags MUST remain true
        let nextMorning = DeckRotationEngine.resolvedEntry(snapshot: snap1, cursor: cursor, at: day2, calendar: cal)
        #expect(nextMorning?.item.id == "b")
        #expect(nextMorning?.ephemeralFlags.isEmpty == true)
        #expect(nextMorning?.persistentFlags["compact"] == true)

        // Same-day generation change keeping same item ("a") preserves ephemeralFlags
        let snap2SameItem = DeckSnapshot(
            generationId: "gen-2",
            generatedAt: day1,
            decks: ["default": ScopedDeck(startIndex: 1, items: [TestCard(id: "z"), TestCard(id: "a"), TestCard(id: "b")])]
        )
        let sameDayGen2SameItem = DeckRotationEngine.resolvedEntry(snapshot: snap2SameItem, cursor: cursor, at: day1, calendar: cal)
        #expect(sameDayGen2SameItem?.item.id == "a")
        #expect(sameDayGen2SameItem?.ephemeralFlags["revealed"] == true)
        #expect(sameDayGen2SameItem?.persistentFlags["compact"] == true)

        // Same-day generation change where "a" was deleted -> replaced by "x" -> ephemeralFlags MUST reset
        let snap2DifferentItem = DeckSnapshot(
            generationId: "gen-3",
            generatedAt: day1,
            decks: ["default": ScopedDeck(startIndex: 0, items: [TestCard(id: "x"), TestCard(id: "y")])]
        )
        let sameDayGen3DiffItem = DeckRotationEngine.resolvedEntry(snapshot: snap2DifferentItem, cursor: cursor, at: day1, calendar: cal)
        #expect(sameDayGen3DiffItem?.item.id == "x")
        #expect(sameDayGen3DiffItem?.ephemeralFlags.isEmpty == true)
        #expect(sameDayGen3DiffItem?.persistentFlags["compact"] == true)

        // Next-day rebuild pinning the SAME item ("a") at startIndex MUST NOT leak Day 1's ephemeralFlags!
        let snapDay2SameItem = DeckSnapshot(
            generationId: "gen-4",
            generatedAt: day2,
            decks: ["default": ScopedDeck(startIndex: 0, items: [TestCard(id: "a")])]
        )
        let nextDaySameItem = DeckRotationEngine.resolvedEntry(snapshot: snapDay2SameItem, cursor: cursor, at: day2, calendar: cal)
        #expect(nextDaySameItem?.item.id == "a")
        #expect(nextDaySameItem?.ephemeralFlags.isEmpty == true)
        #expect(nextDaySameItem?.persistentFlags["compact"] == true)

        // Clock rollback on cursor (> 1 day ahead) MUST NOT leak ephemeralFlags either
        let dayMinus5 = makeDate(year: 2026, month: 5, day: 25, hour: 10)
        let rollbackEntry = DeckRotationEngine.resolvedEntry(snapshot: snap1, cursor: cursor, at: dayMinus5, calendar: cal)
        #expect(rollbackEntry?.item.id == "a")
        #expect(rollbackEntry?.ephemeralFlags.isEmpty == true)
        #expect(rollbackEntry?.persistentFlags["compact"] == true)
    }

    @Test("stepPrevious restores prior card's revealed flag and enforces FIFO bounds on caches")
    func stepPreviousRestoresEphemeralAndBoundsFIFO() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let now = makeDate(year: 2026, month: 6, day: 1, hour: 12)
        let cards = (0..<120).map { TestCard(id: "card-\($0)") }
        let snap = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: now,
            decks: ["default": ScopedDeck(startIndex: 0, items: cards)]
        )

        // Reveal card-0, step next to card-1 (resets ephemeralFlags), step back to card-0 (restores revealed)
        var cursor = DeckRotationEngine.setEphemeralFlag("revealed", value: true, snapshot: snap, cursor: nil, now: now, calendar: cal)
        cursor = DeckRotationEngine.stepNext(snapshot: snap, cursor: cursor, now: now, calendar: cal)
        #expect(cursor?.currentItemId == "card-1")
        #expect(cursor?.ephemeralFlags.isEmpty == true)

        let backToZero = DeckRotationEngine.stepPrevious(snapshot: snap, cursor: cursor, now: now, calendar: cal)
        #expect(backToZero?.currentItemId == "card-0")
        #expect(backToZero?.ephemeralFlags == ["revealed": true])

        // Walk 115 cards forward revealing each -> recentlySeenIds bounded to 100, recentEphemeralFlags bounded to 10
        var walkCursor: DeckCursorState? = nil
        for _ in 0..<115 {
            walkCursor = DeckRotationEngine.setEphemeralFlag("revealed", value: true, snapshot: snap, cursor: walkCursor, now: now, calendar: cal)
            walkCursor = DeckRotationEngine.stepNext(snapshot: snap, cursor: walkCursor, now: now, calendar: cal)
        }

        #expect(walkCursor?.recentlySeenIds.count == 100)
        #expect(walkCursor?.recentlySeenIds.first == "card-15")
        #expect(walkCursor?.recentlySeenIds.last == "card-114")
        #expect(walkCursor?.recentEphemeralFlags.count == 10)
        #expect(walkCursor?.recentEphemeralFlagOrder.count == 10)
        #expect(walkCursor?.recentEphemeralFlagOrder.first == "card-105")
        #expect(walkCursor?.recentEphemeralFlagOrder.last == "card-114")
    }

    @Test("Lock Screen forward-walk predicate skips unsafe cards without corrupting cursor or leaking ephemeralFlags")
    func lockScreenForwardWalkPredicate() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let now = makeDate(year: 2026, month: 6, day: 1, hour: 10)
        let cards = [
            TestCard(id: "unsafe-0", isSafeForLockScreen: false),
            TestCard(id: "unsafe-1", isSafeForLockScreen: false),
            TestCard(id: "safe-2", isSafeForLockScreen: true),
            TestCard(id: "safe-3", isSafeForLockScreen: true)
        ]
        let snap = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: now,
            decks: ["default": ScopedDeck(startIndex: 0, items: cards)]
        )

        // Home screen reveals unsafe-0
        let cursor = DeckRotationEngine.setEphemeralFlag("revealed", value: true, snapshot: snap, cursor: nil, now: now, calendar: cal)

        // Home screen still sees unsafe-0 with revealed == true
        let homeEntry = DeckRotationEngine.resolvedEntry(snapshot: snap, cursor: cursor, at: now, calendar: cal)
        #expect(homeEntry?.item.id == "unsafe-0")
        #expect(homeEntry?.ephemeralFlags["revealed"] == true)

        // Lock screen walks forward to safe-2 without leaking unsafe-0's revealed flag
        let lockEntry = DeckRotationEngine.resolvedEntry(
            snapshot: snap,
            cursor: cursor,
            at: now,
            calendar: cal,
            matching: { $0.isSafeForLockScreen }
        )
        #expect(lockEntry?.item.id == "safe-2")
        #expect(lockEntry?.index == 2)
        #expect(lockEntry?.ephemeralFlags.isEmpty == true)

        // When NO snapshot cards match predicate, falls back to safe fallback card
        let allUnsafe = DeckSnapshot(
            generationId: "gen-unsafe",
            generatedAt: now,
            decks: ["default": ScopedDeck(startIndex: 0, items: [TestCard(id: "u-0", isSafeForLockScreen: false)])]
        )
        let safeFallback = TestCard(id: "fallback-safe", isSafeForLockScreen: true)
        let fallbackEntry = DeckRotationEngine.resolvedEntry(
            snapshot: allUnsafe,
            cursor: nil,
            at: now,
            calendar: cal,
            matching: { $0.isSafeForLockScreen },
            fallback: [safeFallback]
        )
        #expect(fallbackEntry?.item == safeFallback)
        #expect(fallbackEntry?.canGoBack == false)
        #expect(fallbackEntry?.canGoNext == false)

        // Content safety invariant: when NO snapshot OR fallback items match predicate, return nil (never bypass predicate!)
        let unsafeFallback = TestCard(id: "fallback-unsafe", isSafeForLockScreen: false)
        let rejectedWithSnapshot = DeckRotationEngine.resolvedEntry(
            snapshot: allUnsafe,
            cursor: nil,
            at: now,
            calendar: cal,
            matching: { $0.isSafeForLockScreen },
            fallback: [unsafeFallback]
        )
        #expect(rejectedWithSnapshot == nil)

        let rejectedColdStart = DeckRotationEngine.resolvedEntry(
            snapshot: nil,
            cursor: nil,
            at: now,
            calendar: cal,
            matching: { $0.isSafeForLockScreen },
            fallback: [unsafeFallback]
        )
        #expect(rejectedColdStart == nil)
    }

    @Test("Cold start with nil snapshot uses fallback array seamlessly for rendering, stepping, and timeline")
    func coldStartFallbackSeamlessSupport() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let day1 = makeDate(year: 2026, month: 6, day: 1, hour: 9)
        let day2 = makeDate(year: 2026, month: 6, day: 2, hour: 9)
        let fallback = [TestCard(id: "fb-0"), TestCard(id: "fb-1"), TestCard(id: "fb-2")]

        let initial = DeckRotationEngine.resolvedEntry(
            snapshot: nil,
            cursor: nil,
            at: day1,
            calendar: cal,
            fallback: fallback
        )
        #expect(initial?.item.id == "fb-0")
        #expect(initial?.canGoNext == true)

        let stepped = DeckRotationEngine.stepNext(
            snapshot: nil,
            cursor: nil,
            now: day1,
            calendar: cal,
            fallback: fallback
        )
        #expect(stepped?.generationId == "fallback")
        #expect(stepped?.currentItemId == "fb-1")

        let afterStep = DeckRotationEngine.resolvedEntry(
            snapshot: nil,
            cursor: stepped,
            at: day1,
            calendar: cal,
            fallback: fallback
        )
        #expect(afterStep?.item.id == "fb-1")

        let nextDay = DeckRotationEngine.resolvedEntry(
            snapshot: nil,
            cursor: stepped,
            at: day2,
            calendar: cal,
            fallback: fallback
        )
        #expect(nextDay?.item.id == "fb-2")

        let timeline = DeckRotationEngine.buildTimeline(
            snapshot: nil,
            cursor: nil,
            from: day1,
            daysAhead: 5,
            calendar: cal,
            fallback: fallback
        )
        #expect(timeline.map(\.item.id) == ["fb-0", "fb-1", "fb-2", "fb-0", "fb-1"])
    }

    @Test("14-day timeline generates sequential midnight entries, preserves Day 0 ephemeral flags, and clears Days 1..13")
    func fourteenDayTimelineAndNextRefreshDate() {
        let laCal = makeCalendar(timeZoneIdentifier: "America/Los_Angeles")
        // Crosses DST spring-forward on 2026-03-08!
        let startDate = makeDate(year: 2026, month: 3, day: 5, hour: 14, minute: 30, timeZoneIdentifier: "America/Los_Angeles")
        let cards = (0..<20).map { TestCard(id: "c-\($0)") }
        let snap = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: startDate,
            decks: ["default": ScopedDeck(startIndex: 0, items: cards)]
        )

        let cursor = DeckRotationEngine.setEphemeralFlag("revealed", value: true, snapshot: snap, cursor: nil, now: startDate, calendar: laCal)
        let timeline = DeckRotationEngine.buildTimeline(
            snapshot: snap,
            cursor: cursor,
            from: startDate,
            daysAhead: 14,
            calendar: laCal
        )

        #expect(timeline.count == 14)
        #expect(timeline[0].date == startDate)
        #expect(timeline[0].day == LocalDay(year: 2026, month: 3, day: 5))
        #expect(timeline[0].item.id == "c-0")
        #expect(timeline[0].ephemeralFlags["revealed"] == true)

        for i in 1..<14 {
            let expectedDay = LocalDay(year: 2026, month: 3, day: 5).adding(days: i)
            #expect(timeline[i].day == expectedDay)
            #expect(timeline[i].date == expectedDay.startOfDay(in: laCal))
            #expect(timeline[i].item.id == "c-\(i)")
            #expect(timeline[i].ephemeralFlags.isEmpty)
        }

        let nextRefresh = DeckRotationEngine.nextRefreshDate(after: startDate, calendar: laCal)
        #expect(nextRefresh == LocalDay(year: 2026, month: 3, day: 6).startOfDay(in: laCal))
        #expect(nextRefresh == timeline[1].date)
    }

    @Test("togglePersistentFlag works on cold start and preserves existing cursor anchorDay/metadata when snapshot is nil")
    func togglePersistentFlagBehavior() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let day1 = LocalDay(year: 2026, month: 6, day: 1)
        let day5Date = makeDate(year: 2026, month: 6, day: 5, hour: 10)

        let toggledOn = DeckRotationEngine.togglePersistentFlag(
            "showTranslation",
            snapshot: nil as DeckSnapshot<TestCard>?,
            cursor: nil,
            now: day5Date,
            calendar: cal
        )
        #expect(toggledOn.persistentFlags["showTranslation"] == true)
        #expect(toggledOn.anchorDay == LocalDay(year: 2026, month: 6, day: 5))

        // With an existing cursor from Day 1 and a transiently nil snapshot on Day 5,
        // mutating persistent flags MUST preserve anchorDay, generationId, baseIndex, currentItemId, and ephemeralFlags.
        let existingCursor = DeckCursorState(
            generationId: "gen-1",
            baseIndex: 4,
            anchorDay: day1,
            currentItemId: "card-4",
            recentlySeenIds: ["card-0", "card-1"],
            ephemeralFlags: ["revealed": true],
            persistentFlags: ["compact": false]
        )
        let updated = DeckRotationEngine.setPersistentFlag(
            "compact",
            value: true,
            snapshot: nil as DeckSnapshot<TestCard>?,
            cursor: existingCursor,
            now: day5Date,
            calendar: cal
        )
        #expect(updated.persistentFlags["compact"] == true)
        #expect(updated.anchorDay == day1)
        #expect(updated.generationId == "gen-1")
        #expect(updated.baseIndex == 4)
        #expect(updated.currentItemId == "card-4")
        #expect(updated.ephemeralFlags == ["revealed": true])
        #expect(updated.recentlySeenIds == ["card-0", "card-1"])
    }
}
