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
        let previousPosition: DeckRotationEngine.ResolvedPosition?
        if let previousSnapshot, let previousDeck, !previousDeck.items.isEmpty {
            previousPosition = DeckRotationEngine.resolvedPosition(
                snapshot: previousSnapshot,
                deck: previousDeck,
                cursor: previousCursor,
                at: now,
                calendar: calendar
            )
        } else {
            previousPosition = nil
        }

        // Merge explicit recentlySeenIds with history prior to baseIndex plus passively viewed slots
        // (handling modulo wraparound cleanly) so passive daily readers don't get repeats on Day 1.
        var effectiveRecentlySeen = Set(previousCursor?.recentlySeenIds ?? [])
        if let previousDeck, let position = previousPosition {
            let count = previousDeck.items.count
            if position.baseIndex > 0 {
                for item in previousDeck.items[0..<position.baseIndex] {
                    effectiveRecentlySeen.insert(item.id)
                }
            }
            let passiveCount = min(position.daysElapsed, count)
            for offset in 0..<passiveCount {
                let idx = (position.baseIndex + offset) % count
                effectiveRecentlySeen.insert(previousDeck.items[idx].id)
            }
        }

        var usedDedupKeys = Set<String>()

        // Pin the currently displayed item if it still refreshes and remains valid.
        var pinnedItem: Item?
        if let previousDeck,
           let position = previousPosition,
           previousDeck.items.indices.contains(position.currentIndex)
        {
            let rawCurrent = previousDeck.items[position.currentIndex]
            if let refreshed = refreshItem(rawCurrent), isStillValid(refreshed) {
                pinnedItem = refreshed
                usedDedupKeys.insert(dedupKey(refreshed))
            }
        }

        // Preserve up to `maxHistory` valid, refreshed, deduplicated items chronologically prior
        // to the pinned item (accounting for modulo wraparound when baseIndex + daysElapsed >= count).
        let historyBudget = max(0, min(maxHistory, maxCount - (pinnedItem != nil ? 1 : 0)))
        var history: [Item] = []
        if historyBudget > 0, let previousDeck, let position = previousPosition {
            let count = previousDeck.items.count
            let rawHistoryCandidates: [Item]
            if position.baseIndex + position.daysElapsed < count {
                rawHistoryCandidates = position.currentIndex > 0
                    ? Array(previousDeck.items[0..<position.currentIndex])
                    : []
            } else {
                rawHistoryCandidates = Array(previousDeck.items[(position.currentIndex + 1)..<count])
                    + Array(previousDeck.items[0..<position.currentIndex])
            }

            let pinnedKey = pinnedItem.map(dedupKey)
            var historyKeys = Set<String>()
            for raw in rawHistoryCandidates {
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
    /// Preserves clean history/upcoming layout:
    /// - If the stepped item is already in history/pinned (`existingIndex <= clampedStartIndex`),
    ///   updates `startIndex` directly.
    /// - If the stepped item is in upcoming (`existingIndex > clampedStartIndex`), promotes it to
    ///   `clampedStartIndex + 1` so the previously pinned item stays in history and remaining upcoming
    ///   items stay ahead (avoiding tail traps).
    /// - If the stepped item is not in `deck.items` and `refreshItem` yields a valid item, inserts it
    ///   at `clampedStartIndex` on a backward step or `clampedStartIndex + 1` on a forward step.
    public static func reconcileConcurrentStep<Item: Codable & Identifiable & Equatable & Sendable>(
        deck: ScopedDeck<Item>,
        preBuildCursor: DeckCursorState?,
        postBuildCursor: DeckCursorState?,
        refreshItem: (String) -> Item? = { _ in nil },
        isStillValid: (Item) -> Bool = { _ in true }
    ) -> ScopedDeck<Item> {
        guard let postBuildCursor,
              let steppedId = postBuildCursor.currentItemId,
              steppedId != preBuildCursor?.currentItemId
                || postBuildCursor.anchorDay != preBuildCursor?.anchorDay
                || postBuildCursor.baseIndex != preBuildCursor?.baseIndex
        else {
            return deck
        }

        if let existingIndex = deck.items.firstIndex(where: { $0.id == steppedId }) {
            guard isStillValid(deck.items[existingIndex]) else {
                return deck
            }
            let anchor = deck.clampedStartIndex
            if existingIndex <= anchor {
                return ScopedDeck(startIndex: existingIndex, items: deck.items)
            }
            var updatedItems = deck.items
            let promoted = updatedItems.remove(at: existingIndex)
            let targetIndex = anchor + 1
            updatedItems.insert(promoted, at: targetIndex)
            return ScopedDeck(startIndex: targetIndex, items: updatedItems)
        }

        guard let refreshed = refreshItem(steppedId), isStillValid(refreshed) else {
            return deck
        }

        if deck.items.isEmpty {
            return ScopedDeck(startIndex: 0, items: [refreshed])
        }

        let isBackwardStep: Bool
        if let pre = preBuildCursor {
            if postBuildCursor.anchorDay == pre.anchorDay {
                isBackwardStep = postBuildCursor.baseIndex < pre.baseIndex
            } else {
                isBackwardStep = steppedId == pre.currentItemId
            }
        } else {
            isBackwardStep = false
        }

        var updatedItems = deck.items
        let anchor = deck.clampedStartIndex
        let insertionIndex = isBackwardStep ? anchor : anchor + 1
        updatedItems.insert(refreshed, at: insertionIndex)
        return ScopedDeck(startIndex: insertionIndex, items: updatedItems)
    }
}
