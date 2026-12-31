import Foundation

/// An ordered deck of items for a single scope, anchored at `startIndex`.
public struct ScopedDeck<Item: Codable & Identifiable & Equatable & Sendable>: Codable, Equatable, Sendable where Item.ID == String {
    public let startIndex: Int
    public let items: [Item]

    public init(startIndex: Int = 0, items: [Item]) {
        self.startIndex = startIndex
        self.items = items
    }

    /// `startIndex` clamped to valid bounds (`0` when `items` is empty).
    public var clampedStartIndex: Int {
        guard !items.isEmpty else { return 0 }
        return min(max(startIndex, 0), items.count - 1)
    }
}

/// Versioned, immutable snapshot of scoped decks written atomically by the host app.
public struct DeckSnapshot<Item: Codable & Identifiable & Equatable & Sendable>: Codable, Equatable, Sendable where Item.ID == String {
    public static var currentSchemaVersion: Int { 1 }
    public static var defaultScope: String { "default" }

    public let schemaVersion: Int
    public let generationId: String
    public let generatedAt: Date
    public let decks: [String: ScopedDeck<Item>]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        generationId: String = UUID().uuidString,
        generatedAt: Date = Date(),
        decks: [String: ScopedDeck<Item>]
    ) {
        self.schemaVersion = schemaVersion
        self.generationId = generationId
        self.generatedAt = generatedAt
        self.decks = decks
    }

    public func deck(for scope: String = Self.defaultScope) -> ScopedDeck<Item>? {
        decks[scope]
    }

    /// Creates a deterministic cold-start fallback snapshot so widgets can render and step
    /// seamlessly before the host app has written its first snapshot.
    public static func fallback(
        items: [Item],
        scope: String = Self.defaultScope,
        generationId: String = "fallback",
        generatedAt: Date = Date()
    ) -> DeckSnapshot<Item> {
        DeckSnapshot(
            schemaVersion: currentSchemaVersion,
            generationId: generationId,
            generatedAt: generatedAt,
            decks: [scope: ScopedDeck(startIndex: 0, items: items)]
        )
    }
}

/// Controls boundary behavior when stepping interactively (`stepNext` / `stepPrevious`).
public enum DeckStepMode: String, Codable, Equatable, Sendable {
    case linear
    case circular
}

/// Persisted per-scope cursor state tracking interactive position, seen history, and card/widget flags.
public struct DeckCursorState: Codable, Equatable, Sendable {
    public static let defaultMaxRecentlySeen: Int = 100
    public static let defaultMaxRecentEphemeralFlags: Int = 10

    public var generationId: String
    public var baseIndex: Int
    public var anchorDay: LocalDay
    public var currentItemId: String?
    public var recentlySeenIds: [String]
    public var ephemeralFlags: [String: Bool]
    public var persistentFlags: [String: Bool]
    public var recentEphemeralFlags: [String: [String: Bool]]
    public var recentEphemeralFlagOrder: [String]

    public init(
        generationId: String,
        baseIndex: Int,
        anchorDay: LocalDay,
        currentItemId: String? = nil,
        recentlySeenIds: [String] = [],
        ephemeralFlags: [String: Bool] = [:],
        persistentFlags: [String: Bool] = [:],
        recentEphemeralFlags: [String: [String: Bool]] = [:],
        recentEphemeralFlagOrder: [String] = []
    ) {
        self.generationId = generationId
        self.baseIndex = baseIndex
        self.anchorDay = anchorDay
        self.currentItemId = currentItemId
        self.recentlySeenIds = recentlySeenIds
        self.ephemeralFlags = ephemeralFlags
        self.persistentFlags = persistentFlags
        self.recentEphemeralFlags = recentEphemeralFlags
        self.recentEphemeralFlagOrder = recentEphemeralFlagOrder
    }

    private enum CodingKeys: String, CodingKey {
        case generationId
        case baseIndex
        case anchorDay
        case currentItemId
        case recentlySeenIds
        case ephemeralFlags
        case persistentFlags
        case recentEphemeralFlags
        case recentEphemeralFlagOrder
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.generationId = try container.decode(String.self, forKey: .generationId)
        self.baseIndex = try container.decode(Int.self, forKey: .baseIndex)
        self.anchorDay = try container.decode(LocalDay.self, forKey: .anchorDay)
        self.currentItemId = try container.decodeIfPresent(String.self, forKey: .currentItemId)
        self.recentlySeenIds = try container.decodeIfPresent([String].self, forKey: .recentlySeenIds) ?? []
        self.ephemeralFlags = try container.decodeIfPresent([String: Bool].self, forKey: .ephemeralFlags) ?? [:]
        self.persistentFlags = try container.decodeIfPresent([String: Bool].self, forKey: .persistentFlags) ?? [:]
        self.recentEphemeralFlags = try container.decodeIfPresent([String: [String: Bool]].self, forKey: .recentEphemeralFlags) ?? [:]
        self.recentEphemeralFlagOrder = try container.decodeIfPresent([String].self, forKey: .recentEphemeralFlagOrder) ?? []
    }

    /// Appends `itemId` to the bounded FIFO `recentlySeenIds` queue (deduplicating by moving to most-recent).
    public mutating func recordRecentlySeen(_ itemId: String, maxCount: Int = defaultMaxRecentlySeen) {
        guard maxCount > 0 else {
            recentlySeenIds = []
            return
        }
        recentlySeenIds.removeAll { $0 == itemId }
        recentlySeenIds.append(itemId)
        if recentlySeenIds.count > maxCount {
            recentlySeenIds.removeFirst(recentlySeenIds.count - maxCount)
        }
    }

    /// Stores `flags` for `itemId` in the bounded FIFO `recentEphemeralFlags` cache so `stepPrevious`
    /// can restore prior cards' exact ephemeral state without unbounded growth.
    public mutating func recordEphemeralFlags(
        _ flags: [String: Bool],
        for itemId: String,
        maxCount: Int = defaultMaxRecentEphemeralFlags
    ) {
        guard maxCount > 0 else {
            recentEphemeralFlags = [:]
            recentEphemeralFlagOrder = []
            return
        }

        if flags.isEmpty {
            recentEphemeralFlags.removeValue(forKey: itemId)
            recentEphemeralFlagOrder.removeAll { $0 == itemId }
            return
        }

        recentEphemeralFlagOrder.removeAll { $0 == itemId }
        recentEphemeralFlagOrder.append(itemId)
        recentEphemeralFlags[itemId] = flags

        while recentEphemeralFlagOrder.count > maxCount {
            let evicted = recentEphemeralFlagOrder.removeFirst()
            recentEphemeralFlags.removeValue(forKey: evicted)
        }
    }
}

/// A resolved widget/timeline entry for a specific date and civil day.
public struct DeckTimelineEntry<Item: Identifiable & Equatable & Sendable>: Equatable, Sendable where Item.ID == String {
    public let date: Date
    public let day: LocalDay
    public let index: Int
    public let item: Item
    public let canGoBack: Bool
    public let canGoNext: Bool
    public let ephemeralFlags: [String: Bool]
    public let persistentFlags: [String: Bool]

    public init(
        date: Date,
        day: LocalDay,
        index: Int,
        item: Item,
        canGoBack: Bool,
        canGoNext: Bool,
        ephemeralFlags: [String: Bool],
        persistentFlags: [String: Bool]
    ) {
        self.date = date
        self.day = day
        self.index = index
        self.item = item
        self.canGoBack = canGoBack
        self.canGoNext = canGoNext
        self.ephemeralFlags = ephemeralFlags
        self.persistentFlags = persistentFlags
    }
}
