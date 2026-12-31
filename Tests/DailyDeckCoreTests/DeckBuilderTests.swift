import Foundation
import Testing
@testable import DailyDeckCore

@Suite("DeckBuilder")
struct DeckBuilderTests {
    @Test("Weighted round-robin interleaves small and huge buckets, skips weight <= 0, and deduplicates globally")
    func weightedInterleavingAndDedup() {
        var rng = SeededGenerator(seed: 42)
        let hugeItems = (0..<2_000).map { TestCard(id: "huge-\($0)", groupKey: "shared-\($0 % 1_000)") }
        let smallItems = (0..<3).map { TestCard(id: "small-\($0)", groupKey: "small-\($0)") }
        let zeroWeightItems = (0..<10).map { TestCard(id: "zero-\($0)") }
        let negativeWeightItems = (0..<10).map { TestCard(id: "neg-\($0)") }

        let deck = DeckBuilder.buildDeck(
            buckets: [
                DeckBucket(weight: 2, items: hugeItems),
                DeckBucket(weight: 1, items: smallItems),
                DeckBucket(weight: 0, items: zeroWeightItems),
                DeckBucket(weight: -3, items: negativeWeightItems)
            ],
            maxCount: 20,
            dedupKey: { $0.groupKey },
            using: &rng
        )

        #expect(deck.startIndex == 0)
        #expect(deck.items.count == 20)

        // Zero and negative weights are excluded
        #expect(deck.items.allSatisfy { !$0.id.hasPrefix("zero-") && !$0.id.hasPrefix("neg-") })

        // Global dedupKey uniqueness holds
        let uniqueKeys = Set(deck.items.map(\.groupKey))
        #expect(uniqueKeys.count == deck.items.count)

        // First 3 rounds (9 items): 2 huge, 1 small, 2 huge, 1 small, 2 huge, 1 small
        let firstNineIsSmall = deck.items.prefix(9).map { $0.id.hasPrefix("small-") }
        #expect(firstNineIsSmall == [false, false, true, false, false, true, false, false, true])

        // Remaining 11 items come smoothly from the huge bucket after small is exhausted
        let remainingIsHuge = deck.items.dropFirst(9).allSatisfy { $0.id.hasPrefix("huge-") }
        #expect(remainingIsHuge)
    }

    @Test("Passive-reader seen tracking prevents passively viewed cards from reshuffling ahead of unseen cards")
    func passiveReaderSeenTracking() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let day1 = makeDate(year: 2026, month: 6, day: 1, hour: 9)
        let day5 = makeDate(year: 2026, month: 6, day: 5, hour: 9)

        // Day 1 snapshot with 6 cards; user never taps any button (cursor == nil)
        let initialCards = (0..<6).map { TestCard(id: "c-\($0)") }
        let previousSnapshot = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: day1,
            decks: ["default": ScopedDeck(startIndex: 0, items: initialCards)]
        )

        // On Day 5 (daysElapsed == 4), current card is c-4; c-0..c-3 were passively viewed.
        // Rebuild with maxHistory = 0 so c-0..c-3 are eligible for upcoming ONLY as "seen" items,
        // while brand new unseen cards u-0..u-4 must appear BEFORE c-0..c-3.
        let unseenCards = (0..<5).map { TestCard(id: "u-\($0)") }
        var rng = SeededGenerator(seed: 99)

        let rebuilt = DeckBuilder.buildDeck(
            buckets: [DeckBucket(weight: 1, items: initialCards + unseenCards)],
            previousSnapshot: previousSnapshot,
            previousCursor: nil,
            now: day5,
            calendar: cal,
            maxCount: 15,
            maxHistory: 0,
            using: &rng
        )

        #expect(rebuilt.startIndex == 0)
        #expect(rebuilt.items.first?.id == "c-4") // Day 5 pinned card

        let upcomingIds = rebuilt.items.dropFirst().map(\.id)
        // c-5 and u-0..u-4 (6 unseen items total) must all precede passively-seen c-0..c-3
        let firstSixUpcoming = Set(upcomingIds.prefix(6))
        #expect(firstSixUpcoming == Set(["c-5", "u-0", "u-1", "u-2", "u-3", "u-4"]))
        let lastFourUpcoming = Set(upcomingIds.suffix(4))
        #expect(lastFourUpcoming == Set(["c-0", "c-1", "c-2", "c-3"]))
    }

    @Test("Preserves suffix(maxHistory) refreshed valid history items and pins refreshed current item")
    func suffixMaxHistoryAndRefresh() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let day1 = makeDate(year: 2026, month: 6, day: 1, hour: 9)
        let day16 = makeDate(year: 2026, month: 6, day: 16, hour: 9) // 15 days elapsed -> index 15

        let oldItems = (0..<20).map { TestCard(id: "card-\($0)", title: "Old \($0)") }
        let prevSnapshot = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: day1,
            decks: ["default": ScopedDeck(startIndex: 0, items: oldItems)]
        )

        // Mark card-13 as deleted (invalid), refresh all remaining titles to "Fresh N"
        var rng = SeededGenerator(seed: 7)
        let rebuilt = DeckBuilder.buildDeck(
            buckets: [DeckBucket(weight: 1, items: (20..<30).map { TestCard(id: "card-\($0)", title: "Fresh \($0)") })],
            previousSnapshot: prevSnapshot,
            previousCursor: nil,
            now: day16,
            calendar: cal,
            maxCount: 30,
            maxHistory: 4,
            refreshItem: { old in
                if old.id == "card-13" { return nil }
                return TestCard(id: old.id, title: old.title.replacingOccurrences(of: "Old", with: "Fresh"))
            },
            isStillValid: { $0.id != "card-11" },
            using: &rng
        )

        // Previous current index is 15 (card-15). History before 15 has 0..14 minus invalid 11 and deleted 13.
        // Suffix(4) of [0..10, 12, 14] is [card-9, card-10, card-12, card-14].
        #expect(rebuilt.startIndex == 4)
        let history = Array(rebuilt.items[0..<4])
        #expect(history.map(\.id) == ["card-9", "card-10", "card-12", "card-14"])
        #expect(history.allSatisfy { $0.title.hasPrefix("Fresh ") })

        let pinned = rebuilt.items[rebuilt.startIndex]
        #expect(pinned.id == "card-15")
        #expect(pinned.title == "Fresh 15")
    }

    @Test("Wrapped passive rotation preserves chronological history and marks all wrapped passive cards as seen")
    func wrappedPassiveHistoryAndSeenTracking() {
        let cal = makeCalendar(timeZoneIdentifier: "UTC")
        let day1 = makeDate(year: 2026, month: 6, day: 1, hour: 9)
        // 5-card deck, 6 days elapsed -> wrapped around to index (0 + 6) % 5 = 1 (c-1).
        // Chronological passive order before today's c-1: c-2, c-3, c-4, c-0.
        let day7 = makeDate(year: 2026, month: 6, day: 7, hour: 9)

        let oldCards = (0..<5).map { TestCard(id: "c-\($0)") }
        let prevSnapshot = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: day1,
            decks: ["default": ScopedDeck(startIndex: 0, items: oldCards)]
        )
        let freshCards = (0..<3).map { TestCard(id: "fresh-\($0)") }

        var rng = SeededGenerator(seed: 123)
        let rebuilt = DeckBuilder.buildDeck(
            buckets: [DeckBucket(weight: 1, items: oldCards + freshCards)],
            previousSnapshot: prevSnapshot,
            previousCursor: nil,
            now: day7,
            calendar: cal,
            maxCount: 10,
            maxHistory: 2,
            using: &rng
        )

        // Most recent 2 items chronologically before c-1 are [c-4, c-0]
        #expect(rebuilt.startIndex == 2)
        #expect(Array(rebuilt.items[0..<2]).map(\.id) == ["c-4", "c-0"])
        #expect(rebuilt.items[2].id == "c-1")

        // Upcoming: all 3 unseen fresh cards must appear BEFORE wrapped passively-seen c-2 and c-3
        let upcomingIds = Array(rebuilt.items[3...]).map(\.id)
        #expect(Set(upcomingIds.prefix(3)) == Set(["fresh-0", "fresh-1", "fresh-2"]))
        #expect(Set(upcomingIds.suffix(2)) == Set(["c-2", "c-3"]))
    }

    @Test("reconcileConcurrentStep promotes tail upcoming items without tail trap and handles forward/backward/cross-day steps")
    func reconcileConcurrentStepCases() {
        let day1 = LocalDay(year: 2026, month: 6, day: 1)
        let day2 = LocalDay(year: 2026, month: 6, day: 2)
        let deck = ScopedDeck(
            startIndex: 1,
            items: [TestCard(id: "h-0"), TestCard(id: "cur"), TestCard(id: "next-1"), TestCard(id: "next-2"), TestCard(id: "tail")]
        )
        let preCursor = DeckCursorState(generationId: "gen-1", baseIndex: 1, anchorDay: day1, currentItemId: "cur")

        // 1. No concurrent change -> deck unchanged
        let unchanged = DeckBuilder.reconcileConcurrentStep(
            deck: deck,
            preBuildCursor: preCursor,
            postBuildCursor: preCursor
        )
        #expect(unchanged == deck)

        // 2. User tapped Next to "tail" (which landed at index 4 in rebuilt deck) ->
        // promoted to startIndex + 1 (index 2), preserving "cur" in history and next-1/next-2 ahead!
        let postTail = DeckCursorState(generationId: "gen-1", baseIndex: 2, anchorDay: day1, currentItemId: "tail")
        let promotedTail = DeckBuilder.reconcileConcurrentStep(
            deck: deck,
            preBuildCursor: preCursor,
            postBuildCursor: postTail
        )
        #expect(promotedTail.startIndex == 2)
        #expect(promotedTail.items.map(\.id) == ["h-0", "cur", "tail", "next-1", "next-2"])

        // 3. User tapped Next to "external-99" (not in deck, forward step) -> inserted at startIndex + 1
        // so skipped "cur" stays in history rather than tomorrow's slot!
        let postExternalForward = DeckCursorState(generationId: "gen-1", baseIndex: 2, anchorDay: day1, currentItemId: "external-99")
        let promotedForward = DeckBuilder.reconcileConcurrentStep(
            deck: deck,
            preBuildCursor: preCursor,
            postBuildCursor: postExternalForward,
            refreshItem: { id in id == "external-99" ? TestCard(id: "external-99", title: "Refreshed 99") : nil }
        )
        #expect(promotedForward.startIndex == 2)
        #expect(promotedForward.items.map(\.id) == ["h-0", "cur", "external-99", "next-1", "next-2", "tail"])

        // 4. Same-day stepPrevious to "external-back" (not in deck) -> inserted at startIndex
        // so "cur" shifts to startIndex + 1 (tomorrow/next slot)
        let postExternalBack = DeckCursorState(generationId: "gen-1", baseIndex: 0, anchorDay: day1, currentItemId: "external-back")
        let promotedBack = DeckBuilder.reconcileConcurrentStep(
            deck: deck,
            preBuildCursor: preCursor,
            postBuildCursor: postExternalBack,
            refreshItem: { id in id == "external-back" ? TestCard(id: "external-back") : nil }
        )
        #expect(promotedBack.startIndex == 1)
        #expect(promotedBack.items.map(\.id) == ["h-0", "external-back", "cur", "next-1", "next-2", "tail"])

        // 5. Cross-day stepPrevious back to yesterday's card (same currentItemId as preBuildCursor, anchorDay changed day1 -> day2):
        // Case 5a: yesterday's card is in history at index 0 -> moves startIndex to 0
        let day2Deck = ScopedDeck(
            startIndex: 1,
            items: [TestCard(id: "cur"), TestCard(id: "day2-card"), TestCard(id: "day3-card")]
        )
        let postCrossDayBack = DeckCursorState(generationId: "gen-1", baseIndex: 1, anchorDay: day2, currentItemId: "cur")
        let reconciledCrossDayInHistory = DeckBuilder.reconcileConcurrentStep(
            deck: day2Deck,
            preBuildCursor: preCursor,
            postBuildCursor: postCrossDayBack
        )
        #expect(reconciledCrossDayInHistory.startIndex == 0)
        #expect(reconciledCrossDayInHistory.items[0].id == "cur")

        // Case 5b: yesterday's card was dropped from day2Deck, refreshed via refreshItem -> inserted at startIndex (backward step)
        let day2DeckWithoutCur = ScopedDeck(
            startIndex: 0,
            items: [TestCard(id: "day2-card"), TestCard(id: "day3-card")]
        )
        let reconciledCrossDayRefreshed = DeckBuilder.reconcileConcurrentStep(
            deck: day2DeckWithoutCur,
            preBuildCursor: preCursor,
            postBuildCursor: postCrossDayBack,
            refreshItem: { id in id == "cur" ? TestCard(id: "cur") : nil }
        )
        #expect(reconciledCrossDayRefreshed.startIndex == 0)
        #expect(reconciledCrossDayRefreshed.items.map(\.id) == ["cur", "day2-card", "day3-card"])

        // 6. User tapped item that was deleted (isStillValid == false) -> falls back to rebuilt deck
        let invalidExternal = DeckBuilder.reconcileConcurrentStep(
            deck: deck,
            preBuildCursor: preCursor,
            postBuildCursor: postExternalForward,
            refreshItem: { id in TestCard(id: id) },
            isStillValid: { $0.id != "external-99" }
        )
        #expect(invalidExternal == deck)
    }
}
