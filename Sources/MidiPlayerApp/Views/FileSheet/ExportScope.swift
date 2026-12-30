// SPDX-License-Identifier: GPL-3.0-or-later
// What an export covers: current song, whole queue, the selection, or the
// whole page list. Pure value logic (no UI) so the toolbar, the right-click
// menus and the export sheet agree and tests can check the rules.

import Foundation

public enum ExportScope: String, CaseIterable, Identifiable, Sendable {
    case currentSong
    case allQueued
    case selected
    case wholeList

    public var id: String { rawValue }

    /// Short name for the sheet's scope picker.
    public var title: String {
        switch self {
        case .currentSong: L10n.tr("ExportScope.currentSong")
        case .allQueued: L10n.tr("ExportScope.allQueued")
        case .selected: L10n.tr("ExportScope.selected")
        case .wholeList: L10n.tr("ExportScope.wholeList")
        }
    }
}

/// One selectable scope with its resolved (file-backed) targets.
public struct ExportScopeChoice: Identifiable, Equatable, Sendable {
    public var scope: ExportScope
    public var targets: [ExportTarget]
    /// Songs whose file could not be found (left out of `targets`).
    public var skipped: Int
    /// Name of the playlist being exported when the whole-list scope is not the
    /// page the user is looking at (sidebar right-click); shown in the title.
    public var labelOverride: String?

    public var id: ExportScope { scope }
    public var isAvailable: Bool { !targets.isEmpty }

    public init(
        scope: ExportScope, targets: [ExportTarget], skipped: Int = 0,
        labelOverride: String? = nil
    ) {
        self.scope = scope
        self.targets = targets
        self.skipped = skipped
        self.labelOverride = labelOverride
    }

    /// Picker/menu title; counts for multi-song scopes ("全部待播曲目（共 12 首）").
    public var title: String {
        switch scope {
        case .currentSong: scope.title
        case .wholeList:
            if let name = labelOverride, !name.isEmpty {
                L10n.tr("ui.ef49a0926e", "\(name)", Int64(targets.count + skipped))
            } else {
                L10n.tr("ui.75a2bed2bd", "\(scope.title)", Int64(targets.count + skipped))
            }
        case .allQueued, .selected:
            L10n.tr("ui.75a2bed2bd", "\(scope.title)", Int64(targets.count + skipped))
        }
    }
}

public enum ExportScopePlanner {
    /// Builds every scope that makes sense for the current context.
    /// `currentSong` and `allQueued` are always present (possibly empty,
    /// so menus can show them disabled); `selected` only when the user has a
    /// selection; `wholeList` only when `listItems` is non-nil (the page is a
    /// playlist / synth category).
    ///
    /// The `currentSong` target carries the governing queue row — the one
    /// `activeRoutingItemID` points at, looked up in `queue` by identity,
    /// never the first row whose path matches the loaded file (duplicate
    /// rows for one file may carry different routings, and only the active
    /// row's routing is what is sounding). A nil, stale, or
    /// different-file id leaves the target row-less (legacy by-URL
    /// preferences), as for songs loaded without a queue row.
    public static func choices(
        currentTitle: String?, currentURL: URL?,
        queue: [PlaylistItem], selected: [PlaylistItem], listItems: [PlaylistItem]?,
        listName: String? = nil,
        activeRoutingItemID: UUID? = nil
    ) -> [ExportScopeChoice] {
        var out: [ExportScopeChoice] = []
        if let url = currentURL {
            let currentItem = activeRoutingItemID
                .flatMap { id in queue.first { $0.id == id } }
                .flatMap { item in
                    BookmarkResolver.resolve(item).url?.standardizedFileURL
                        == url.standardizedFileURL ? item : nil
                }
            out.append(
                ExportScopeChoice(
                    scope: .currentSong,
                    targets: [
                        ExportTarget(
                            title: currentTitle ?? "MIDI", url: url, item: currentItem)
                    ]))
        } else {
            out.append(ExportScopeChoice(scope: .currentSong, targets: []))
        }
        let q = ExportTarget.resolve(items: queue)
        out.append(ExportScopeChoice(scope: .allQueued, targets: q.targets, skipped: q.skipped))
        if !selected.isEmpty {
            let s = ExportTarget.resolve(items: selected)
            out.append(ExportScopeChoice(scope: .selected, targets: s.targets, skipped: s.skipped))
        }
        if let listItems, !listItems.isEmpty {
            let l = ExportTarget.resolve(items: listItems)
            out.append(
                ExportScopeChoice(
                    scope: .wholeList, targets: l.targets, skipped: l.skipped,
                    labelOverride: listName))
        }
        return out
    }

    /// True when at least one choice has something to export.
    public static func canExport(_ choices: [ExportScopeChoice]) -> Bool {
        choices.contains { $0.isAvailable }
    }
}
