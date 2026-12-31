import Foundation

public enum DeckStorageError: Error, Equatable, Sendable {
    case containerUnavailable
}

private enum StorageIO {
    static var atomicWriteOptions: Data.WritingOptions {
        #if os(iOS) || os(watchOS)
        return [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        return [.atomic]
        #endif
    }

    static func removeFileIfPresent(at url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return
        }
    }
}

private final class CursorFileLockRegistry: @unchecked Sendable {
    static let shared = CursorFileLockRegistry()

    private let registryLock = NSLock()
    private var locksByPath: [String: NSLock] = [:]

    func withLock<T>(for url: URL, _ body: () throws -> T) rethrows -> T {
        let key = url.standardizedFileURL.path
        let fileLock: NSLock = registryLock.withLock {
            if let existing = locksByPath[key] {
                return existing
            }
            let created = NSLock()
            locksByPath[key] = created
            return created
        }
        return try fileLock.withLock(body)
    }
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
        try data.write(to: fileURL, options: StorageIO.atomicWriteOptions)
    }

    public func load() -> DeckSnapshot<Item>? {
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL)
        else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(DeckSnapshot<Item>.self, from: data),
              decoded.schemaVersion == DeckSnapshot<Item>.currentSchemaVersion
        else {
            return nil
        }
        return decoded
    }

    public func clear() throws {
        guard let fileURL else {
            throw DeckStorageError.containerUnavailable
        }
        try StorageIO.removeFileIfPresent(at: fileURL)
    }
}

/// Atomic file-backed cursor store sharing the exact same `AppGroupContainer` as `DeckFileStore`.
/// Avoids `UserDefaults` split-brain and avoids persistent file locks (`flock` / `0xdead10cc`),
/// serializing intra-process access per canonical cursor file path via a process-wide lock registry.
public final class DeckCursorStore: Sendable {
    public let container: AppGroupContainer?

    public init(container: AppGroupContainer?) {
        self.container = container
    }

    /// Produces a collision-free, APFS case-safe, length-bounded filename component for `scope`:
    /// - If `scope` is non-empty, `<= 64` Unicode scalars, and strictly lowercase ASCII `[a-z0-9_-]`,
    ///   returns it verbatim (e.g. `"default"`, `"smart_mix-01"`).
    /// - Otherwise returns `"\(prefix)_\(fnv1a64Hex)"` where `prefix` is up to 48 lowercased ASCII
    ///   `[a-z0-9_-]` scalars (or `"scope"` if empty) and `fnv1a64Hex` is the 16-char lowercase hex
    ///   64-bit FNV-1a digest of `Array(scope.utf8)`.
    public static func sanitizeScope(_ scope: String) -> String {
        let scalars = scope.unicodeScalars
        if !scalars.isEmpty && scalars.count <= 64 && scalars.allSatisfy(isLowercaseSafeScalar) {
            return scope
        }

        var prefix = String()
        prefix.reserveCapacity(min(scalars.count, 48))
        for scalar in scalars {
            if prefix.unicodeScalars.count >= 48 {
                break
            }
            let v = scalar.value
            if v >= 65 && v <= 90 { // 'A'...'Z' -> lowercase
                prefix.unicodeScalars.append(UnicodeScalar(v + 32)!)
            } else if isLowercaseSafeScalar(scalar) {
                prefix.unicodeScalars.append(scalar)
            }
        }

        let readablePrefix = prefix.isEmpty ? "scope" : prefix
        return "\(readablePrefix)_\(fnv1a64Hex(scope))"
    }

    private static func isLowercaseSafeScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        let isLower = v >= 97 && v <= 122 // 'a'...'z'
        let isDigit = v >= 48 && v <= 57  // '0'...'9'
        let isAllowedPunct = v == 95 || v == 45 // '_' or '-'
        return isLower || isDigit || isAllowedPunct
    }

    private static func fnv1a64Hex(_ string: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x00000100000001b3
        }
        let hex = String(hash, radix: 16, uppercase: false)
        if hex.count < 16 {
            return String(repeating: "0", count: 16 - hex.count) + hex
        }
        return hex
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
        guard let url = fileURL(for: scope) else { return nil }
        return CursorFileLockRegistry.shared.withLock(for: url) {
            loadUnlocked(at: url)
        }
    }

    public func save(_ state: DeckCursorState, scope: String = "default") throws {
        guard let url = fileURL(for: scope) else {
            throw DeckStorageError.containerUnavailable
        }
        try CursorFileLockRegistry.shared.withLock(for: url) {
            try saveUnlocked(state, at: url)
        }
    }

    public func clear(scope: String = "default") throws {
        guard let url = fileURL(for: scope) else {
            throw DeckStorageError.containerUnavailable
        }
        try CursorFileLockRegistry.shared.withLock(for: url) {
            try StorageIO.removeFileIfPresent(at: url)
        }
    }

    /// Atomically reads, transforms, and persists (or clears if `transform` returns `nil`)
    /// the cursor state for `scope` under the process-wide per-file lock.
    @discardableResult
    public func mutate(
        scope: String = "default",
        transform: (DeckCursorState?) -> DeckCursorState?
    ) throws -> DeckCursorState? {
        guard let url = fileURL(for: scope) else {
            throw DeckStorageError.containerUnavailable
        }
        return try CursorFileLockRegistry.shared.withLock(for: url) {
            let current = loadUnlocked(at: url)
            let updated = transform(current)
            if let updated {
                try saveUnlocked(updated, at: url)
            } else {
                try StorageIO.removeFileIfPresent(at: url)
            }
            return updated
        }
    }

    private func loadUnlocked(at url: URL) -> DeckCursorState? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DeckCursorState.self, from: data)
    }

    private func saveUnlocked(_ state: DeckCursorState, at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: url, options: StorageIO.atomicWriteOptions)
    }
}
