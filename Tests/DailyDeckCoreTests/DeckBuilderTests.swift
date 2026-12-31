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

    @Test("reconcileConcurrentStep promotes user-tapped item present in deck or fetched via refreshItem")
    func reconcileConcurrentStepCases() {
        let day = LocalDay(year: 2026, month: 6, day: 1)
        let deck = ScopedDeck(
            startIndex: 1,
            items: [TestCard(id: "h-0"), TestCard(id: "cur"), TestCard(id: "next-1"), TestCard(id: "next-2")]
        )
        let preCursor = DeckCursorState(generationId: "gen-1", baseIndex: 1, anchorDay: day, currentItemId: "cur")

        // 1. No concurrent change -> deck unchanged
        let unchanged = DeckBuilder.reconcileConcurrentStep(
            deck: deck,
            preBuildCursor: preCursor,
            postBuildCursor: preCursor
        )
        #expect(unchanged == deck)

        // 2. User tapped Next to "next-1" (already in deck) -> startIndex moves to 2
        let postInDeck = DeckCursorState(generationId: "gen-1", baseIndex: 2, anchorDay: day, currentItemId: "next-1")
        let promotedInDeck = DeckBuilder.reconcileConcurrentStep(
            deck: deck,
            preBuildCursor: preCursor,
            postBuildCursor: postInDeck
        )
        #expect(promotedInDeck.startIndex == 2)
        #expect(promotedInDeck.items[promotedInDeck.startIndex].id == "next-1")

        // 3. User tapped Next to "external-99" (not in deck, returned by refreshItem) -> inserted at startIndex
        let postExternal = DeckCursorState(generationId: "gen-1", baseIndex: 5, anchorDay: day, currentItemId: "external-99")
        let promotedExternal = DeckBuilder.reconcileConcurrentStep(
            deck: deck,
            preBuildCursor: preCursor,
            postBuildCursor: postExternal,
            refreshItem: { id in id == "external-99" ? TestCard(id: "external-99", title: "Refreshed 99") : nil }
        )
        #expect(promotedExternal.startIndex == 1)
        #expect(promotedExternal.items[1].id == "external-99")
        #expect(promotedExternal.items.count == 5)

        // 4. User tapped item that was deleted (isStillValid == false) -> falls back to rebuilt deck
        let invalidExternal = DeckBuilder.reconcileConcurrentStep(
            deck: deck,
            preBuildCursor: preCursor,
            postBuildCursor: postExternal,
            refreshItem: { id in TestCard(id: id) },
            isStillValid: { $0.id != "external-99" }
        )
        #expect(invalidExternal == deck)
    }
}
