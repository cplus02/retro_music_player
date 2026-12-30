// SPDX-License-Identifier: GPL-3.0-or-later
// Playlist persistence schema (design package p.10, exact JSON field
// names; no invented keys). Queue items copy list items; edits set dirty.

import Foundation
import MidiEngineKit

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

    public init(
        id: UUID = UUID(), title: String, bookmark: Data, fallbackPath: String,
        durationSec: Double? = nil, standard: String? = nil
    ) {
        self.id = id
        self.title = title
        self.bookmark = bookmark
        self.fallbackPath = fallbackPath
        self.durationSec = durationSec
        self.standard = standard
    }

    enum CodingKeys: String, CodingKey {
        case id, title, bookmark, fallbackPath, durationSec, standard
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
        items = (try? c.decode([PlaylistItem].self, forKey: .items)) ?? []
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
}
