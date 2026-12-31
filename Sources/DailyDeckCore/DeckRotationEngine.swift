import Foundation

/// Pure DST-proof daily rotation, timeline generation, and interactive stepping engine.
public enum DeckRotationEngine {
    /// Detailed civil-day delta between an anchor day and a target day.
    public struct ElapsedDayStatus: Equatable, Sendable {
        public let rawDays: Int
        public let effectiveDays: Int
        public let isClockRollback: Bool

        public init(rawDays: Int, effectiveDays: Int, isClockRollback: Bool) {
            self.rawDays = rawDays
            self.effectiveDays = effectiveDays
            self.isClockRollback = isClockRollback
        }
    }

    /// Computes civil-day delta details between `anchorDay` and `currentDay`.
    /// - `effectiveDays` clamps negative deltas to `0`.
    /// - `isClockRollback` is `true` when `rawDays < -1` (distinguishing real clock rollbacks
    ///   from legitimate `-1` day shifts during westward travel across time zones).
    public static func dayDelta(from anchorDay: LocalDay, to currentDay: LocalDay) -> ElapsedDayStatus {
        let raw = anchorDay.daysUntil(currentDay)
        return ElapsedDayStatus(
            rawDays: raw,
            effectiveDays: raw >= 0 ? raw : 0,
            isClockRollback: raw < -1
        )
    }

    /// Returns `max(0, anchorDay.daysUntil(currentDay))`.
    public static func effectiveDaysElapsed(from anchorDay: LocalDay, to currentDay: LocalDay) -> Int {
        dayDelta(from: anchorDay, to: currentDay).effectiveDays
    }

    /// Returns `true` when `currentDay` is more than 1 civil day behind `anchorDay` (`raw < -1`),
    /// indicating a system clock rollback rather than westward travel.
    public static func isClockRollback(from anchorDay: LocalDay, to currentDay: LocalDay) -> Bool {
        dayDelta(from: anchorDay, to: currentDay).isClockRollback
    }

    /// Returns the next local midnight (or earliest valid instant of tomorrow on midnight-DST days).
    public static func nextRefreshDate(after date: Date, calendar: Calendar = .current) -> Date {
        let today = LocalDay(date: date, calendar: calendar)
        return today.adding(days: 1).startOfDay(in: calendar)
    }

    /// Resolves the widget entry at `date` without mutating any persisted cursor state.
    public static func resolvedEntry<Item: Codable & Identifiable & Equatable & Sendable>(
        snapshot: DeckSnapshot<Item>?,
        scope: String = DeckSnapshot<Item>.defaultScope,
        cursor: DeckCursorState?,
        at date: Date = Date(),
        calendar: Calendar = .current,
        stepMode: DeckStepMode = .linear,
        matching: ((Item) -> Bool)? = nil,
        fallback: [Item] = []
    ) -> DeckTimelineEntry<Item>? {
        let today = LocalDay(date: date, calendar: calendar)

        guard let effectiveSnapshot = resolveEffectiveSnapshot(
            snapshot: snapshot,
            scope: scope,
            fallback: fallback,
            referenceDate: date
        ),
        let deck = effectiveSnapshot.deck(for: scope),
        !deck.items.isEmpty
        else {
            return nil
        }

        let count = deck.items.count
        let reconciled = reconcile(
            snapshot: effectiveSnapshot,
            deck: deck,
            cursor: cursor,
            today: today,
            calendar: calendar
        )
        let daysElapsed = effectiveDaysElapsed(from: reconciled.anchorDay, to: today)
        let rawIndex = positiveModulo(reconciled.baseIndex + daysElapsed, count)

        let matchedIndex: Int?
        if let matching {
            var found: Int?
            for offset in 0..<count {
                let candidateIndex = (rawIndex + offset) % count
                if matching(deck.items[candidateIndex]) {
                    found = candidateIndex
                    break
                }
            }
            matchedIndex = found
        } else {
            matchedIndex = rawIndex
        }

        guard let resolvedIndex = matchedIndex else {
            // Predicate excluded every item in the snapshot; fall back safely without corrupting indices.
            let fallbackItem: Item?
            if let matching {
                fallbackItem = fallback.first(where: matching) ?? fallback.first
            } else {
                fallbackItem = fallback.first
            }
            guard let fallbackItem else { return nil }
            return DeckTimelineEntry(
                date: date,
                day: today,
                index: 0,
                item: fallbackItem,
                canGoBack: false,
                canGoNext: false,
                ephemeralFlags: [:],
                persistentFlags: cursor?.persistentFlags ?? [:]
            )
        }

        let item = deck.items[resolvedIndex]

        // Morning spoiler prevention: ephemeral flags are ONLY returned when daysElapsed == 0
        // AND the cursor still refers to the same generation/item.
        let resolvedEphemeralFlags: [String: Bool]
        if let cursor, daysElapsed == 0 {
            let generationOrItemMatches = cursor.generationId == effectiveSnapshot.generationId
                || cursor.currentItemId == item.id
            let targetItemStillMatches: Bool
            if let cursorItemId = cursor.currentItemId {
                targetItemStillMatches = cursorItemId == item.id
            } else {
                targetItemStillMatches = resolvedIndex == rawIndex
            }
            if generationOrItemMatches && targetItemStillMatches {
                resolvedEphemeralFlags = cursor.ephemeralFlags
            } else {
                resolvedEphemeralFlags = [:]
            }
        } else {
            resolvedEphemeralFlags = [:]
        }

        let canGoBack: Bool
        let canGoNext: Bool
        switch stepMode {
        case .linear:
            canGoBack = resolvedIndex > 0
            canGoNext = resolvedIndex < count - 1
        case .circular:
            canGoBack = count > 1
            canGoNext = count > 1
        }

        return DeckTimelineEntry(
            date: date,
            day: today,
            index: resolvedIndex,
            item: item,
            canGoBack: canGoBack,
            canGoNext: canGoNext,
            ephemeralFlags: resolvedEphemeralFlags,
            persistentFlags: cursor?.persistentFlags ?? [:]
        )
    }

    /// Builds a multi-day WidgetKit timeline starting at `startDate`, advancing cleanly at each local midnight.
    public static func buildTimeline<Item: Codable & Identifiable & Equatable & Sendable>(
        snapshot: DeckSnapshot<Item>?,
        scope: String = DeckSnapshot<Item>.defaultScope,
        cursor: DeckCursorState?,
        from startDate: Date = Date(),
        daysAhead: Int = 14,
        calendar: Calendar = .current,
        stepMode: DeckStepMode = .linear,
        matching: ((Item) -> Bool)? = nil,
        fallback: [Item] = []
    ) -> [DeckTimelineEntry<Item>] {
        guard daysAhead > 0 else { return [] }

        guard let effectiveSnapshot = resolveEffectiveSnapshot(
            snapshot: snapshot,
            scope: scope,
            fallback: fallback,
            referenceDate: startDate
        ),
        let deck = effectiveSnapshot.deck(for: scope),
        !deck.items.isEmpty
        else {
            return []
        }

        let startDay = LocalDay(date: startDate, calendar: calendar)
        var effectiveCursor = cursor

        // If the persisted cursor's anchorDay is in the future by > 1 day (clock rollback),
        // re-anchor the in-memory timeline cursor to `startDay` so future days don't freeze.
        if let existing = cursor {
            let reconciled = reconcile(
                snapshot: effectiveSnapshot,
                deck: deck,
                cursor: existing,
                today: startDay,
                calendar: calendar
            )
            if isClockRollback(from: reconciled.anchorDay, to: startDay) {
                var healed = existing
                healed.generationId = effectiveSnapshot.generationId
                healed.baseIndex = reconciled.baseIndex
                healed.anchorDay = startDay
                effectiveCursor = healed
            }
        }

        var entries: [DeckTimelineEntry<Item>] = []
        entries.reserveCapacity(daysAhead)

        for offset in 0..<daysAhead {
            let entryDate: Date = offset == 0
                ? startDate
                : startDay.adding(days: offset).startOfDay(in: calendar)
            if let entry = resolvedEntry(
                snapshot: effectiveSnapshot,
                scope: scope,
                cursor: effectiveCursor,
                at: entryDate,
                calendar: calendar,
                stepMode: stepMode,
                matching: matching,
                fallback: fallback
            ) {
                entries.append(entry)
            }
        }

        return entries
    }

    // MARK: - Interactive Cursor Mutations

    /// Advances the cursor to the next card, resetting `ephemeralFlags`, caching the departing card's
    /// ephemeral state for `stepPrevious`, and recording seen IDs.
    public static func stepNext<Item: Codable & Identifiable & Equatable & Sendable>(
        snapshot: DeckSnapshot<Item>?,
        scope: String = DeckSnapshot<Item>.defaultScope,
        cursor: DeckCursorState?,
        now: Date = Date(),
        calendar: Calendar = .current,
        stepMode: DeckStepMode = .linear,
        fallback: [Item] = [],
        maxRecentlySeen: Int = DeckCursorState.defaultMaxRecentlySeen,
        maxRecentEphemeralFlags: Int = DeckCursorState.defaultMaxRecentEphemeralFlags
    ) -> DeckCursorState? {
        guard let effectiveSnapshot = resolveEffectiveSnapshot(
            snapshot: snapshot,
            scope: scope,
            fallback: fallback,
            referenceDate: now
        ),
        let deck = effectiveSnapshot.deck(for: scope),
        !deck.items.isEmpty
        else {
            return cursor
        }

        let today = LocalDay(date: now, calendar: calendar)
        let count = deck.items.count
        let reconciled = reconcile(
            snapshot: effectiveSnapshot,
            deck: deck,
            cursor: cursor,
            today: today,
            calendar: calendar
        )
        let daysElapsed = effectiveDaysElapsed(from: reconciled.anchorDay, to: today)
        let currentIndex = positiveModulo(reconciled.baseIndex + daysElapsed, count)
        let currentItem = deck.items[currentIndex]

        let activeEphemeral = activeEphemeralFlags(
            cursor: cursor,
            snapshotGenerationId: effectiveSnapshot.generationId,
            currentItemId: currentItem.id,
            daysElapsed: daysElapsed
        )

        let nextIndex: Int
        switch stepMode {
        case .linear:
            nextIndex = min(currentIndex + 1, count - 1)
        case .circular:
            nextIndex = count > 1 ? (currentIndex + 1) % count : currentIndex
        }

        var updated = baseCursor(
            from: cursor,
            generationId: effectiveSnapshot.generationId,
            baseIndex: nextIndex,
            anchorDay: today,
            currentItemId: deck.items[nextIndex].id
        )

        if nextIndex == currentIndex {
            updated.ephemeralFlags = activeEphemeral
            return updated
        }

        // Preserve departing card's ephemeral flags for stepPrevious restoration.
        updated.recordEphemeralFlags(activeEphemeral, for: currentItem.id, maxCount: maxRecentEphemeralFlags)

        // Record passively-viewed days plus departing card as recently seen.
        let passiveSpan = min(daysElapsed, count - 1)
        for d in 0...passiveSpan {
            let idx = positiveModulo(reconciled.baseIndex + d, count)
            updated.recordRecentlySeen(deck.items[idx].id, maxCount: maxRecentlySeen)
        }

        // Reset ephemeral flags on stepNext.
        updated.ephemeralFlags = [:]
        return updated
    }

    /// Moves the cursor to the previous card, restoring that card's cached ephemeral flags if available.
    public static func stepPrevious<Item: Codable & Identifiable & Equatable & Sendable>(
        snapshot: DeckSnapshot<Item>?,
        scope: String = DeckSnapshot<Item>.defaultScope,
        cursor: DeckCursorState?,
        now: Date = Date(),
        calendar: Calendar = .current,
        stepMode: DeckStepMode = .linear,
        fallback: [Item] = [],
        maxRecentEphemeralFlags: Int = DeckCursorState.defaultMaxRecentEphemeralFlags
    ) -> DeckCursorState? {
        guard let effectiveSnapshot = resolveEffectiveSnapshot(
            snapshot: snapshot,
            scope: scope,
            fallback: fallback,
            referenceDate: now
        ),
        let deck = effectiveSnapshot.deck(for: scope),
        !deck.items.isEmpty
        else {
            return cursor
        }

        let today = LocalDay(date: now, calendar: calendar)
        let count = deck.items.count
        let reconciled = reconcile(
            snapshot: effectiveSnapshot,
            deck: deck,
            cursor: cursor,
            today: today,
            calendar: calendar
        )
        let daysElapsed = effectiveDaysElapsed(from: reconciled.anchorDay, to: today)
        let currentIndex = positiveModulo(reconciled.baseIndex + daysElapsed, count)
        let currentItem = deck.items[currentIndex]

        let activeEphemeral = activeEphemeralFlags(
            cursor: cursor,
            snapshotGenerationId: effectiveSnapshot.generationId,
            currentItemId: currentItem.id,
            daysElapsed: daysElapsed
        )

        let previousIndex: Int
        switch stepMode {
        case .linear:
            previousIndex = max(currentIndex - 1, 0)
        case .circular:
            previousIndex = count > 1 ? (currentIndex - 1 + count) % count : currentIndex
        }

        let targetItem = deck.items[previousIndex]
        var updated = baseCursor(
            from: cursor,
            generationId: effectiveSnapshot.generationId,
            baseIndex: previousIndex,
            anchorDay: today,
            currentItemId: targetItem.id
        )

        if previousIndex == currentIndex {
            updated.ephemeralFlags = activeEphemeral
            return updated
        }

        updated.recordEphemeralFlags(activeEphemeral, for: currentItem.id, maxCount: maxRecentEphemeralFlags)
        updated.ephemeralFlags = updated.recentEphemeralFlags[targetItem.id] ?? [:]
        return updated
    }

    /// Sets an ephemeral flag on the currently displayed card.
    public static func setEphemeralFlag<Item: Codable & Identifiable & Equatable & Sendable>(
        _ key: String,
        value: Bool,
        snapshot: DeckSnapshot<Item>?,
        scope: String = DeckSnapshot<Item>.defaultScope,
        cursor: DeckCursorState?,
        now: Date = Date(),
        calendar: Calendar = .current,
        fallback: [Item] = [],
        maxRecentEphemeralFlags: Int = DeckCursorState.defaultMaxRecentEphemeralFlags
    ) -> DeckCursorState? {
        mutateEphemeralFlags(
            snapshot: snapshot,
            scope: scope,
            cursor: cursor,
            now: now,
            calendar: calendar,
            fallback: fallback,
            maxRecentEphemeralFlags: maxRecentEphemeralFlags
        ) { flags in
            flags[key] = value
        }
    }

    /// Toggles an ephemeral flag on the currently displayed card.
    public static func toggleEphemeralFlag<Item: Codable & Identifiable & Equatable & Sendable>(
        _ key: String,
        snapshot: DeckSnapshot<Item>?,
        scope: String = DeckSnapshot<Item>.defaultScope,
        cursor: DeckCursorState?,
        now: Date = Date(),
        calendar: Calendar = .current,
        fallback: [Item] = [],
        maxRecentEphemeralFlags: Int = DeckCursorState.defaultMaxRecentEphemeralFlags
    ) -> DeckCursorState? {
        mutateEphemeralFlags(
            snapshot: snapshot,
            scope: scope,
            cursor: cursor,
            now: now,
            calendar: calendar,
            fallback: fallback,
            maxRecentEphemeralFlags: maxRecentEphemeralFlags
        ) { flags in
            flags[key] = !(flags[key] ?? false)
        }
    }

    /// Sets a persistent flag that survives across cards, days, and deck generations.
    public static func setPersistentFlag<Item: Codable & Identifiable & Equatable & Sendable>(
        _ key: String,
        value: Bool,
        snapshot: DeckSnapshot<Item>?,
        scope: String = DeckSnapshot<Item>.defaultScope,
        cursor: DeckCursorState?,
        now: Date = Date(),
        calendar: Calendar = .current,
        fallback: [Item] = []
    ) -> DeckCursorState {
        mutatePersistentFlags(
            snapshot: snapshot,
            scope: scope,
            cursor: cursor,
            now: now,
            calendar: calendar,
            fallback: fallback
        ) { flags in
            flags[key] = value
        }
    }

    /// Toggles a persistent flag that survives across cards, days, and deck generations.
    public static func togglePersistentFlag<Item: Codable & Identifiable & Equatable & Sendable>(
        _ key: String,
        snapshot: DeckSnapshot<Item>?,
        scope: String = DeckSnapshot<Item>.defaultScope,
        cursor: DeckCursorState?,
        now: Date = Date(),
        calendar: Calendar = .current,
        fallback: [Item] = []
    ) -> DeckCursorState {
        mutatePersistentFlags(
            snapshot: snapshot,
            scope: scope,
            cursor: cursor,
            now: now,
            calendar: calendar,
            fallback: fallback
        ) { flags in
            flags[key] = !(flags[key] ?? false)
        }
    }

    // MARK: - Internal Helpers

    static func resolvedIndex<Item: Codable & Identifiable & Equatable & Sendable>(
        snapshot: DeckSnapshot<Item>,
        deck: ScopedDeck<Item>,
        cursor: DeckCursorState?,
        at date: Date,
        calendar: Calendar
    ) -> Int {
        guard !deck.items.isEmpty else { return 0 }
        let today = LocalDay(date: date, calendar: calendar)
        let reconciled = reconcile(
            snapshot: snapshot,
            deck: deck,
            cursor: cursor,
            today: today,
            calendar: calendar
        )
        let daysElapsed = effectiveDaysElapsed(from: reconciled.anchorDay, to: today)
        return positiveModulo(reconciled.baseIndex + daysElapsed, deck.items.count)
    }

    private struct ReconciledCursor {
        let baseIndex: Int
        let anchorDay: LocalDay
    }

    private static func reconcile<Item: Codable & Identifiable & Equatable & Sendable>(
        snapshot: DeckSnapshot<Item>,
        deck: ScopedDeck<Item>,
        cursor: DeckCursorState?,
        today: LocalDay,
        calendar: Calendar
    ) -> ReconciledCursor {
        let count = deck.items.count
        let snapshotDay = LocalDay(date: snapshot.generatedAt, calendar: calendar)

        guard let cursor else {
            return ReconciledCursor(baseIndex: deck.clampedStartIndex, anchorDay: snapshotDay)
        }

        if cursor.generationId == snapshot.generationId {
            return ReconciledCursor(
                baseIndex: positiveModulo(cursor.baseIndex, count),
                anchorDay: cursor.anchorDay
            )
        }

        // Lazy reconciliation after a new snapshot generation was written:
        // If the snapshot was generated on a later day than the cursor, DeckBuilder already
        // advanced the previous deck to snapshotDay and placed snapshotDay's item at startIndex.
        if cursor.anchorDay < snapshotDay {
            return ReconciledCursor(baseIndex: deck.clampedStartIndex, anchorDay: snapshotDay)
        }

        // Same-day rebuild or concurrent step: locate the cursor's current item in the new deck.
        if let targetId = cursor.currentItemId,
           let foundIndex = deck.items.firstIndex(where: { $0.id == targetId })
        {
            return ReconciledCursor(baseIndex: foundIndex, anchorDay: cursor.anchorDay)
        }

        return ReconciledCursor(baseIndex: deck.clampedStartIndex, anchorDay: snapshotDay)
    }

    private static func resolveEffectiveSnapshot<Item: Codable & Identifiable & Equatable & Sendable>(
        snapshot: DeckSnapshot<Item>?,
        scope: String,
        fallback: [Item],
        referenceDate: Date
    ) -> DeckSnapshot<Item>? {
        if let snapshot, let deck = snapshot.deck(for: scope), !deck.items.isEmpty {
            return snapshot
        }
        if !fallback.isEmpty {
            return DeckSnapshot.fallback(items: fallback, scope: scope, generatedAt: referenceDate)
        }
        return nil
    }

    private static func activeEphemeralFlags(
        cursor: DeckCursorState?,
        snapshotGenerationId: String,
        currentItemId: String,
        daysElapsed: Int
    ) -> [String: Bool] {
        guard let cursor, daysElapsed == 0 else { return [:] }
        if cursor.generationId == snapshotGenerationId || cursor.currentItemId == currentItemId {
            if let cursorItemId = cursor.currentItemId, cursorItemId != currentItemId {
                return [:]
            }
            return cursor.ephemeralFlags
        }
        return [:]
    }

    private static func baseCursor(
        from cursor: DeckCursorState?,
        generationId: String,
        baseIndex: Int,
        anchorDay: LocalDay,
        currentItemId: String?
    ) -> DeckCursorState {
        DeckCursorState(
            generationId: generationId,
            baseIndex: baseIndex,
            anchorDay: anchorDay,
            currentItemId: currentItemId,
            recentlySeenIds: cursor?.recentlySeenIds ?? [],
            ephemeralFlags: cursor?.ephemeralFlags ?? [:],
            persistentFlags: cursor?.persistentFlags ?? [:],
            recentEphemeralFlags: cursor?.recentEphemeralFlags ?? [:],
            recentEphemeralFlagOrder: cursor?.recentEphemeralFlagOrder ?? []
        )
    }

    private static func mutateEphemeralFlags<Item: Codable & Identifiable & Equatable & Sendable>(
        snapshot: DeckSnapshot<Item>?,
        scope: String,
        cursor: DeckCursorState?,
        now: Date,
        calendar: Calendar,
        fallback: [Item],
        maxRecentEphemeralFlags: Int,
        update: (inout [String: Bool]) -> Void
    ) -> DeckCursorState? {
        guard let effectiveSnapshot = resolveEffectiveSnapshot(
            snapshot: snapshot,
            scope: scope,
            fallback: fallback,
            referenceDate: now
        ),
        let deck = effectiveSnapshot.deck(for: scope),
        !deck.items.isEmpty
        else {
            return cursor
        }

        let today = LocalDay(date: now, calendar: calendar)
        let reconciled = reconcile(
            snapshot: effectiveSnapshot,
            deck: deck,
            cursor: cursor,
            today: today,
            calendar: calendar
        )
        let daysElapsed = effectiveDaysElapsed(from: reconciled.anchorDay, to: today)
        let currentIndex = positiveModulo(reconciled.baseIndex + daysElapsed, deck.items.count)
        let currentItem = deck.items[currentIndex]

        var flags = activeEphemeralFlags(
            cursor: cursor,
            snapshotGenerationId: effectiveSnapshot.generationId,
            currentItemId: currentItem.id,
            daysElapsed: daysElapsed
        )
        update(&flags)

        var updated = baseCursor(
            from: cursor,
            generationId: effectiveSnapshot.generationId,
            baseIndex: currentIndex,
            anchorDay: today,
            currentItemId: currentItem.id
        )
        updated.ephemeralFlags = flags
        updated.recordEphemeralFlags(flags, for: currentItem.id, maxCount: maxRecentEphemeralFlags)
        return updated
    }

    private static func mutatePersistentFlags<Item: Codable & Identifiable & Equatable & Sendable>(
        snapshot: DeckSnapshot<Item>?,
        scope: String,
        cursor: DeckCursorState?,
        now: Date,
        calendar: Calendar,
        fallback: [Item],
        update: (inout [String: Bool]) -> Void
    ) -> DeckCursorState {
        let today = LocalDay(date: now, calendar: calendar)
        var pFlags = cursor?.persistentFlags ?? [:]
        update(&pFlags)

        guard let effectiveSnapshot = resolveEffectiveSnapshot(
            snapshot: snapshot,
            scope: scope,
            fallback: fallback,
            referenceDate: now
        ),
        let deck = effectiveSnapshot.deck(for: scope),
        !deck.items.isEmpty
        else {
            var updated = baseCursor(
                from: cursor,
                generationId: cursor?.generationId ?? "",
                baseIndex: cursor?.baseIndex ?? 0,
                anchorDay: today,
                currentItemId: cursor?.currentItemId
            )
            updated.persistentFlags = pFlags
            return updated
        }

        let reconciled = reconcile(
            snapshot: effectiveSnapshot,
            deck: deck,
            cursor: cursor,
            today: today,
            calendar: calendar
        )
        let daysElapsed = effectiveDaysElapsed(from: reconciled.anchorDay, to: today)
        let currentIndex = positiveModulo(reconciled.baseIndex + daysElapsed, deck.items.count)
        let currentItem = deck.items[currentIndex]

        let activeEphemeral = activeEphemeralFlags(
            cursor: cursor,
            snapshotGenerationId: effectiveSnapshot.generationId,
            currentItemId: currentItem.id,
            daysElapsed: daysElapsed
        )

        var updated = baseCursor(
            from: cursor,
            generationId: effectiveSnapshot.generationId,
            baseIndex: currentIndex,
            anchorDay: today,
            currentItemId: currentItem.id
        )
        updated.ephemeralFlags = activeEphemeral
        updated.persistentFlags = pFlags
        return updated
    }

    private static func positiveModulo(_ value: Int, _ modulus: Int) -> Int {
        precondition(modulus > 0)
        let remainder = value % modulus
        return remainder >= 0 ? remainder : remainder + modulus
    }
}
