// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

// MARK: - Export targets (single / batch WAV)

/// One exportable song (already resolved to a readable file URL).
public struct ExportTarget: Identifiable, Sendable, Equatable {
    public var id: UUID
    public var title: String
    public var url: URL

    public init(id: UUID = UUID(), title: String, url: URL) {
        self.id = id
        self.title = title
        self.url = url
    }

    /// Resolves playlist items to file-backed targets. Missing files are
    /// counted in `skipped` and left out — the rest still export.
    public static func resolve(items: [PlaylistItem]) -> (targets: [ExportTarget], skipped: Int) {
        var targets: [ExportTarget] = []
        var skipped = 0
        for item in items {
            let resolved = BookmarkResolver.resolve(item)
            if let url = resolved.url {
                targets.append(ExportTarget(id: item.id, title: item.title, url: url))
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
