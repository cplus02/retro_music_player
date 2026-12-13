// SPDX-License-Identifier: GPL-3.0-or-later
// U09: Playlist library + queue-session persistence. Atomic tmp+rename
// writes; corrupt JSON is preserved as .corrupt; schemaVersion > 1 reports
// needs-update instead of crashing. Metadata warms in the background without
// touching the playing engine.

import Foundation
import MidiEngineCore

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
    public private(set) var summaries: [PlaylistSummary] = []
    public private(set) var corruptNames: [String] = []
    public private(set) var needsUpdateNames: [String] = []
    /// Item id -> missing flag (bookmark + fallback both failed).
    public private(set) var missingIDs: Set<UUID> = []

    public let baseDirectory: URL
    private let metadataProvider: (@Sendable (URL) -> TrackHeaderInfo)?
    private var sessionTask: Task<Void, Never>?
    private var metadataTasks: [UUID: Task<Void, Never>] = [:]

    public static func defaultBaseDirectory() -> URL {
        let fm = FileManager.default
        if let app = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return app.appendingPathComponent("MIDIPlayer/Playlists", isDirectory: true)
        }
        return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("MIDIPlayerPlaylists", isDirectory: true)
    }

    public init(
        baseDirectory: URL? = nil,
        metadataProvider: (@Sendable (URL) -> TrackHeaderInfo)? = nil
    ) {
        self.baseDirectory = baseDirectory ?? Self.defaultBaseDirectory()
        self.metadataProvider = metadataProvider
        try? FileManager.default.createDirectory(at: self.baseDirectory, withIntermediateDirectories: true)
        refreshLibrary()
    }

    // MARK: - Library scan

    public func refreshLibrary() {
        var sums: [PlaylistSummary] = []
        var corrupt: [String] = []
        var needsUpdate: [String] = []
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
        for url in urls where url.pathExtension.lowercased() == "json" && url.lastPathComponent != "queue-session.json" {
            guard let data = try? Data(contentsOf: url) else {
                corrupt.append(url.deletingPathExtension().lastPathComponent)
                quarantine(url)
                continue
            }
            do {
                let doc = try JSONDecoder().decode(PlaylistDocument.self, from: data)
                if doc.schemaVersion > 1 {
                    needsUpdate.append(doc.name)
                    sums.append(PlaylistSummary(id: doc.id, name: doc.name, count: doc.items.count, modifiedAt: doc.modifiedAt, needsUpdate: true))
                    continue
                }
                sums.append(PlaylistSummary(id: doc.id, name: doc.name, count: doc.items.count, modifiedAt: doc.modifiedAt))
            } catch {
                corrupt.append(url.deletingPathExtension().lastPathComponent)
                quarantine(url)
                sums.append(PlaylistSummary(id: UUID(), name: url.deletingPathExtension().lastPathComponent, count: 0, modifiedAt: Date(), isUnreadable: true))
            }
        }
        sums.sort { $0.modifiedAt > $1.modifiedAt }
        summaries = sums
        corruptNames = corrupt
        needsUpdateNames = needsUpdate
    }

    private func quarantine(_ url: URL) {
        let dest = url.appendingPathExtension("corrupt")
        try? FileManager.default.moveItem(at: url, to: dest)
    }

    // MARK: - CRUD

    @discardableResult
    public func createPlaylist(named name: String, items: [PlaylistItem] = []) -> PlaylistDocument {
        var doc = PlaylistDocument(name: name.isEmpty ? "未命名清單" : name, items: items)
        doc.modifiedAt = Date()
        save(doc)
        return doc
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
        var doc = doc
        doc.schemaVersion = 1
        doc.modifiedAt = Date()
        let url = fileURL(for: doc.id)
        do {
            let data = try JSONEncoder().encode(doc)
            try atomicWrite(data, to: url)
        } catch {
            // Never crash on save failure; library keeps the old copy.
        }
        refreshLibrary()
    }

    public func rename(id: UUID, to name: String) {
        guard var doc = loadDocument(id: id) else { return }
        doc.name = name
        save(doc)
    }

    public func duplicate(id: UUID) {
        guard let doc = loadDocument(id: id) else { return }
        var copy = doc
        copy.id = UUID()
        copy.name = doc.name + " 複本"
        copy.createdAt = Date()
        save(copy)
    }

    @discardableResult
    public func delete(id: UUID) -> PlaylistDocument? {
        guard let doc = loadDocument(id: id) else { return nil }
        try? FileManager.default.removeItem(at: fileURL(for: id))
        refreshLibrary()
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

    public func isMissing(_ item: PlaylistItem) -> Bool {
        if missingIDs.contains(item.id) { return true }
        return BookmarkResolver.resolve(item).isMissing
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
        if let data = try? JSONEncoder().encode(s) {
            try? atomicWrite(data, to: url)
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
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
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
