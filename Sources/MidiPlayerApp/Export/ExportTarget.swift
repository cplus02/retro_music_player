// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

// MARK: - Export targets (single / batch WAV)

/// One exportable song (already resolved to a readable file URL).
public struct ExportTarget: Identifiable, Sendable, Equatable {
    public var id: UUID
    public var title: String
    public var url: URL
    /// The playlist row this target was resolved from, when it came from
    /// one (queue / playlist / selection scopes). The coordinator renders
    /// the row through ItemRouting.resolved, so two rows pointing at the
    /// same file but carrying different per-item settings export
    /// differently instead of collapsing to the file's remembered
    /// preferences. The current-song scopes (the sheet's scope planner
    /// and the control service's `current`) attach the governing queue
    /// row — the one `activeRoutingItemID` points at — when the song
    /// was loaded from the queue. nil for row-less loads and hand-built
    /// direct-URL targets: those keep the legacy path, reading the
    /// file's remembered preferences by URL.
    public var item: PlaylistItem?

    public init(id: UUID = UUID(), title: String, url: URL, item: PlaylistItem? = nil) {
        self.id = id
        self.title = title
        self.url = url
        self.item = item
    }

    /// Resolves playlist items to file-backed targets, in list order.
    /// Missing files are counted in skipped and left out — the rest
    /// still export. Each target keeps its source row (item) untouched,
    /// so duplicate rows for one file never influence each other. Target
    /// ids stay unique within the batch: a repeated row (same item twice)
    /// keeps the item but gets a fresh id, so per-target bookkeeping
    /// keyed by id cannot conflate the occurrences.
    public static func resolve(items: [PlaylistItem]) -> (targets: [ExportTarget], skipped: Int) {
        var targets: [ExportTarget] = []
        var skipped = 0
        var seenIDs = Set<UUID>()
        for item in items {
            let resolved = BookmarkResolver.resolve(item)
            if let url = resolved.url {
                let id = seenIDs.insert(item.id).inserted ? item.id : UUID()
                _ = seenIDs.insert(id)
                targets.append(ExportTarget(id: id, title: item.title, url: url, item: item))
            } else {
                skipped += 1
            }
        }
        return (targets, skipped)
    }
}

/// Strips characters macOS won't take in a file name (`/`, `:`, …).
public func sanitizedExportBaseName(_ raw: String) -> String {
    var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if name.isEmpty { return L10n.tr("ui.35563060dc") }
    let illegal = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters)
    name = name.components(separatedBy: illegal).joined(separator: "_")
    name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    while name.hasSuffix(".") { name.removeLast() }
    if name.isEmpty { return L10n.tr("ui.35563060dc") }
    if name.count > 120 { name = String(name.prefix(120)) }
    return name
}
