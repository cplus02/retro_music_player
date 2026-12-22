// SPDX-License-Identifier: GPL-3.0-or-later
// Playlist library + queue-session persistence. Atomic tmp+rename
// writes; corrupt JSON is preserved as .corrupt; schemaVersion > 1 reports
// needs-update instead of crashing. Metadata warms in the background without
// touching the playing engine.

import Foundation
import MidiEngineKit

/// Lightweight header metadata (title/duration/standard display string).
public struct TrackHeaderInfo: Sendable, Equatable {
    public var title: String?
    public var durationSec: Double?
    public var standard: String?

    public init(title: String? = nil, durationSec: Double? = nil, standard: String? = nil) {
        self.title = title
        self.durationSec = durationSec
        self.standard = standard
    }
}

@MainActor
@Observable
public final class PlaylistStore {
    @ObservationIgnored private(set) var revision = 0
    public private(set) var summaries: [PlaylistSummary] = [] {
        didSet { revision &+= 1 }
    }
    public private(set) var corruptNames: [String] = []
    public private(set) var needsUpdateNames: [String] = []
    /// Item id -> missing flag (bookmark + fallback both failed).
    public private(set) var missingIDs: Set<UUID> = []

    public let baseDirectory: URL
    private let metadataProvider: (@Sendable (URL) -> TrackHeaderInfo)?
    /// Shared persistence-failure record (see `PersistenceHealth`).
    public let health: PersistenceHealth
    private var sessionTask: Task<Void, Never>?
    /// Off-main file checks for the whole index/queue (foreground refresh).
    private var missingTask: Task<Void, Never>?
    private var metadataTasks: [UUID: Task<Void, Never>] = [:]

    public static func defaultBaseDirectory() -> URL {
        AppPaths.applicationSupportDirectory
            .appendingPathComponent("MIDIPlayer/Playlists", isDirectory: true)
    }

    public init(
        baseDirectory: URL? = nil,
        metadataProvider: (@Sendable (URL) -> TrackHeaderInfo)? = nil,
        health: PersistenceHealth = PersistenceHealth()
    ) {
        self.baseDirectory = baseDirectory ?? Self.defaultBaseDirectory()
        self.metadataProvider = metadataProvider
        self.health = health
        do {
            try FileManager.default.createDirectory(
                at: self.baseDirectory, withIntermediateDirectories: true)
        } catch {
            self.health.record(.playlists, error)
        }
        refreshLibrary()
    }

    // MARK: - Library scan

    public func refreshLibrary() {
        var sums: [PlaylistSummary] = []
        var corrupt: [String] = []
        var needsUpdate: [String] = []
        let fm = FileManager.default
        let urls =
            (try? fm.contentsOfDirectory(
                at: baseDirectory, includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])) ?? []
        for url in urls
        where url.pathExtension.lowercased() == "json"
            && url.lastPathComponent != "queue-session.json"
        {
            guard let data = try? Data(contentsOf: url) else {
                corrupt.append(url.deletingPathExtension().lastPathComponent)
                quarantine(url)
                continue
            }
            do {
                let doc = try JSONDecoder().decode(PlaylistDocument.self, from: data)
                if doc.schemaVersion > 1 {
                    needsUpdate.append(doc.name)
                    sums.append(
                        PlaylistSummary(
                            id: doc.id, name: doc.name, count: doc.items.count,
                            modifiedAt: doc.modifiedAt, needsUpdate: true))
                    continue
                }
                sums.append(
                    PlaylistSummary(
                        id: doc.id, name: doc.name, count: doc.items.count,
                        modifiedAt: doc.modifiedAt))
            } catch {
                corrupt.append(url.deletingPathExtension().lastPathComponent)
                quarantine(url)
                sums.append(
                    PlaylistSummary(
                        id: UUID(), name: url.deletingPathExtension().lastPathComponent, count: 0,
                        modifiedAt: Date(), isUnreadable: true))
            }
        }
        summaries = applyingCustomOrder(to: sums)
        corruptNames = corrupt
        needsUpdateNames = needsUpdate
    }

    // MARK: - Sidebar order (user drag order)

    private var orderFileURL: URL { baseDirectory.appendingPathComponent("playlist-order.order") }

    private func loadCustomOrder() -> [UUID] {
        guard let data = try? Data(contentsOf: orderFileURL),
            let ids = try? JSONDecoder().decode([UUID].self, from: data)
        else { return [] }
        return ids
    }

    /// 使用者排過的清單依其順序；沒排過的（例如新建）依修改時間新到舊放在最上面。
    /// 從沒排過序時（沒有順序檔）與舊行為相同：全部依修改時間新到舊。
    private func applyingCustomOrder(to sums: [PlaylistSummary]) -> [PlaylistSummary] {
        let order = loadCustomOrder()
        let rank = Dictionary(
            order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let unranked = sums.filter { rank[$0.id] == nil }.sorted { $0.modifiedAt > $1.modifiedAt }
        let ranked = sums.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
        return unranked + ranked
    }

    /// 側欄拖拉排序：只改顯示順序（寫入順序檔），不動各清單內容與修改時間。
    public func moveSummaries(from source: IndexSet, to destination: Int) {
        var ids = summaries.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        do {
            let data = try JSONEncoder().encode(ids)
            try atomicWrite(data, to: orderFileURL)
            health.recordSuccess(.playlists)
        } catch {
            health.record(.playlists, error)
        }
        summaries = applyingCustomOrder(to: summaries)
    }

    private func quarantine(_ url: URL) {
        let dest = url.appendingPathExtension("corrupt")
        do {
            try FileManager.default.moveItem(at: url, to: dest)
        } catch {
            health.record(.playlists, error)
        }
    }

    // MARK: - CRUD

    @discardableResult
    public func createPlaylist(
        named name: String, items: [PlaylistItem] = [],
        shortTrackSkip: ShortTrackSkipPreference? = nil
    ) -> PlaylistDocument {
        var doc = PlaylistDocument(
            name: name.isEmpty ? L10n.tr("copy.untitledList") : name, items: items,
            shortTrackSkip: shortTrackSkip)
        doc.modifiedAt = Date()
        save(doc)
        return doc
    }

    /// Writes the list-level short-track-skip preference (nil clears the
    /// override so the list inherits the system default). Deliberately does
    /// NOT go through `save(_:)`: the preference is not a content edit, so
    /// `modifiedAt` (and thus the sidebar order) stays untouched.
    public func updateShortTrackSkip(
        _ preference: ShortTrackSkipPreference?, for listID: UUID
    ) {
        guard var doc = loadDocument(id: listID) else { return }
        doc.shortTrackSkip = preference
        let url = fileURL(for: doc.id)
        do {
            let data = try JSONEncoder().encode(doc)
            try atomicWrite(data, to: url)
            health.recordSuccess(.playlists)
        } catch {
            health.record(.playlists, error)
        }
        // No refreshLibrary(): the preference is not part of the summary
        // (name/count/modifiedAt all unchanged), so summaries already match
        // what a full rescan would produce.
    }

    public func loadDocument(id: UUID) -> PlaylistDocument? {
        let url = fileURL(for: id)
        guard let data = try? Data(contentsOf: url),
            let doc = try? JSONDecoder().decode(PlaylistDocument.self, from: data),
            doc.schemaVersion <= 1
        else { return nil }
        return doc
    }

    public func save(_ doc: PlaylistDocument) {
        _ = saveReportingResult(doc)
    }

    /// Writes one list and reports whether the bytes reached disk. Callers
    /// that keep derived state (the queue's dirty flag and source list) must
    /// branch on this result: `health` holds only the latest message per
    /// source, so a repeated failure records the identical text and looks
    /// unchanged.
    @discardableResult
    func saveReportingResult(_ doc: PlaylistDocument) -> Bool {
        var doc = doc
        doc.schemaVersion = 1
        doc.modifiedAt = Date()
        let url = fileURL(for: doc.id)
        var wrote = false
        do {
            let data = try JSONEncoder().encode(doc)
            try atomicWrite(data, to: url)
            health.recordSuccess(.playlists)
            wrote = true
        } catch {
            // Never crash on save failure; record for UI banner and keep old copy.
            health.record(.playlists, error)
        }
        // Own-change fast path: update only this list's summary (a full
        // refreshLibrary() would re-read and re-decode every other list —
        // the measured dominant cost of every mutation). On write failure
        // the on-disk copy is still the old one, so the existing summary
        // stays correct untouched.
        if wrote { upsertSummary(for: doc) }
        return wrote
    }

    /// Replaces (or inserts) one list's summary and re-applies the sidebar
    /// order — the same result `refreshLibrary()` would compute for this
    /// list, without touching any other file. A previously unreadable
    /// summary for this id (random UUID, keyed by file stem) is superseded.
    private func upsertSummary(for doc: PlaylistDocument) {
        summaries.removeAll { $0.isUnreadable && $0.name == doc.id.uuidString }
        corruptNames.removeAll { $0 == doc.id.uuidString }
        needsUpdateNames.removeAll { $0 == doc.name }
        let summary = PlaylistSummary(
            id: doc.id, name: doc.name, count: doc.items.count,
            modifiedAt: doc.modifiedAt)
        if let idx = summaries.firstIndex(where: { $0.id == doc.id }) {
            summaries[idx] = summary
        } else {
            summaries.append(summary)
        }
        summaries = applyingCustomOrder(to: summaries)
    }

    /// Renames a list. Whitespace is trimmed; an empty result is ignored.
    public func rename(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var doc = loadDocument(id: id) else { return }
        doc.name = trimmed
        save(doc)
    }

    @discardableResult
    public func duplicate(id: UUID) -> PlaylistDocument? {
        guard let doc = loadDocument(id: id) else { return nil }
        var copy = doc
        copy.id = UUID()
        copy.name = doc.name + L10n.tr("ui.544689de04")
        copy.createdAt = Date()
        save(copy)
        return loadDocument(id: copy.id) ?? copy
    }

    @discardableResult
    public func delete(id: UUID) -> PlaylistDocument? {
        guard let doc = loadDocument(id: id) else { return nil }
        var removed = false
        do {
            try FileManager.default.removeItem(at: fileURL(for: id))
            health.recordSuccess(.playlists)
            removed = true
        } catch {
            health.record(.playlists, error)
        }
        if removed { summaries.removeAll { $0.id == id } }
        return doc
    }

    public func restore(_ doc: PlaylistDocument) {
        save(doc)
    }

    // MARK: - Items

    public func addFiles(_ urls: [URL], to id: UUID) {
        guard var doc = loadDocument(id: id) else { return }
        for url in urls {
            let item = makeItem(for: url)
            doc.items.append(item)
            warmMetadata(item: item, listID: doc.id)
        }
        save(doc)
    }

    /// Appends ready-made items, skipping songs the list already holds
    /// (same normalized path). New entries get a fresh id so the same item
    /// can be added to several lists without id clashes.
    @discardableResult
    public func appendItems(
        _ items: [PlaylistItem], to listID: UUID
    ) -> (added: Int, skippedDuplicates: Int) {
        guard var doc = loadDocument(id: listID) else { return (0, 0) }
        var seen = Set(doc.items.map { SynthTrackCatalog.key(for: $0) })
        var added = 0
        var skipped = 0
        for item in items {
            let key = SynthTrackCatalog.key(for: item)
            if seen.contains(key) {
                skipped += 1
                continue
            }
            seen.insert(key)
            var copy = item
            copy.id = UUID()
            doc.items.append(copy)
            added += 1
        }
        if added > 0 { save(doc) }
        return (added, skipped)
    }

    /// Removes entries from the list only; files on disk are never touched.
    public func removeItems(ids: Set<UUID>, from listID: UUID) {
        guard !ids.isEmpty, var doc = loadDocument(id: listID) else { return }
        let before = doc.items.count
        doc.items.removeAll { ids.contains($0.id) }
        missingIDs.subtract(ids)
        guard doc.items.count != before else { return }
        save(doc)
    }

    public func moveItems(from source: IndexSet, to destination: Int, in listID: UUID) {
        guard var doc = loadDocument(id: listID) else { return }
        doc.items.move(fromOffsets: source, toOffset: destination)
        save(doc)
    }

    public func makeItem(for url: URL) -> PlaylistItem {
        let bookmark = (try? BookmarkResolver.makeBookmark(for: url)) ?? Data()
        var item = PlaylistItem(
            title: url.deletingPathExtension().lastPathComponent,
            bookmark: bookmark, fallbackPath: url.path)
        if let provider = metadataProvider {
            let info = provider(url)
            if let t = info.title, !t.isEmpty { item.title = t }
            item.durationSec = info.durationSec
            item.standard = info.standard
        } else {
            warmMetadata(item: item, listID: nil)
        }
        refreshMissing(item: item)
        return item
    }

    /// Low-priority header warm (never touches the playing engine; only
    /// fills title/duration/standard when the provider is set, else keeps
    /// filename + --:--).
    private func warmMetadata(item: PlaylistItem, listID: UUID?) {
        guard metadataProvider != nil else { return }
        // Metadata fill happens synchronously in makeItem when a provider
        // exists; this hook keeps the call site for future async parsing.
    }

    private func refreshMissing(item: PlaylistItem) {
        let r = BookmarkResolver.resolve(item)
        if r.isMissing { missingIDs.insert(item.id) } else { missingIDs.remove(item.id) }
    }

    public func refreshMissing(for items: [PlaylistItem]) {
        for item in items { refreshMissing(item: item) }
    }

    /// Foreground/deferred whole-index refresh: bookmark + file checks run
    /// off the main actor, then merge into the memory cache. View bodies only
    /// ever read `missingIDs`.
    public func refreshMissingAsync(for items: [PlaylistItem]) {
        guard !items.isEmpty else { return }
        missingTask?.cancel()
        let snapshot = items
        missingTask = Task.detached(priority: .utility) { [weak self] in
            var missing = Set<UUID>()
            for item in snapshot where BookmarkResolver.resolve(item).isMissing {
                missing.insert(item.id)
            }
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self else { return }
                let ids = Set(snapshot.map(\.id))
                self.missingIDs.subtract(ids)
                self.missingIDs.formUnion(missing)
            }
        }
    }

    /// Pure memory read: never resolves a bookmark or touches the file system
    /// from a view body. Refreshed on load / add / remove / relink / foreground.
    public func isMissing(_ item: PlaylistItem) -> Bool {
        missingIDs.contains(item.id)
    }

    public func relink(_ item: PlaylistItem, in listID: UUID, to newURL: URL) {
        guard var doc = loadDocument(id: listID) else { return }
        guard let idx = doc.items.firstIndex(where: { $0.id == item.id }) else { return }
        doc.items[idx] = BookmarkResolver.relinked(item, newURL: newURL)
        missingIDs.remove(item.id)
        save(doc)
    }

    // MARK: - Queue session (500ms debounce, restores paused)

    public func saveSession(_ session: QueueSession) {
        sessionTask?.cancel()
        sessionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.writeSession(session)
        }
    }

    public func saveSessionNow(_ session: QueueSession) {
        sessionTask?.cancel()
        writeSession(session)
    }

    private func writeSession(_ session: QueueSession) {
        var s = session
        s.schemaVersion = 1
        let url = baseDirectory.appendingPathComponent("queue-session.json")
        do {
            let data = try JSONEncoder().encode(s)
            try atomicWrite(data, to: url)
            health.recordSuccess(.playlists)
        } catch {
            health.record(.playlists, error)
        }
    }

    public func loadSession() -> QueueSession? {
        let url = baseDirectory.appendingPathComponent("queue-session.json")
        guard let data = try? Data(contentsOf: url),
            let s = try? JSONDecoder().decode(QueueSession.self, from: data)
        else { return nil }
        refreshMissing(for: s.items)
        return s
    }

    // MARK: - M3U

    public func exportM3U(listID: UUID, to url: URL) throws {
        guard let doc = loadDocument(id: listID) else { throw CocoaError.error(.fileNoSuchFile) }
        let rows = doc.items.map { item -> (path: String, title: String?, durationSec: Double?) in
            let resolved = BookmarkResolver.resolve(item)
            return (resolved.url?.path ?? item.fallbackPath, item.title, item.durationSec)
        }
        let text = M3UCodec.encode(items: rows, exportURL: url)
        guard let data = text.data(using: .utf8) else { throw CocoaError.error(.fileWriteUnknown) }
        try atomicWrite(data, to: url)
    }

    public func importM3U(from url: URL) -> (doc: PlaylistDocument, missing: Int) {
        let text: String
        if let data = try? Data(contentsOf: url) {
            text = M3UCodec.decodeText(from: data)
        } else {
            text = ""
        }
        let base = url.deletingLastPathComponent()
        let result = M3UCodec.decode(text, baseDirectory: base)
        var items: [PlaylistItem] = []
        for e in result.entries {
            let fileURL = URL(fileURLWithPath: e.path)
            var item = makeItem(for: fileURL)
            if let t = e.title, !t.isEmpty { item.title = t }
            if let d = e.durationSec { item.durationSec = d }
            items.append(item)
        }
        let name = url.deletingPathExtension().lastPathComponent
        let doc = createPlaylist(named: name, items: items)
        refreshMissing(for: items)
        return (doc, result.missingCount)
    }

    // MARK: - Paths + atomic write

    func fileURL(for id: UUID) -> URL {
        baseDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString)")
        try data.write(to: tmp, options: .atomic)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    // MARK: - Default header probe (lightweight, off the audio path)

    /// Best-effort filename probe used when no provider is injected.
    /// Real duration/standard arrive after first load via the engine.
    public static func defaultHeader(for url: URL) -> TrackHeaderInfo {
        TrackHeaderInfo(title: url.deletingPathExtension().lastPathComponent)
    }
}
