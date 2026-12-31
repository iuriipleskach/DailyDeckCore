# DailyDeckCore

Zero-dependency, Foundation-only Swift 6 package for atomic App Group widget decks and DST-proof daily rotation across iOS 17+, macOS 14+, and watchOS 10+.

## Architecture

- **Host App → Widget (Single Writer, Atomic Snapshot)**: `DeckFileStore<Item>` writes ISO-8601 JSON snapshots atomically (`.atomic`, no `NSFileCoordinator`) into a resolved `AppGroupContainer`.
- **Widget / App Intents → Cursor Store (Same App Group Container)**: `DeckCursorStore` persists per-scope cursor JSON files (`daily_deck_cursor_<sanitizedScope>.json`) in the exact same `AppGroupContainer` with intra-process `NSLock` serialization — no `UserDefaults` split-brain and no persistent `flock` (`0xdead10cc`).
- **DST- & Calendar-Proof Rotation**: `LocalDay` extracts Gregorian civil dates in `calendar.timeZone` (immune to Buddhist/Islamic/Japanese calendar settings) and uses Howard Hinnant's pure integer civil-day math (`daysFromCivil` / `civilFromDays`) plus noon-anchored `startOfDay(in:)` to survive DST spring-forward, midnight-DST (`America/Santiago`), and leap years.
- **Continuity-Preserving Deck Rebuilds**: `DeckBuilder.buildDeck` pins today's refreshed card, preserves up to `maxHistory` recent cards (`.suffix(maxHistory)`), feeds passive-read history into `effectiveRecentlySeen`, and performs weighted round-robin interleaving with global `dedupKey` deduplication. `DeckBuilder.reconcileConcurrentStep` preserves interactive widget taps made mid-sync.
- **Spoiler-Safe Timelines & Filtering**: `DeckRotationEngine` enforces morning spoiler prevention (clearing `ephemeralFlags` whenever `daysElapsed > 0` or generation changes to a different card while preserving `persistentFlags`), restores prior cards' ephemeral flags on `stepPrevious` via bounded FIFO history, supports read-only forward-walk predicate filtering (e.g., Lock Screen content safety), and renders/steps seamlessly on cold start via `DeckSnapshot.fallback`.

## Core Types

| File | Responsibility |
| --- | --- |
| `LocalDay.swift` | Gregorian civil day, pure integer arithmetic, safe `startOfDay(in:)`, zero-padded ASCII ISO-8601 `Codable` |
| `AppGroupContainer.swift` | Strict App Group resolution (`APP_GROUP_IDENTIFIER` env → `Info.plist` → candidates), returning `nil` on failure |
| `DeckModels.swift` | `ScopedDeck`, `DeckSnapshot`, `DeckStepMode`, `DeckCursorState`, `DeckTimelineEntry` |
| `DeckStorage.swift` | `DeckStorageError`, `DeckFileStore`, `DeckCursorStore` (with scope sanitization and atomic `mutate`) |
| `DeckBuilder.swift` | `DeckBucket`, `DeckBuilder.buildDeck`, `DeckBuilder.reconcileConcurrentStep` |
| `DeckRotationEngine.swift` | `resolvedEntry`, `buildTimeline`, `nextRefreshDate`, `stepNext`, `stepPrevious`, ephemeral & persistent flags |

## Usage

Add `DailyDeckCore` via Swift Package Manager (`swift-tools-version: 6.0`):

```swift
import DailyDeckCore
```

Run the test suite:

```bash
swift test
```
