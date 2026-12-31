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

        // Calling clear() again on a missing file succeeds cleanly without throwing
        try store.clear()
    }

    @Test("DeckFileStore.load returns nil when schemaVersion mismatches currentSchemaVersion")
    func deckFileStoreSchemaVersionValidation() throws {
        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container.directoryURL) }

        let store = DeckFileStore<TestCard>(container: container)
        let futureSnapshot = DeckSnapshot(
            schemaVersion: DeckSnapshot<TestCard>.currentSchemaVersion + 1,
            generationId: "gen-future",
            generatedAt: makeDate(year: 2026, month: 5, day: 1),
            decks: ["default": ScopedDeck(startIndex: 0, items: [TestCard(id: "a")])]
        )
        try store.save(futureSnapshot)
        #expect(store.load() == nil)
    }

    @Test("DeckCursorStore sanitizes scopes collision-free, APFS case-safe, and bounded, and supports mutate/clear")
    func deckCursorStorePersistenceAndSanitization() throws {
        // Verbatim lowercase ASCII [a-z0-9_-] <= 64 scalars
        #expect(DeckCursorStore.sanitizeScope("default") == "default")
        #expect(DeckCursorStore.sanitizeScope("smart_mix-01") == "smart_mix-01")
        let exact64 = String(repeating: "a", count: 64)
        #expect(DeckCursorStore.sanitizeScope(exact64) == exact64)

        // APFS case-insensitivity safety: "Work" != "work"
        let lowerWork = DeckCursorStore.sanitizeScope("work")
        let upperWork = DeckCursorStore.sanitizeScope("Work")
        #expect(lowerWork == "work")
        #expect(upperWork != lowerWork)
        #expect(upperWork.hasPrefix("work_"))
        #expect(upperWork.count == 4 + 1 + 16)

        // Punctuation isolation: "a/b" != "a:b" != "ab"
        let slash = DeckCursorStore.sanitizeScope("a/b")
        let colon = DeckCursorStore.sanitizeScope("a:b")
        #expect(slash != colon)
        #expect(slash != "ab")
        #expect(slash.hasPrefix("ab_"))
        #expect(colon.hasPrefix("ab_"))

        // Non-ASCII & empty scope isolation: "日本語" != "한국어" != "" != "scope"
        let ja = DeckCursorStore.sanitizeScope("日本語")
        let ko = DeckCursorStore.sanitizeScope("한국어")
        let empty = DeckCursorStore.sanitizeScope("")
        #expect(ja.hasPrefix("scope_"))
        #expect(ko.hasPrefix("scope_"))
        #expect(empty.hasPrefix("scope_"))
        #expect(Set([ja, ko, empty, DeckCursorStore.sanitizeScope("scope")]).count == 4)

        // Long scope (> 64 scalars) bounded to 48 + 1 + 16 = 65 chars
        let longA = String(repeating: "a", count: 80) + "1"
        let longB = String(repeating: "a", count: 80) + "2"
        let sanLongA = DeckCursorStore.sanitizeScope(longA)
        let sanLongB = DeckCursorStore.sanitizeScope(longB)
        #expect(sanLongA.count == 65)
        #expect(sanLongB.count == 65)
        #expect(sanLongA != sanLongB)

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
        #expect(cursorStore.load(scope: "work/deck:1") == initial)
        // Distinct punctuation scope does NOT collide on disk
        #expect(cursorStore.load(scope: "work:deck/1") == nil)

        let mutated = try cursorStore.mutate(scope: "work/deck:1") { existing in
            var copy = existing!
            copy.baseIndex = 3
            copy.currentItemId = "card-3"
            return copy
        }
        #expect(mutated?.baseIndex == 3)
        #expect(cursorStore.load(scope: "work/deck:1")?.currentItemId == "card-3")

        // Returning nil from mutate clears the cursor file; repeating clear succeeds without error
        let cleared = try cursorStore.mutate(scope: "work/deck:1") { _ in nil }
        #expect(cleared == nil)
        #expect(cursorStore.load(scope: "work/deck:1") == nil)
        try cursorStore.clear(scope: "work/deck:1")
    }

    @Test("Two distinct DeckCursorStore instances serialize concurrent mutations on the same file")
    func deckCursorStoreCrossInstanceConcurrentMutations() async throws {
        let container = try makeTempContainer()
        defer { try? FileManager.default.removeItem(at: container.directoryURL) }

        let storeA = DeckCursorStore(container: container)
        let storeB = DeckCursorStore(container: container)
        let day = LocalDay(year: 2026, month: 6, day: 1)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<40 {
                let targetStore = (i % 2 == 0) ? storeA : storeB
                group.addTask {
                    try targetStore.mutate(scope: "shared_scope") { existing in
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

        let finalState = DeckCursorStore(container: container).load(scope: "shared_scope")
        #expect(finalState?.baseIndex == 40)
        #expect(finalState?.recentlySeenIds.count == 40)
    }
}
