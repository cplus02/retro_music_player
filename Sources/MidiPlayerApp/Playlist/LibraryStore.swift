// SPDX-License-Identifier: GPL-3.0-or-later
// LibraryStore library index: remembers where songs live (bookmark + path only,
// never copies files) and fills duration/format/standards in the background
// via the static inspectSong preflight (no engine, no audio, playback-safe).

import Foundation
import MidiEngineKit

/// One indexed song (the PlaylistItem stays the queue-compatible reference).
public struct LibraryEntry: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var item: PlaylistItem
    public var folderName: String
    public var formatDescription: String?
    /// Typed container from the latest inspection (nil before the first
    /// scan, or for rows scanned by an older inspector generation).
    public var container: SongContainer?
    public var durationSeconds: Double?
    /// Segment count from the latest inspection (nil = unscanned by an
    /// inspector generation that did not record it). 0 = zero-track file
    /// (no playable segments): queue logic skips it silently.
    public var segmentCount: Int?
    /// Detected standards as raw values (`mt32`, `gs`, `xg`, `gm2`, `gm1`).
    public var standards: [String]
    public var addedAt: Date
    public var inspected: Bool

    public init(
        id: UUID = UUID(), item: PlaylistItem, folderName: String,
        formatDescription: String? = nil, container: SongContainer? = nil,
        durationSeconds: Double? = nil, segmentCount: Int? = nil,
        standards: [String] = [], addedAt: Date = Date(), inspected: Bool = false
    ) {
        self.id = id
        self.item = item
        self.folderName = folderName
        self.formatDescription = formatDescription
        self.container = container
        self.segmentCount = segmentCount
        self.durationSeconds = durationSeconds
        self.standards = standards
        self.addedAt = addedAt
        self.inspected = inspected
    }

    /// Badge + grouping label for the primary detected standard.
    public var primaryStandardLabel: String {
        if container == .play5 { return "PLAY5" }
        return Self.displayName(for: standards.first)
    }

    public static func displayName(for raw: String?) -> String {
        SynthCategory.parse(raw).title
    }
}

/// Background song inspector (defaults to the LibraryStore static preflight, which
/// parses + prescans exactly like a load but creates no synth and never
/// touches engine state). Injectable for tests.
public typealias SongInspector = @Sendable (URL) async throws -> SongMetadata

private struct LibraryFile: Codable {
    var schemaVersion: Int = 1
    /// Detector generation that produced `entries` (absent in old files = 0).
    var inspectorVersion: Int?
    var entries: [LibraryEntry] = []
}

/// Atomic tmp+rename write (same crash-safe pattern as the playlist store).
func atomicWriteLibrary(_ data: Data, to url: URL) throws {
    let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString)")
    try data.write(to: tmp, options: .atomic)
    if FileManager.default.fileExists(atPath: url.path) {
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    } else {
        try FileManager.default.moveItem(at: tmp, to: url)
    }
}

@MainActor
@Observable
public final class LibraryStore {
    /// Cached path→duration and path→segmentCount tables, built together in
    /// one pass (each entry's bookmark resolved once) and rebuilt only when
    /// `revision` changes; previously every playlist row called
    /// `durationLookup()` and rebuilt a dictionary for all entries (the
    /// measured transient heap spike), and each table resolved every
    /// bookmark separately (2× the main-thread resolve cost per revision).
    private final class MetadataTablesCache {
        var durations: [String: Double]?
        var segments: [String: Int]?
        var revision = -1
    }
    private let metadataCache = MetadataTablesCache()

    /// Background-resolved bookmark cache, keyed by entry id and validated
    /// against the entry's current bookmark + fallbackPath. Main-thread
    /// table builders read ONLY this cache — they never resolve on the main
    /// actor. Filled by `refreshMissingAsync` and `runInspect` (both already
    /// resolve off the critical path); landing bumps `revision` (which also
    /// invalidates the metadata tables and `synthSignature` observers).
    private struct ResolutionCacheEntry: Equatable {
        var bookmark: Data
        var fallbackPath: String
        var fallbackKey: String
        var resolvedKey: String?
    }
    private var resolutionCache: [UUID: ResolutionCacheEntry] = [:]
    /// Injectable resolution (default `BookmarkResolver.resolve`). Tests
    /// inject a counting wrapper to assert zero main-thread resolves.
    var resolveBookmarkAction: @Sendable (PlaylistItem) -> ResolvedTrack = {
        BookmarkResolver.resolve($0)
    }
    private var resolutionRefreshGeneration = 0
    private var inspectGeneration = 0

    public private(set) var entries: [LibraryEntry] = []
    /// Bumps on every change of the index (add / remove / scan result), so a
    /// view can react without comparing whole entry arrays.
    public private(set) var revision = 0

    /// Bump when the detection logic (PreScanner / SysEx rules) changes: rows
    /// scanned by an older generation are scanned again in the background.
    /// 4: rows now also record segmentCount (zero-track files = 0).
    public static let currentInspectorVersion = 4

    public let directory: URL
    private var fileURL: URL { directory.appendingPathComponent("library.json") }
    private let inspector: SongInspector
    /// False = in-memory index: nothing is read from or written to disk.
    private let persists: Bool
    /// Shared persistence-failure record (see `PersistenceHealth`).
    public let health: PersistenceHealth
    private var inspectTask: Task<Void, Never>?
    /// Item id -> missing flag. View bodies only read this set; bookmark and
    /// file-system checks run on load / add / remove / inspect / foreground.
    public private(set) var missingIDs: Set<UUID> = []
    private var missingTask: Task<Void, Never>?

    public static func defaultDirectory() -> URL {
        AppPaths.applicationSupportDirectory
            .appendingPathComponent("MIDIPlayer", isDirectory: true)
    }

    /// - Parameter persists: false keeps the index in memory only (`library.json`
    ///   is neither read nor written) — for tests and previews.
    public init(
        directory: URL? = nil, inspector: SongInspector? = nil, persists: Bool = true,
        health: PersistenceHealth = PersistenceHealth()
    ) {
        self.directory = directory ?? Self.defaultDirectory()
        self.inspector = inspector ?? { url in try await MIDIPlayerEngine.inspectSong(url: url) }
        self.health = health
        self.persists = persists
        if persists {
            try? FileManager.default.createDirectory(
                at: self.directory, withIntermediateDirectories: true)
            load()
        }
        // Rows left unscanned by an earlier session (or invalidated by a newer
        // detector generation) finish in the background right away.
        if entries.contains(where: { !$0.inspected }) { scheduleInspect() }
        refreshMissingAsync()
    }

    // MARK: - Indexing (paths + bookmarks only; files are never copied)

    /// Registers MIDI files (folders expand recursively). Existing paths are
    /// skipped. Returns the number of newly indexed songs.
    @discardableResult
    public func add(urls: [URL]) -> Int {
        let files = MIDIFileIntake.midiFiles(in: urls)
        guard !files.isEmpty else { return 0 }
        var keys = knownPaths()
        var added = 0
        var addedItems: [PlaylistItem] = []
        for url in files {
            let key = Self.normalizedKey(url.path)
            guard !keys.contains(key) else { continue }
            keys.insert(key)
            let bookmark = (try? BookmarkResolver.makeBookmark(for: url)) ?? Data()
            let item = PlaylistItem(
                title: url.deletingPathExtension().lastPathComponent,
                bookmark: bookmark, fallbackPath: url.path)
            addedItems.append(item)
            let folder = url.deletingLastPathComponent().lastPathComponent
            entries.append(
                LibraryEntry(
                    item: item,
                    folderName: folder.isEmpty ? L10n.tr("copy.unknownFolderName") : folder))
            added += 1
        }
        if added > 0 {
            revision += 1
            save()
            scheduleInspect()
            refreshMissingAsync(for: addedItems)
        }
        return added
    }

    /// Index rows keyed by normalised file path (the key `SynthTrackCatalog`
    /// uses for playlist / queue items). Entries are also keyed by their
    /// bookmark-resolved path: bookmarks follow files across folder
    /// moves, so a moved collection's entries must still match items
    /// carrying the new path (fallback keys win on collision).
    public func entriesByNormalizedPath() -> [String: LibraryEntry] {
        var out: [String: LibraryEntry] = [:]
        out.reserveCapacity(entries.count)
        var seconds: [(key: String, entry: LibraryEntry)] = []
        for entry in entries {
            let cached = cachedResolution(for: entry)
            let key = cached?.fallbackKey ?? Self.normalizedKey(entry.item.fallbackPath)
            out[key] = entry
            if let resolvedKey = cached?.resolvedKey, resolvedKey != key {
                seconds.append((key: resolvedKey, entry: entry))
            }
        }
        for candidate in seconds {
            // An inspected entry's resolved path beats an uninspected
            // fallback entry at the same key: after an external move, a
            // sync/add in the stale-cache window can create such a duplicate
            // row (its own scan fills it in later); the inspected row's
            // metadata is the correct answer meanwhile. All-inspected
            // collisions keep the original fallback-wins precedence.
            if let existing = out[candidate.key] {
                if !existing.inspected, candidate.entry.inspected {
                    out[candidate.key] = candidate.entry
                }
            } else {
                out[candidate.key] = candidate.entry
            }
        }
        return out
    }

    /// Valid cached resolution for an entry (bookmark + fallback unchanged
    /// since the background resolve), else nil — never resolves here.
    private func cachedResolution(for entry: LibraryEntry) -> ResolutionCacheEntry? {
        guard let cached = resolutionCache[entry.id],
            cached.bookmark == entry.item.bookmark,
            cached.fallbackPath == entry.item.fallbackPath
        else { return nil }
        return cached
    }

    private func fallbackKey(for entry: LibraryEntry) -> String {
        cachedResolution(for: entry)?.fallbackKey
            ?? Self.normalizedKey(entry.item.fallbackPath)
    }

    /// Records one background resolution. Returns true when the cached
    /// value changed (callers then bump revision to invalidate tables).
    @discardableResult
    private func storeResolution(id: UUID, item: PlaylistItem, resolved: ResolvedTrack) -> Bool {
        let value = ResolutionCacheEntry(
            bookmark: item.bookmark,
            fallbackPath: item.fallbackPath,
            fallbackKey: Self.normalizedKey(item.fallbackPath),
            resolvedKey: resolved.url.map { Self.normalizedKey($0.path) })
        let changed = resolutionCache[id] != value
        resolutionCache[id] = value
        return changed
    }

    /// Builds both metadata tables in a single pass: fallback-path keys
    /// first, then one bookmark resolve per entry feeds both tables'
    /// current-path second keys (only when that entry has a value for the
    /// respective table). Semantics identical to the former pair of
    /// builders — same keys, values, and first-wins precedence.
    private func metadataTables() -> (durations: [String: Double], segments: [String: Int]) {
        if metadataCache.durations == nil || metadataCache.revision != revision {
            var durations: [String: Double] = [:]
            var segments: [String: Int] = [:]
            durations.reserveCapacity(entries.count)
            segments.reserveCapacity(entries.count)
            // One validation pass: fallback inserts now, resolved second-key
            // candidates collected for the second phase (precedence: fallback
            // last-wins first, then resolved first-wins). Unmoved files
            // (resolvedKey == fallbackKey) skip the second phase entirely.
            var seconds: [(key: String, sec: Double?, count: Int?)] = []
            seconds.reserveCapacity(entries.count)
            for entry in entries where entry.inspected {
                let cached = cachedResolution(for: entry)
                let key = cached?.fallbackKey ?? Self.normalizedKey(entry.item.fallbackPath)
                let sec = entry.durationSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                let count = entry.segmentCount
                if let sec { durations[key] = sec }
                if let count { segments[key] = count }
                if sec != nil || count != nil, let resolvedKey = cached?.resolvedKey,
                    resolvedKey != key
                {
                    seconds.append((key: resolvedKey, sec: sec, count: count))
                }
            }
            for candidate in seconds {
                if let sec = candidate.sec, durations[candidate.key] == nil {
                    durations[candidate.key] = sec
                }
                if let count = candidate.count, segments[candidate.key] == nil {
                    segments[candidate.key] = count
                }
            }
            metadataCache.durations = durations
            metadataCache.segments = segments
            metadataCache.revision = revision
        }
        return (metadataCache.durations ?? [:], metadataCache.segments ?? [:])
    }

    /// Cached path→duration table (built once, O(1) per row). Only entries
    /// the inspector completed count: `inspected` with a finite duration.
    /// Zero-second files (pure SysEx / reset dumps) are real knowledge —
    /// they enter the table with 0.0 so the short-track skip can drop them
    /// without a load.
    private func durationTable() -> [String: Double] {
        metadataTables().durations
    }

    /// 以檔案路徑查「已掃描出的時長」的查表函式（建一次、每列 O(1)）。
    /// 待播清單的項目建立時沒有時長，背景掃描完成後由這裡補上顯示。
    public func durationLookup() -> (PlaylistItem) -> Double? {
        let table = durationTable()
        return { item in table[Self.normalizedKey(item.fallbackPath)] }
    }

    /// 以已解析路徑直接查時長（搬移檔案的 `fallbackPath` 未命中時的第二鍵；
    /// 查表與 `durationLookup()` 共用同一份快取）。
    public func duration(forPath path: String) -> Double? {
        durationTable()[Self.normalizedKey(path)]
    }

    /// Cached path→segmentCount table (inspected rows that recorded one;
    /// 0 = zero-track file). Same dual-keying and revision cache as durations.
    private func segmentTable() -> [String: Int] {
        metadataTables().segments
    }

    /// 以佇列項目查已掃描出的 segmentCount（建一次查表、每項 O(1)）。
    /// nil = 未知（未掃描或舊掃描未記錄），交由靜態探測／載入複檢判定。
    public func segmentCountLookup() -> (PlaylistItem) -> Int? {
        let table = segmentTable()
        return { item in table[Self.normalizedKey(item.fallbackPath)] }
    }

    /// 以已解析路徑直接查 segmentCount（與 `duration(forPath:)` 同一第二鍵）。
    public func segmentCount(forPath path: String) -> Int? {
        segmentTable()[Self.normalizedKey(path)]
    }

    /// Forces a fresh background scan of these files: known rows are marked
    /// unscanned, unknown files are added (and scanned). Files are never touched.
    public func reinspect(urls: [URL]) {
        let keys = Set(urls.map { Self.normalizedKey($0.path) })
        guard !keys.isEmpty else { return }
        var changed = false
        var known = Set<String>()
        for idx in entries.indices {
            let key = Self.normalizedKey(entries[idx].item.fallbackPath)
            guard keys.contains(key) else { continue }
            known.insert(key)
            if entries[idx].inspected {
                entries[idx].inspected = false
                changed = true
            }
        }
        let unknown = urls.filter { !known.contains(Self.normalizedKey($0.path)) }
        if !unknown.isEmpty { add(urls: unknown) }  // schedules its own scan
        if changed {
            revision += 1
            save()
            scheduleInspect()
        }
    }

    /// Drops index rows only; the audio files on disk are never touched.
    public func remove(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let before = entries.count
        for entry in entries where ids.contains(entry.id) {
            resolutionCache[entry.id] = nil
        }
        entries.removeAll { ids.contains($0.id) }
        missingIDs.subtract(ids)
        if entries.count != before {
            revision += 1
            save()
        }
    }

    public func entry(forItemID id: UUID) -> LibraryEntry? {
        entries.first { $0.item.id == id }
    }

    /// Pure memory read: never resolves a bookmark or touches the file system
    /// from a view body.
    public func isMissing(_ entry: LibraryEntry) -> Bool {
        missingIDs.contains(entry.item.id)
    }

    /// Whole-index foreground refresh; resolution runs off the main actor and
    /// merges into `missingIDs`.
    public func refreshMissingAsync() {
        refreshMissingAsync(for: entries.map(\.item))
    }

    private func refreshMissingAsync(for items: [PlaylistItem]) {
        guard !items.isEmpty else { return }
        missingTask?.cancel()
        resolutionRefreshGeneration += 1
        let snapshot = items
        let resolver = resolveBookmarkAction
        missingTask = Task.detached(priority: .utility) { [weak self] in
            var missing = Set<UUID>()
            var resolutions: [(item: PlaylistItem, resolved: ResolvedTrack)] = []
            resolutions.reserveCapacity(snapshot.count)
            for item in snapshot {
                let resolved = resolver(item)
                if resolved.isMissing { missing.insert(item.id) }
                resolutions.append((item: item, resolved: resolved))
            }
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self else { return }
                let ids = Set(snapshot.map(\.id))
                self.missingIDs.subtract(ids)
                self.missingIDs.formUnion(missing)
                // Merge only this snapshot's resolutions; entries whose
                // bookmark/fallback changed since the snapshot are skipped
                // (a newer refresh will re-resolve them).
                var changed = false
                var indexByItemID: [UUID: Int] = [:]
                indexByItemID.reserveCapacity(self.entries.count)
                for (idx, entry) in self.entries.enumerated()
                where indexByItemID[entry.item.id] == nil {
                    indexByItemID[entry.item.id] = idx
                }
                for (item, resolved) in resolutions {
                    guard let idx = indexByItemID[item.id] else { continue }
                    let entry = self.entries[idx]
                    guard entry.item.bookmark == item.bookmark,
                        entry.item.fallbackPath == item.fallbackPath
                    else { continue }
                    if self.storeResolution(id: entry.id, item: entry.item, resolved: resolved) {
                        changed = true
                    }
                }
                if changed {
                    self.revision += 1
                    self.metadataCache.durations = nil
                }
            }
        }
    }

    // MARK: - Background LibraryStore preflight (playback-safe)

    /// Fills duration/format/standards for uninspected rows, one song at a
    /// time at background priority. The static preflight builds no synth and
    /// holds no engine reference, so a playing song is never disturbed.
    public func scheduleInspect() {
        inspectTask?.cancel()
        inspectGeneration += 1
        let inspector = self.inspector
        let resolver = resolveBookmarkAction
        let pending = entries.filter { !$0.inspected }
        // The whole loop (resolve + inspect) runs detached; the main actor
        // only merges each finished row (entry + resolution cache + missing
        // flag + revision) one at a time. Previously `runInspect` was a
        // MainActor-isolated method, so its per-entry bookmark resolves ran
        // on the main thread between awaits.
        inspectTask = Task.detached(priority: .background) { [weak self] in
            for var entry in pending {
                if Task.isCancelled { return }
                let resolved = resolver(entry.item)
                let url = resolved.url ?? URL(fileURLWithPath: entry.item.fallbackPath)
                guard let meta = try? await inspector(url) else {
                    await MainActor.run {
                        guard let self else { return }
                        if resolved.isMissing {
                            self.missingIDs.insert(entry.id)
                        } else {
                            self.missingIDs.remove(entry.id)
                        }
                    }
                    continue
                }
                if Task.isCancelled { return }
                entry.formatDescription = meta.formatDescription
                entry.container = meta.container
                entry.durationSeconds = meta.durationSeconds
                entry.segmentCount = meta.segmentCount
                entry.standards = meta.standards.map(\.rawValue)
                var item = entry.item
                item.durationSec = meta.durationSeconds
                let category =
                    entry.container == .play5
                    ? SynthCategory.play5 : SynthCategory.parse(entry.standards.first)
                item.standard = category == .unidentified ? nil : category.rawValue
                entry.item = item
                entry.inspected = true
                await MainActor.run {
                    guard let self,
                        let idx = self.entries.firstIndex(where: { $0.id == entry.id })
                    else { return }
                    if resolved.isMissing {
                        self.missingIDs.insert(entry.id)
                    } else {
                        self.missingIDs.remove(entry.id)
                    }
                    self.entries[idx] = entry
                    self.storeResolution(id: entry.id, item: entry.item, resolved: resolved)
                    self.revision += 1
                }
            }
            await MainActor.run { [weak self] in self?.save() }
        }
    }

    /// Test hook: waits until every indexed row is inspected (or times out).

    public func waitForInspection(timeout: TimeInterval = 30) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let generation = inspectGeneration
            if let task = inspectTask { await task.value }
            if generation == inspectGeneration, entries.allSatisfy(\.inspected) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return entries.allSatisfy(\.inspected)
    }
    /// Test hook: waits until the latest background resolution refresh has
    /// merged into the resolution cache (or times out).
    public func waitForResolutionRefresh(timeout: TimeInterval = 30) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let generation = resolutionRefreshGeneration
            if let task = missingTask { await task.value }
            if generation == resolutionRefreshGeneration { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
            let file = try? JSONDecoder().decode(LibraryFile.self, from: data),
            file.schemaVersion <= 1
        else { return }
        entries = file.entries
        if (file.inspectorVersion ?? 0) < Self.currentInspectorVersion {
            for idx in entries.indices { entries[idx].inspected = false }
        }
    }

    private func save() {
        guard persists else { return }
        let file = LibraryFile(
            inspectorVersion: Self.currentInspectorVersion, entries: entries)
        do {
            let data = try JSONEncoder().encode(file)
            try atomicWriteLibrary(data, to: fileURL)
            health.recordSuccess(.library)
        } catch {
            health.record(.library, error)
        }
    }

    func knownPaths() -> Set<String> {
        var out = Set<String>()
        for e in entries {
            out.insert(fallbackKey(for: e))
            if let key = cachedResolution(for: e)?.resolvedKey {
                out.insert(key)
            }
        }
        return out
    }

    nonisolated static func normalizedKey(_ path: String) -> String {
        SynthTrackCatalog.normalizedPath(path)
    }
}
