import Foundation

public enum DeckStorageError: Error, Equatable, Sendable {
    case containerUnavailable
}

/// Atomic ISO-8601 JSON snapshot store inside an `AppGroupContainer`.
/// Designed for single-writer (Host App) / read-only (Widget) access without `NSFileCoordinator`.
public struct DeckFileStore<Item: Codable & Identifiable & Equatable & Sendable>: Sendable where Item.ID == String {
    public static var defaultFileName: String { "daily_deck.json" }

    public let container: AppGroupContainer?
    public let fileName: String

    public init(container: AppGroupContainer?, fileName: String = Self.defaultFileName) {
        self.container = container
        self.fileName = fileName
    }

    public var fileURL: URL? {
        container?.directoryURL.appendingPathComponent(fileName, isDirectory: false)
    }

    public func save(_ snapshot: DeckSnapshot<Item>) throws {
        guard let fileURL else {
            throw DeckStorageError.containerUnavailable
        }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        try data.write(to: fileURL, options: [.atomic])
    }

    public func load() -> DeckSnapshot<Item>? {
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL)
        else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DeckSnapshot<Item>.self, from: data)
    }

    public func clear() throws {
        guard let fileURL else {
            throw DeckStorageError.containerUnavailable
        }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}

/// Atomic file-backed cursor store sharing the exact same `AppGroupContainer` as `DeckFileStore`.
/// Avoids `UserDefaults` split-brain and avoids persistent file locks (`flock` / `0xdead10cc`),
/// serializing intra-process access with `NSLock`.
public final class DeckCursorStore: @unchecked Sendable {
    public let container: AppGroupContainer?

    private let lock = NSLock()

    public init(container: AppGroupContainer?) {
        self.container = container
    }

    /// Sanitizes `scope` to ASCII `[A-Za-z0-9_-]`, falling back to `"default"` if empty.
    public static func sanitizeScope(_ scope: String) -> String {
        var sanitized = String()
        sanitized.reserveCapacity(scope.count)
        for scalar in scope.unicodeScalars {
            let v = scalar.value
            let isUpper = v >= 65 && v <= 90
            let isLower = v >= 97 && v <= 122
            let isDigit = v >= 48 && v <= 57
            let isAllowedPunct = v == 95 || v == 45 // '_' or '-'
            if isUpper || isLower || isDigit || isAllowedPunct {
                sanitized.unicodeScalars.append(scalar)
            }
        }
        return sanitized.isEmpty ? "default" : sanitized
    }

    public func fileURL(for scope: String = "default") -> URL? {
        guard let container else { return nil }
        let safeScope = Self.sanitizeScope(scope)
        return container.directoryURL.appendingPathComponent(
            "daily_deck_cursor_\(safeScope).json",
            isDirectory: false
        )
    }

    public func load(scope: String = "default") -> DeckCursorState? {
        lock.withLock {
            loadUnlocked(scope: scope)
        }
    }

    public func save(_ state: DeckCursorState, scope: String = "default") throws {
        try lock.withLock {
            try saveUnlocked(state, scope: scope)
        }
    }

    public func clear(scope: String = "default") throws {
        try lock.withLock {
            try clearUnlocked(scope: scope)
        }
    }

    /// Atomically reads, transforms, and persists (or clears if `transform` returns `nil`)
    /// the cursor state for `scope` under intra-process lock.
    @discardableResult
    public func mutate(
        scope: String = "default",
        transform: (DeckCursorState?) -> DeckCursorState?
    ) throws -> DeckCursorState? {
        try lock.withLock {
            guard container != nil else {
                throw DeckStorageError.containerUnavailable
            }
            let current = loadUnlocked(scope: scope)
            let updated = transform(current)
            if let updated {
                try saveUnlocked(updated, scope: scope)
            } else {
                try clearUnlocked(scope: scope)
            }
            return updated
        }
    }

    private func loadUnlocked(scope: String) -> DeckCursorState? {
        guard let url = fileURL(for: scope),
              let data = try? Data(contentsOf: url)
        else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DeckCursorState.self, from: data)
    }

    private func saveUnlocked(_ state: DeckCursorState, scope: String) throws {
        guard let url = fileURL(for: scope) else {
            throw DeckStorageError.containerUnavailable
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: url, options: [.atomic])
    }

    private func clearUnlocked(scope: String) throws {
        guard let url = fileURL(for: scope) else {
            throw DeckStorageError.containerUnavailable
        }
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}
