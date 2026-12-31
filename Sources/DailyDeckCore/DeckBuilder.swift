import Foundation

/// A weighted pool of candidate items for weighted round-robin deck construction.
public struct DeckBucket<Item: Identifiable & Sendable>: Sendable where Item.ID == String {
    public let weight: Int
    public let items: [Item]

    public init(weight: Int, items: [Item]) {
        self.weight = weight
        self.items = items
    }
}

/// Builds continuity-preserving, deduplicated, weighted round-robin decks and reconciles
/// concurrent interactive steps made while an asynchronous deck rebuild was in flight.
public enum DeckBuilder {
    private struct BucketQueue<Item> {
        let weight: Int
        let items: [Item]
        var offset: Int = 0
    }

    /// Builds a `ScopedDeck` using `SystemRandomNumberGenerator`.
    public static func buildDeck<Item: Codable & Identifiable & Equatable & Sendable>(
        buckets: [DeckBucket<Item>],
        previousSnapshot: DeckSnapshot<Item>? = nil,
        previousCursor: DeckCursorState? = nil,
        scope: String = DeckSnapshot<Item>.defaultScope,
        now: Date = Date(),
        calendar: Calendar = .current,
        maxCount: Int = 60,
        maxHistory: Int = 10,
        dedupKey: (Item) -> String = { $0.id },
        refreshItem: (Item) -> Item? = { $0 },
        isStillValid: (Item) -> Bool = { _ in true }
    ) -> ScopedDeck<Item> {
        var rng = SystemRandomNumberGenerator()
        return buildDeck(
            buckets: buckets,
            previousSnapshot: previousSnapshot,
            previousCursor: previousCursor,
            scope: scope,
            now: now,
            calendar: calendar,
            maxCount: maxCount,
            maxHistory: maxHistory,
            dedupKey: dedupKey,
            refreshItem: refreshItem,
            isStillValid: isStillValid,
            using: &rng
        )
    }

    /// Builds a `ScopedDeck` using an injectable random number generator for deterministic testing.
    public static func buildDeck<Item: Codable & Identifiable & Equatable & Sendable, RNG: RandomNumberGenerator>(
        buckets: [DeckBucket<Item>],
        previousSnapshot: DeckSnapshot<Item>? = nil,
        previousCursor: DeckCursorState? = nil,
        scope: String = DeckSnapshot<Item>.defaultScope,
        now: Date = Date(),
        calendar: Calendar = .current,
        maxCount: Int = 60,
        maxHistory: Int = 10,
        dedupKey: (Item) -> String = { $0.id },
        refreshItem: (Item) -> Item? = { $0 },
        isStillValid: (Item) -> Bool = { _ in true },
        using generator: inout RNG
    ) -> ScopedDeck<Item> {
        guard maxCount > 0 else {
            return ScopedDeck(startIndex: 0, items: [])
        }

        let previousDeck = previousSnapshot?.deck(for: scope)
        let previousCurrentIndex: Int?
        if let previousSnapshot, let previousDeck, !previousDeck.items.isEmpty {
            previousCurrentIndex = DeckRotationEngine.resolvedIndex(
                snapshot: previousSnapshot,
                deck: previousDeck,
                cursor: previousCursor,
                at: now,
                calendar: calendar
            )
        } else {
            previousCurrentIndex = nil
        }

        // Merge explicit recentlySeenIds with passive-read history [0..<previousCurrentIndex]
        // so passive daily readers do not get previously shown cards reshuffled to Day 1.
        var effectiveRecentlySeen = Set(previousCursor?.recentlySeenIds ?? [])
        if let previousDeck, let currentIndex = previousCurrentIndex, currentIndex > 0 {
            for item in previousDeck.items[0..<currentIndex] {
                effectiveRecentlySeen.insert(item.id)
            }
        }

        var usedDedupKeys = Set<String>()

        // Pin the currently displayed item if it still refreshes and remains valid.
        var pinnedItem: Item?
        if let previousDeck,
           let currentIndex = previousCurrentIndex,
           previousDeck.items.indices.contains(currentIndex)
        {
            let rawCurrent = previousDeck.items[currentIndex]
            if let refreshed = refreshItem(rawCurrent), isStillValid(refreshed) {
                pinnedItem = refreshed
                usedDedupKeys.insert(dedupKey(refreshed))
            }
        }

        // Preserve up to `maxHistory` valid, refreshed, deduplicated items prior to the pinned item.
        let historyBudget = max(0, min(maxHistory, maxCount - (pinnedItem != nil ? 1 : 0)))
        var history: [Item] = []
        if historyBudget > 0, let previousDeck, let currentIndex = previousCurrentIndex, currentIndex > 0 {
            let pinnedKey = pinnedItem.map(dedupKey)
            var historyKeys = Set<String>()
            for raw in previousDeck.items[0..<currentIndex] {
                guard let refreshed = refreshItem(raw), isStillValid(refreshed) else { continue }
                let key = dedupKey(refreshed)
                if key == pinnedKey { continue }
                if historyKeys.insert(key).inserted {
                    history.append(refreshed)
                }
            }
            if history.count > historyBudget {
                history = Array(history.suffix(historyBudget))
            }
            for item in history {
                usedDedupKeys.insert(dedupKey(item))
            }
        }

        // Prepare weighted queues: skip weight <= 0, partition into (unseen, seen), shuffle each,
        // concatenate unseen + seen, then perform weighted round-robin interleaving.
        var queues: [BucketQueue<Item>] = []
        queues.reserveCapacity(buckets.count)

        for bucket in buckets {
            guard bucket.weight > 0, !bucket.items.isEmpty else { continue }
            var unseen: [Item] = []
            var seen: [Item] = []
            for item in bucket.items {
                if effectiveRecentlySeen.contains(item.id) {
                    seen.append(item)
                } else {
                    unseen.append(item)
                }
            }
            unseen.shuffle(using: &generator)
            seen.shuffle(using: &generator)
            queues.append(BucketQueue(weight: bucket.weight, items: unseen + seen))
        }

        let upcomingBudget = max(0, maxCount - history.count - (pinnedItem != nil ? 1 : 0))
        var upcoming: [Item] = []
        upcoming.reserveCapacity(upcomingBudget)

        while upcoming.count < upcomingBudget {
            var madeProgress = false
            for i in queues.indices {
                var drawnThisRound = 0
                while drawnThisRound < queues[i].weight
                    && queues[i].offset < queues[i].items.count
                    && upcoming.count < upcomingBudget
                {
                    let candidate = queues[i].items[queues[i].offset]
                    queues[i].offset += 1
                    let key = dedupKey(candidate)
                    if usedDedupKeys.insert(key).inserted {
                        upcoming.append(candidate)
                        drawnThisRound += 1
                        madeProgress = true
                    }
                }
            }
            if !madeProgress {
                break
            }
        }

        if let pinnedItem {
            return ScopedDeck(
                startIndex: history.count,
                items: history + [pinnedItem] + upcoming
            )
        } else if !upcoming.isEmpty {
            return ScopedDeck(
                startIndex: history.count,
                items: history + upcoming
            )
        } else if !history.isEmpty {
            return ScopedDeck(
                startIndex: history.count - 1,
                items: history
            )
        } else {
            return ScopedDeck(startIndex: 0, items: [])
        }
    }

    /// Reconciles an in-flight deck rebuild against a cursor that changed concurrently
    /// (for example, the user tapped Next/Previous in a widget while the host app ran async DB work).
    ///
    /// If `postBuildCursor?.currentItemId` differs from `preBuildCursor?.currentItemId` and that item
    /// is still valid (either already present in `deck.items` or returned by `refreshItem`), promotes it
    /// to `startIndex` so the host app's atomic snapshot write never reverts the user's tap.
    public static func reconcileConcurrentStep<Item: Codable & Identifiable & Equatable & Sendable>(
        deck: ScopedDeck<Item>,
        preBuildCursor: DeckCursorState?,
        postBuildCursor: DeckCursorState?,
        refreshItem: (String) -> Item? = { _ in nil },
        isStillValid: (Item) -> Bool = { _ in true }
    ) -> ScopedDeck<Item> {
        guard let steppedId = postBuildCursor?.currentItemId,
              steppedId != preBuildCursor?.currentItemId
        else {
            return deck
        }

        if let existingIndex = deck.items.firstIndex(where: { $0.id == steppedId }) {
            guard isStillValid(deck.items[existingIndex]) else {
                return deck
            }
            return ScopedDeck(startIndex: existingIndex, items: deck.items)
        }

        guard let refreshed = refreshItem(steppedId), isStillValid(refreshed) else {
            return deck
        }

        var updatedItems = deck.items
        let insertionIndex = deck.clampedStartIndex
        updatedItems.insert(refreshed, at: insertionIndex)
        return ScopedDeck(startIndex: insertionIndex, items: updatedItems)
    }
}
