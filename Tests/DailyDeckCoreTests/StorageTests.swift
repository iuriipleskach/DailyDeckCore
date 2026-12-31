import Foundation
import Testing
@testable import DailyDeckCore

private final class StubFileManager: FileManager, @unchecked Sendable {
    var containersByGroup: [String: URL]
    var queriedIdentifiers: [String] = []

    init(containersByGroup: [String: URL]) {
        self.containersByGroup = containersByGroup
        super.init()
    }

    override func containerURL(forSecurityApplicationGroupIdentifier groupIdentifier: String) -> URL? {
        queriedIdentifiers.append(groupIdentifier)
        return containersByGroup[groupIdentifier]
    }
}

private final class StubBundle: Bundle, @unchecked Sendable {
    private let info: [String: Any]

    init(info: [String: Any]) {
        self.info = info
        super.init()
    }

    override func object(forInfoDictionaryKey key: String) -> Any? {
        info[key]
    }
}

@Suite("AppGroupContainer & Storage")
struct StorageTests {
    @Test("AppGroupContainer.resolve returns nil when no group resolves and never falls back to temporaryDirectory")
    func appGroupReturnsNilWhenUnresolved() {
        let stubFM = StubFileManager(containersByGroup: [:])
        let stubBundle = StubBundle(info: ["AppGroupIdentifier": "group.plist.missing"])

        let resolved = AppGroupContainer.resolve(
            candidateGroupIdentifiers: ["group.candidate.one", "group.candidate.two"],
            bundle: stubBundle,
            environment: ["APP_GROUP_IDENTIFIER": "group.env.missing"],
            fileManager: stubFM
        )

        #expect(resolved == nil)
        #expect(stubFM.queriedIdentifiers == [
            "group.env.missing",
            "group.plist.missing",
            "group.candidate.one",
            "group.candidate.two"
        ])
    }

    @Test("AppGroupContainer.resolve honors env > plist > candidates precedence with deduplication")
    func appGroupPrecedenceAndDedup() {
        let urlEnv = URL(fileURLWithPath: "/tmp/env-container")
        let urlPlist = URL(fileURLWithPath: "/tmp/plist-container")
        let urlCand = URL(fileURLWithPath: "/tmp/cand-container")

        let stubFM = StubFileManager(containersByGroup: [
            "group.plist": urlPlist,
            "group.cand": urlCand
        ])
        let stubBundle = StubBundle(info: ["AppGroupIdentifier": "group.plist"])

        // Env missing from container map -> falls through to plist (and skips duplicate "group.plist")
        let resolved = AppGroupContainer.resolve(
            candidateGroupIdentifiers: ["group.plist", "group.cand", "group.cand"],
            bundle: stubBundle,
            environment: ["APP_GROUP_IDENTIFIER": "  group.env  "],
            fileManager: stubFM
        )

        #expect(resolved == AppGroupContainer(directoryURL: urlPlist, groupIdentifier: "group.plist"))
        #expect(stubFM.queriedIdentifiers == ["group.env", "group.plist"])

        // When env resolves, env wins immediately
        stubFM.containersByGroup["group.env"] = urlEnv
        stubFM.queriedIdentifiers.removeAll()
        let envResolved = AppGroupContainer.resolve(
            candidateGroupIdentifiers: ["group.cand"],
            bundle: stubBundle,
            environment: ["APP_GROUP_IDENTIFIER": "group.env"],
            fileManager: stubFM
        )
        #expect(envResolved == AppGroupContainer(directoryURL: urlEnv, groupIdentifier: "group.env"))
        #expect(stubFM.queriedIdentifiers == ["group.env"])
    }

    @Test("DeckFileStore persists ISO-8601 JSON atomically and throws when container is nil")
    func deckFileStorePersistence() throws {
        let nilStore = DeckFileStore<TestCard>(container: nil)
        let generatedAt = makeDate(year: 2026, month: 5, day: 1, hour: 12, minute: 30, second: 0)
        let snapshot = DeckSnapshot(
            generationId: "gen-1",
            generatedAt: generatedAt,
            decks: [
                "default": ScopedDeck(startIndex: 1, items: [TestCard(id: "a"), TestCard(id: "b")])
            ]
        )

        #expect(nilStore.load() == nil)
        #expect(throws: DeckStorageError.containerUnavailable) {
            try nilStore.save(snapshot)
        }

        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container.directoryURL) }

        let store = DeckFileStore<TestCard>(container: container)
        try store.save(snapshot)

        let rawJSON = try String(contentsOf: store.fileURL!, encoding: .utf8)
        #expect(rawJSON.contains("2026-05-01T12:30:00Z"))

        let loaded = store.load()
        #expect(loaded == snapshot)

        try store.clear()
        #expect(store.load() == nil)
    }

    @Test("DeckCursorStore sanitizes scopes, persists atomically, and supports mutate/clear")
    func deckCursorStorePersistenceAndSanitization() throws {
        #expect(DeckCursorStore.sanitizeScope("default") == "default")
        #expect(DeckCursorStore.sanitizeScope("work_deck-01") == "work_deck-01")
        #expect(DeckCursorStore.sanitizeScope("../etc/passwd") == "etcpasswd")
        #expect(DeckCursorStore.sanitizeScope("///   🎉") == "default")
        #expect(DeckCursorStore.sanitizeScope("") == "default")

        let nilStore = DeckCursorStore(container: nil)
        #expect(nilStore.load(scope: "default") == nil)
        #expect(throws: DeckStorageError.containerUnavailable) {
            try nilStore.mutate(scope: "default") { _ in nil }
        }

        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container.directoryURL) }

        let cursorStore = DeckCursorStore(container: container)
        let initial = DeckCursorState(
            generationId: "gen-1",
            baseIndex: 2,
            anchorDay: LocalDay(year: 2026, month: 5, day: 1),
            currentItemId: "card-2",
            recentlySeenIds: ["card-0", "card-1"],
            ephemeralFlags: ["revealed": true],
            persistentFlags: ["showHints": true]
        )

        try cursorStore.save(initial, scope: "work/deck:1")
        #expect(cursorStore.fileURL(for: "work/deck:1")?.lastPathComponent == "daily_deck_cursor_workdeck1.json")
        #expect(cursorStore.load(scope: "work/deck:1") == initial)

        let mutated = try cursorStore.mutate(scope: "work/deck:1") { existing in
            var copy = existing!
            copy.baseIndex = 3
            copy.currentItemId = "card-3"
            return copy
        }
        #expect(mutated?.baseIndex == 3)
        #expect(cursorStore.load(scope: "work/deck:1")?.currentItemId == "card-3")

        // Returning nil from mutate clears the cursor file
        let cleared = try cursorStore.mutate(scope: "work/deck:1") { _ in nil }
        #expect(cleared == nil)
        #expect(cursorStore.load(scope: "work/deck:1") == nil)
    }

    @Test("DeckCursorStore serializes concurrent mutate calls without lost updates")
    func deckCursorStoreConcurrentMutations() async throws {
        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container.directoryURL) }

        let cursorStore = DeckCursorStore(container: container)
        let day = LocalDay(year: 2026, month: 6, day: 1)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<25 {
                group.addTask {
                    try cursorStore.mutate(scope: "concurrent") { existing in
                        var state = existing ?? DeckCursorState(
                            generationId: "gen-1",
                            baseIndex: 0,
                            anchorDay: day
                        )
                        state.baseIndex += 1
                        state.recordRecentlySeen("item-\(i)")
                        return state
                    }
                }
            }
            try await group.waitForAll()
        }

        let finalState = cursorStore.load(scope: "concurrent")
        #expect(finalState?.baseIndex == 25)
        #expect(finalState?.recentlySeenIds.count == 25)
    }
}
