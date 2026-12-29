// SPDX-License-Identifier: GPL-3.0-or-later
// Per-song loudness records for the loudness-balance setting.
//
// A song is measured once, while it plays, and the result is kept on disk so
// later plays start at the balanced level with no analysis pass and no delay.
// The key includes size + modification date so an edited file is re-measured.

import Foundation

/// One measured song (integrated LUFS plus how much audio went into it).
public struct LoudnessRecord: Codable, Sendable, Equatable {
    public var lufs: Float
    public var seconds: Double
    public var measuredAt: Date

    public init(lufs: Float, seconds: Double, measuredAt: Date = Date()) {
        self.lufs = lufs
        self.seconds = seconds
        self.measuredAt = measuredAt
    }
}

/// JSON-backed record store (actor-isolated so the app never blocks on disk).
public actor LoudnessBalanceStore {
    public static let shared = LoudnessBalanceStore()

    private let url: URL?
    private var records: [String: LoudnessRecord] = [:]
    private var loaded = false

    public init(url: URL? = LoudnessBalanceStore.defaultURL()) {
        self.url = url
    }

    /// Cache file under Application Support / MIDIPlayer.
    public static func defaultURL() -> URL? {
        guard
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first
        else { return nil }
        return base.appendingPathComponent("MIDIPlayer", isDirectory: true)
            .appendingPathComponent("loudness-cache.json")
    }

    /// Identity of a song for caching purposes (path + size + mtime).
    public nonisolated static func key(for url: URL) -> String {
        // `FileManager` attributes are read fresh every time; URL resource
        // values can be cached per instance.
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? -1
        let stamp = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        return url.path + "|" + String(size) + "|" + String(Int(stamp))
    }

    public func record(for url: URL) -> LoudnessRecord? {
        loadIfNeeded()
        return records[Self.key(for: url)]
    }

    public func store(_ record: LoudnessRecord, for url: URL) {
        loadIfNeeded()
        records[Self.key(for: url)] = record
        persist()
    }

    public func removeAll() {
        records.removeAll()
        persist()
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let url, let data = try? Data(contentsOf: url) else { return }
        records = (try? JSONDecoder().decode([String: LoudnessRecord].self, from: data)) ?? [:]
    }

    private func persist() {
        guard let url else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(records)
            try data.write(to: url, options: .atomic)
        } catch {
            // A failed cache write must never affect playback.
        }
    }
}
