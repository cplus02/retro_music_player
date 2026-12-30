// SPDX-License-Identifier: GPL-3.0-or-later
// Playlist persistence schema (design package p.10, exact JSON field
// names; no invented keys). Queue items copy list items; edits set dirty.

import CryptoKit
import Foundation
import MidiEngineKit

/// Fixed namespace for legacy item-id repair when no owning document/list
/// id is available (bare queue sessions); any constant works because the
/// derived ids only need to be stable for a given legacy payload.
let legacyItemRepairNamespace = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

/// Repeat mode for the playback queue (independent from in-song Loop).
public enum RepeatMode: String, Sendable, Codable, CaseIterable {
    case off
    case all
    case one
}

/// One queue/library track reference (persisted per p.10 schema).
public struct PlaylistItem: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var title: String
    public var bookmark: Data
    public var fallbackPath: String
    public var durationSec: Double?
    public var standard: String?
    /// Per-item routing override; nil = legacy item, resolved through the
    /// per-file preferences (see `ItemRouting.resolved(_:preferences:)`).
    public var routing: ItemRouting?

    public init(
        id: UUID = UUID(), title: String, bookmark: Data, fallbackPath: String,
        durationSec: Double? = nil, standard: String? = nil, routing: ItemRouting? = nil
    ) {
        self.id = id
        self.title = title
        self.bookmark = bookmark
        self.fallbackPath = fallbackPath
        self.durationSec = durationSec
        self.standard = standard
        self.routing = routing
    }

    enum CodingKeys: String, CodingKey {
        case id, title, bookmark, fallbackPath, durationSec, standard, routing
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        // Bookmark is base64 in JSON (Data decodes it automatically).
        bookmark = (try? c.decode(Data.self, forKey: .bookmark)) ?? Data()
        fallbackPath = try c.decode(String.self, forKey: .fallbackPath)
        durationSec = try c.decodeIfPresent(Double.self, forKey: .durationSec)
        let stored = try c.decodeIfPresent(String.self, forKey: .standard)
        standard = stored == "待辨識" ? nil : stored
        routing = try? c.decodeIfPresent(ItemRouting.self, forKey: .routing) ?? nil
    }
}

extension PlaylistItem {
    /// Mirror of `ItemRouting.resolved(_:preferences:)`.
    public static func resolved(
        _ item: PlaylistItem, preferences: SongPreferencesStore
    ) -> ItemRouting {
        ItemRouting.resolved(item, preferences: preferences)
    }

    /// The effective routing for this item (see `ItemRouting.resolved`).
    public func resolvedRouting(preferences: SongPreferencesStore) -> ItemRouting {
        ItemRouting.resolved(self, preferences: preferences)
    }

    /// A copy with a fresh identity; routing and every other field are kept,
    /// so a list item and its queue (or other-list) copy can be addressed —
    /// and have their routing set — independently.
    func withIndependentID() -> PlaylistItem {
        var copy = self
        copy.id = UUID()
        return copy
    }

    /// Deterministic replacement identity for a legacy duplicate occurrence:
    /// derived from the owning namespace (the document id, or the session's
    /// source list id), the duplicated id, and the occurrence number —
    /// never random. Re-reading the same legacy bytes therefore repairs to
    /// the same ids every time (a row addressed from one read is found by
    /// the next), while different lists repair to different ids.
    /// `attempt` only advances when a candidate would collide with an id
    /// already in use; it is part of the derivation, so the result stays
    /// stable across reads of the same bytes.
    static func deterministicReplacementID(
        namespace: UUID, originalID: UUID, occurrence: Int, attempt: Int = 0
    ) -> UUID {
        var hasher = SHA256()
        let seed = "\(namespace.uuidString)|\(originalID.uuidString)|\(max(occurrence, 0))|\(max(attempt, 0))"
        hasher.update(data: Data(seed.utf8))
        var bytes = [UInt8](hasher.finalize().map { $0 }.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14],
                bytes[15]
            ))
    }
}

extension Array where Element == PlaylistItem {
    /// Copies with fresh ids, preserving order and every other field.
    func withIndependentIDs() -> [PlaylistItem] {
        map { $0.withIndependentID() }
    }

    /// Repairs duplicate ids carried by legacy documents/sessions: the
    /// first occurrence keeps its id, later duplicates get deterministic
    /// ids derived from `namespace` (never random, so repeated reads of
    /// the same file agree). Identity is what selection/routing address,
    /// so duplicates would make occurrences indistinguishable. Routing is
    /// preserved, and unique ids are never touched.
    func uniquingItemIDs(namespace: UUID = legacyItemRepairNamespace) -> [PlaylistItem] {
        // Reserve every original id up front so a derived id can never
        // steal the identity of a later first occurrence.
        let reserved = Set(map(\.id))
        var derived = Set<UUID>()
        var occurrenceByID: [UUID: Int] = [:]
        return map { item in
            occurrenceByID[item.id, default: 0] += 1
            let occurrence = occurrenceByID[item.id] ?? 1
            if occurrence == 1 { return item }
            var attempt = 0
            var candidate = PlaylistItem.deterministicReplacementID(
                namespace: namespace, originalID: item.id, occurrence: occurrence)
            while reserved.contains(candidate) || derived.contains(candidate) {
                attempt += 1
                candidate = PlaylistItem.deterministicReplacementID(
                    namespace: namespace, originalID: item.id, occurrence: occurrence,
                    attempt: attempt)
            }
            derived.insert(candidate)
            var copy = item
            copy.id = candidate
            return copy
        }
    }
}

/// Per-item playback routing (standard lock or explicit playback source).
///
/// Stored on the `PlaylistItem` itself — in the playlist document for list
/// items, in the queue session for queue items — never in the per-file
/// `SongPreferencesStore`. The last write wins: every `setItemRouting`
/// call overwrites this value wholesale.
///
/// `PlaylistItem.routing == nil` means legacy data written before this
/// field existed: `resolved(_:preferences:)` then reads the per-file
/// preferences (playback source first, then standard override). An explicit
/// `.automatic` is *not* legacy nil — it resolves to `.automatic` and never
/// falls back to those older file preferences.
///
/// `MIDIStandard` is a `String`-raw `Codable` enum, so no custom codec is
/// needed for it; the custom `Codable` below only fixes a stable,
/// readable on-disk shape (`{"kind": "standard", "standard": "gs"}`) and
/// also accepts synthesized-enum and bare-string payloads.
public enum ItemRouting: Sendable, Codable, Equatable {
    case automatic
    case standard(MIDIStandard)
    case source(String)

    /// The locked standard, or nil for `.automatic` / `.source`.
    public var standard: MIDIStandard? {
        if case .standard(let standard) = self { return standard }
        return nil
    }

    /// The pinned playback source id, or nil for `.automatic` / `.standard`.
    public var source: String? {
        if case .source(let source) = self { return source }
        return nil
    }

    /// The effective routing for `item`. An explicit item routing always
    /// wins (`.automatic` included — it does not revive older file
    /// preferences). Only legacy items (`routing == nil`) consult
    /// `preferences`, where a remembered playback source outranks a
    /// remembered standard override.
    public static func resolved(
        _ item: PlaylistItem, preferences: SongPreferencesStore
    ) -> ItemRouting {
        if let routing = item.routing {
            if case .source(let source) = routing, source.isEmpty { return .automatic }
            return routing
        }
        guard let url = BookmarkResolver.resolve(item).url else { return .automatic }
        if let source = preferences.playbackSource(for: url) { return .source(source) }
        if let standard = preferences.standardOverride(for: url) { return .standard(standard) }
        return .automatic
    }

    enum CodingKeys: String, CodingKey {
        case kind, standard, source
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
            let raw = try? single.decode(String.self)
        {
            if raw == "automatic" {
                self = .automatic
            } else if let standard = MIDIStandard(rawValue: raw) {
                self = .standard(standard)
            } else {
                self = .source(raw)
            }
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let kind = try c.decodeIfPresent(String.self, forKey: .kind) {
            switch kind {
            case "automatic":
                self = .automatic
            case "standard":
                self = .standard(try Self.decodeStandard(from: c))
            case "source":
                self = .source(try Self.decodeSource(from: c))
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .kind, in: c,
                    debugDescription: "unknown ItemRouting kind \(kind)")
            }
            return
        }
        // Synthesized-enum style payloads: {"standard": …} / {"source": …}.
        if c.contains(.standard) {
            self = .standard(try Self.decodeStandard(from: c))
        } else if c.contains(.source) {
            self = .source(try Self.decodeSource(from: c))
        } else {
            self = .automatic
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .automatic:
            try c.encode("automatic", forKey: .kind)
        case .standard(let standard):
            try c.encode("standard", forKey: .kind)
            try c.encode(standard.rawValue, forKey: .standard)
        case .source(let source):
            try c.encode("source", forKey: .kind)
            try c.encode(source, forKey: .source)
        }
    }

    /// Standards decode either as a bare raw value or as a single-key
    /// `{ "_0": raw }` payload (synthesized associated-value shape).
    private static func decodeStandard(
        from c: KeyedDecodingContainer<CodingKeys>
    ) throws -> MIDIStandard {
        if let raw = try? c.decode(String.self, forKey: .standard),
            let standard = MIDIStandard(rawValue: raw)
        {
            return standard
        }
        let nested = try c.nestedContainer(keyedBy: NestedKeys.self, forKey: .standard)
        let raw = try nested.decode(String.self, forKey: .value)
        guard let standard = MIDIStandard(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(
                forKey: .standard, in: c,
                debugDescription: "unknown MIDIStandard raw value \(raw)")
        }
        return standard
    }

    private static func decodeSource(
        from c: KeyedDecodingContainer<CodingKeys>
    ) throws -> String {
        if let source = try? c.decode(String.self, forKey: .source) { return source }
        let nested = try c.nestedContainer(keyedBy: NestedKeys.self, forKey: .source)
        return try nested.decode(String.self, forKey: .value)
    }

    private enum NestedKeys: String, CodingKey {
        case value = "_0"
    }
}

/// Persisted playlist document (one file per list, exact p.10 fields).
public struct PlaylistDocument: Sendable, Codable, Equatable {
    public var schemaVersion: Int
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var modifiedAt: Date
    public var items: [PlaylistItem]
    /// 清單級「跳過短曲」設定；nil = 未覆寫（沿用系統級）。schemaVersion 1
    /// 即納入，舊檔無此欄位解碼為 nil。
    public var shortTrackSkip: ShortTrackSkipPreference?
    public var parentFolderID: UUID?

    public init(
        id: UUID = UUID(), name: String, createdAt: Date = Date(),
        modifiedAt: Date = Date(), items: [PlaylistItem] = [],
        shortTrackSkip: ShortTrackSkipPreference? = nil,
        parentFolderID: UUID? = nil
    ) {
        schemaVersion = 1
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.items = items
        self.shortTrackSkip = shortTrackSkip
        self.parentFolderID = parentFolderID
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, createdAt, modifiedAt, items, shortTrackSkip, parentFolderID
    }

    static var iso8601: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }

    static var iso8601Fallback: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        // Dates are ISO8601 strings per p.10 (tolerate timeInterval too).
        if let s = try? c.decode(String.self, forKey: .createdAt),
            let d = Self.iso8601.date(from: s) ?? Self.iso8601Fallback.date(from: s)
        {
            createdAt = d
        } else if let t = try? c.decode(Double.self, forKey: .createdAt) {
            createdAt = Date(timeIntervalSince1970: t)
        } else {
            createdAt = Date()
        }
        if let s = try? c.decode(String.self, forKey: .modifiedAt),
            let d = Self.iso8601.date(from: s) ?? Self.iso8601Fallback.date(from: s)
        {
            modifiedAt = d
        } else if let t = try? c.decode(Double.self, forKey: .modifiedAt) {
            modifiedAt = Date(timeIntervalSince1970: t)
        } else {
            modifiedAt = Date()
        }
        // Namespace = this document's own id: normal documents/ids are
        // untouched, and legacy duplicates repair to the same ids on
        // every read of this file (and to different ids in other lists).
        items =
            ((try? c.decode([PlaylistItem].self, forKey: .items)) ?? [])
            .uniquingItemIDs(namespace: id)
        shortTrackSkip = try? c.decodeIfPresent(
            ShortTrackSkipPreference.self, forKey: .shortTrackSkip)
        parentFolderID = try? c.decodeIfPresent(UUID.self, forKey: .parentFolderID)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(Self.iso8601.string(from: createdAt), forKey: .createdAt)
        try c.encode(Self.iso8601.string(from: modifiedAt), forKey: .modifiedAt)
        try c.encode(items, forKey: .items)
        try c.encodeIfPresent(shortTrackSkip, forKey: .shortTrackSkip)
        try c.encodeIfPresent(parentFolderID, forKey: .parentFolderID)
    }
}

/// 「跳過 N 秒以下樂曲」偏好。清單級存於 `PlaylistDocument.shortTrackSkip`
/// （nil = 未覆寫，沿用系統級），系統級存於 SettingsStore。門檻以 1.0x
/// 原長判定（不受倍速影響），`<= N` 秒視為短曲；初始化與解碼一律 clamp。
public struct ShortTrackSkipPreference: Sendable, Codable, Equatable {
    public static let defaultThresholdSeconds = 10
    public static let minThresholdSeconds = 1
    public static let maxThresholdSeconds = 600

    public var enabled: Bool
    public var thresholdSeconds: Int

    public init(
        enabled: Bool = false,
        thresholdSeconds: Int = ShortTrackSkipPreference.defaultThresholdSeconds
    ) {
        self.enabled = enabled
        self.thresholdSeconds = Self.clamped(thresholdSeconds)
    }

    public static func clamped(_ seconds: Int) -> Int {
        min(max(seconds, minThresholdSeconds), maxThresholdSeconds)
    }

    /// 只在啟用且時長已知（非 nil、有限）並 `<= N` 秒時跳過；未知預檢時長
    /// （nil）不跳，交由載入後的實際曲長複檢。
    public func shouldSkip(durationSeconds: Double?) -> Bool {
        guard enabled, let duration = durationSeconds, duration.isFinite else { return false }
        return duration <= Double(thresholdSeconds)
    }

    enum CodingKeys: String, CodingKey {
        case enabled, thresholdSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        thresholdSeconds = Self.clamped(
            try c.decodeIfPresent(Int.self, forKey: .thresholdSeconds)
                ?? Self.defaultThresholdSeconds)
    }
}

/// Library row summary (scanned, not persisted separately).
public struct PlaylistSummary: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var count: Int
    public var modifiedAt: Date
    public var isUnreadable: Bool
    public var needsUpdate: Bool
    public var parentFolderID: UUID?

    public init(
        id: UUID, name: String, count: Int, modifiedAt: Date,
        isUnreadable: Bool = false, needsUpdate: Bool = false,
        parentFolderID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.count = count
        self.modifiedAt = modifiedAt
        self.isUnreadable = isUnreadable
        self.needsUpdate = needsUpdate
        self.parentFolderID = parentFolderID
    }
}

/// Queue session snapshot (autosaved with 500ms debounce, restores paused).
public struct QueueSession: Sendable, Codable, Equatable {
    public var schemaVersion: Int
    public var items: [PlaylistItem]
    public var currentIndex: Int?
    public var shuffleEnabled: Bool
    public var repeatMode: RepeatMode
    public var sourceListID: UUID?
    /// 資料夾快照來源；與 sourceListID 互斥，同時有值以 sourceListID 為準。
    public var sourceFolderID: UUID?

    public init(
        items: [PlaylistItem] = [], currentIndex: Int? = nil,
        shuffleEnabled: Bool = false, repeatMode: RepeatMode = .off,
        sourceListID: UUID? = nil, sourceFolderID: UUID? = nil
    ) {
        schemaVersion = 1
        self.items = items
        self.currentIndex = currentIndex
        self.shuffleEnabled = shuffleEnabled
        self.repeatMode = repeatMode
        self.sourceListID = sourceListID
        self.sourceFolderID = sourceListID == nil ? sourceFolderID : nil
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, items, currentIndex, shuffleEnabled, repeatMode, sourceListID, sourceFolderID
    }

    /// Legacy sessions may omit any field (notably sourceFolderID and the
    /// items' routing); both source ids present resolves to the list id.
    /// Duplicate item ids from old files are uniqued (first occurrence
    /// keeps its id) so selection/routing stay per-occurrence.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        sourceListID = try c.decodeIfPresent(UUID.self, forKey: .sourceListID)
        // Namespace = the source list id when present: repeated reads of
        // the same session repair duplicates to the same ids.
        items =
            ((try? c.decode([PlaylistItem].self, forKey: .items)) ?? [])
            .uniquingItemIDs(namespace: sourceListID ?? legacyItemRepairNamespace)
        currentIndex = try c.decodeIfPresent(Int.self, forKey: .currentIndex)
        shuffleEnabled = try c.decodeIfPresent(Bool.self, forKey: .shuffleEnabled) ?? false
        repeatMode = try c.decodeIfPresent(RepeatMode.self, forKey: .repeatMode) ?? .off
        sourceFolderID =
            sourceListID == nil
            ? ((try? c.decodeIfPresent(UUID.self, forKey: .sourceFolderID)) ?? nil) : nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(items, forKey: .items)
        try c.encodeIfPresent(currentIndex, forKey: .currentIndex)
        try c.encode(shuffleEnabled, forKey: .shuffleEnabled)
        try c.encode(repeatMode, forKey: .repeatMode)
        try c.encodeIfPresent(sourceListID, forKey: .sourceListID)
        try c.encodeIfPresent(sourceFolderID, forKey: .sourceFolderID)
    }
}
