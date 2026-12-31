import Foundation

/// Resolved App Group container directory used by both deck snapshots and cursor state.
public struct AppGroupContainer: Equatable, Sendable {
    public let directoryURL: URL
    public let groupIdentifier: String?

    /// Explicitly constructs a container (useful for tests or custom storage directories).
    public init(directoryURL: URL, groupIdentifier: String? = nil) {
        self.directoryURL = directoryURL
        self.groupIdentifier = groupIdentifier
    }

    /// Resolves the first accessible App Group container in strict precedence order:
    /// 1. `environment["APP_GROUP_IDENTIFIER"]`
    /// 2. `bundle.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String`
    /// 3. `candidateGroupIdentifiers`
    ///
    /// Returns `nil` if none resolve via `fileManager.containerURL(forSecurityApplicationGroupIdentifier:)`.
    /// Never silently falls back to `temporaryDirectory`.
    public static func resolve(
        candidateGroupIdentifiers: [String],
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> AppGroupContainer? {
        let ordered = orderedCandidateIdentifiers(
            candidateGroupIdentifiers: candidateGroupIdentifiers,
            bundle: bundle,
            environment: environment
        )

        for identifier in ordered {
            if let url = fileManager.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
                return AppGroupContainer(directoryURL: url, groupIdentifier: identifier)
            }
        }

        return nil
    }

    static func orderedCandidateIdentifiers(
        candidateGroupIdentifiers: [String],
        bundle: Bundle,
        environment: [String: String]
    ) -> [String] {
        var rawCandidates: [String] = []
        if let envId = environment["APP_GROUP_IDENTIFIER"] {
            rawCandidates.append(envId)
        }
        if let plistId = bundle.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String {
            rawCandidates.append(plistId)
        }
        rawCandidates.append(contentsOf: candidateGroupIdentifiers)

        var seen = Set<String>()
        var result: [String] = []
        for candidate in rawCandidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}
