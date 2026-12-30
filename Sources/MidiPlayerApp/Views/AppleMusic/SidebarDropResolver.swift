// SPDX-License-Identifier: GPL-3.0-or-later
// Pure sidebar row flattening, drag payload, drop-target resolution, and legality checks.
// Kept free of SwiftUI so it can be unit-tested directly.

import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// Typed drag payload for sidebar rows (`dragContainer` + `dropDestination`).
/// Encodes as a keyed JSON object so arbitrary plain-text drops fail decoding.
struct SidebarDragItem: Identifiable, Codable, Hashable, Sendable, Transferable {
    let rmpSidebarNodeID: UUID
    var id: UUID { rmpSidebarNodeID }

    init(id: UUID) {
        self.rmpSidebarNodeID = id
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .utf8PlainText)
    }
}

/// One flattened row in the sidebar Playlists section.
enum SidebarVisibleRow: Identifiable, Equatable {
    case folder(PlaylistFolder, depth: Int, parentFolderID: UUID?, isEmpty: Bool)
    case playlist(PlaylistSummary, depth: Int, parentFolderID: UUID?)

    var id: UUID {
        switch self {
        case .folder(let folder, _, _, _): folder.id
        case .playlist(let summary, _, _): summary.id
        }
    }

    var depth: Int {
        switch self {
        case .folder(_, let depth, _, _), .playlist(_, let depth, _): depth
        }
    }

    var parentFolderID: UUID? {
        switch self {
        case .folder(_, _, let parentFolderID, _), .playlist(_, _, let parentFolderID):
            parentFolderID
        }
    }

    var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }
}

enum SidebarDropResolver {
    /// Builds the flattened sidebar row list in a single pass, computing
    /// `isEmpty` for each folder without requiring callers to re-query
    /// `nodesIn(_:)` from context menus. Guarded against cycles.
    static func buildVisibleRows(
        collapsedFolderIDs: Set<UUID>,
        nodesIn: (UUID?) -> [PlaylistSidebarNode]
    ) -> [SidebarVisibleRow] {
        var rows: [SidebarVisibleRow] = []
        var visited: Set<UUID> = []

        func walk(_ nodes: [PlaylistSidebarNode], depth: Int, parentFolderID: UUID?) {
            for node in nodes {
                guard visited.insert(node.id).inserted else { continue }
                switch node {
                case .folder(let folder):
                    let children = nodesIn(folder.id)
                    rows.append(
                        .folder(
                            folder, depth: depth, parentFolderID: parentFolderID,
                            isEmpty: children.isEmpty))
                    if !collapsedFolderIDs.contains(folder.id) {
                        walk(children, depth: depth + 1, parentFolderID: folder.id)
                    }
                case .playlist(let summary):
                    rows.append(
                        .playlist(summary, depth: depth, parentFolderID: parentFolderID))
                }
            }
        }

        walk(nodesIn(nil), depth: 0, parentFolderID: nil)
        return rows
    }

    /// Maps a drop ON a folder row into `(folderID, .end)`.
    /// Returns `nil` when dropping a folder onto itself.
    static func resolveFolderDrop(
        draggedID: UUID,
        folderID: UUID
    ) -> (containerID: UUID?, anchor: SidebarDropAnchor)? {
        guard draggedID != folderID else { return nil }
        return (folderID, .end)
    }

    /// Maps a `ForEach.dropDestination` gap `offset` in the flattened row list
    /// into a `(containerID, anchor)` pair for `PlaylistStore.applySidebarDrop`.
    /// Returns `nil` when dropping a row directly before itself (no-op).
    static func resolveGapDrop(
        draggedID: UUID,
        offset: Int,
        visibleRows: [SidebarVisibleRow]
    ) -> (containerID: UUID?, anchor: SidebarDropAnchor)? {
        if offset >= visibleRows.count {
            return (nil, .end)
        }
        let idx = max(0, offset)
        let targetRow = visibleRows[idx]
        if targetRow.id == draggedID { return nil }
        return (targetRow.parentFolderID, .before(targetRow.id))
    }

    /// Pure legality check matching `PlaylistStore.applySidebarDrop` gates
    /// (index writability, self/cycle guard, and I2/I3 depth constraints).
    static func canDrop(
        nodeID: UUID,
        into containerID: UUID?,
        folders: [PlaylistFolder],
        summaries: [PlaylistSummary],
        canWriteFoldersIndex: Bool
    ) -> Bool {
        guard canWriteFoldersIndex else { return false }
        guard nodeID != containerID else { return false }

        let targetDepth: Int
        if let containerID {
            guard folders.contains(where: { $0.id == containerID }),
                let depth = PlaylistFoldersCodec.depth(of: containerID, in: folders)
            else {
                return false
            }
            targetDepth = depth
        } else {
            targetDepth = 0
        }

        if let summary = summaries.first(where: { $0.id == nodeID }) {
            guard !summary.isUnreadable else { return false }
            return PlaylistFoldersCodec.isLegalReparent(
                nodeLevel: 0, subtreeHeight: 0, targetDepth: targetDepth)
        } else if folders.contains(where: { $0.id == nodeID }) {
            guard !PlaylistFoldersCodec.wouldCreateCycle(
                moving: nodeID, to: containerID, in: folders)
            else {
                return false
            }
            return PlaylistFoldersCodec.isLegalReparent(
                nodeLevel: 1,
                subtreeHeight: PlaylistFoldersCodec.subtreeFolderHeight(
                    of: nodeID, in: folders),
                targetDepth: targetDepth)
        } else {
            return false
        }
    }
}
