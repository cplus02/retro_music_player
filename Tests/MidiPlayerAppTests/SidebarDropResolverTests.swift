// SPDX-License-Identifier: GPL-3.0-or-later
// Unit tests for pure sidebar row flattening, drag payload coding, drop-target resolution, and legality checks.

import Foundation
import Testing

@testable import MidiPlayerAppKit

@Suite struct SidebarDropResolverTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeFolder(name: String, parentID: UUID? = nil) -> PlaylistFolder {
        PlaylistFolder(id: UUID(), name: name, parentFolderID: parentID, createdAt: now, modifiedAt: now)
    }

    private func makePlaylist(
        name: String, parentID: UUID? = nil, unreadable: Bool = false
    ) -> PlaylistSummary {
        PlaylistSummary(
            id: UUID(), name: name, count: 1, modifiedAt: now,
            isUnreadable: unreadable, parentFolderID: parentID)
    }

    @Test func sidebarDragItemRoundTripsAndRejectsArbitraryText() throws {
        let id = UUID()
        let item = SidebarDragItem(id: id)
        let data = try JSONEncoder().encode(item)
        let decoded = try JSONDecoder().decode(SidebarDragItem.self, from: data)
        #expect(decoded == item)
        #expect(decoded.id == id)

        let invalidInputs = [
            "hello world",
            id.uuidString,
            "{}",
            #"{"id":"\#(id.uuidString)"}"#,
        ]
        for text in invalidInputs {
            #expect(
                (try? JSONDecoder().decode(SidebarDragItem.self, from: Data(text.utf8))) == nil)
        }
    }

    @Test func buildVisibleRowsSinglePassExpandedCollapsedAndEmpty() {
        let l1 = makeFolder(name: "L1")
        let l2 = makeFolder(name: "L2", parentID: l1.id)
        let empty = makeFolder(name: "Empty")
        let leafPlaylist = makePlaylist(name: "Leaf", parentID: l2.id)
        let l1Playlist = makePlaylist(name: "L1List", parentID: l1.id)
        let rootPlaylist = makePlaylist(name: "RootList")

        let children: [UUID?: [PlaylistSidebarNode]] = [
            nil: [.folder(l1), .folder(empty), .playlist(rootPlaylist)],
            l1.id: [.folder(l2), .playlist(l1Playlist)],
            l2.id: [.playlist(leafPlaylist)],
            empty.id: [],
        ]

        var queryCounts: [UUID?: Int] = [:]
        let nodesIn: (UUID?) -> [PlaylistSidebarNode] = { key in
            queryCounts[key, default: 0] += 1
            return children[key] ?? []
        }

        let expanded = SidebarDropResolver.buildVisibleRows(
            collapsedFolderIDs: [], nodesIn: nodesIn)
        #expect(expanded == [
            .folder(l1, depth: 0, parentFolderID: nil, isEmpty: false),
            .folder(l2, depth: 1, parentFolderID: l1.id, isEmpty: false),
            .playlist(leafPlaylist, depth: 2, parentFolderID: l2.id),
            .playlist(l1Playlist, depth: 1, parentFolderID: l1.id),
            .folder(empty, depth: 0, parentFolderID: nil, isEmpty: true),
            .playlist(rootPlaylist, depth: 0, parentFolderID: nil),
        ])
        // Each container queried exactly once (single pass).
        #expect(queryCounts[nil] == 1)
        #expect(queryCounts[l1.id] == 1)
        #expect(queryCounts[l2.id] == 1)
        #expect(queryCounts[empty.id] == 1)

        // Collapsing L1 hides L2/leaf/l1Playlist but keeps L1 marked non-empty.
        let collapsed = SidebarDropResolver.buildVisibleRows(
            collapsedFolderIDs: [l1.id], nodesIn: { children[$0] ?? [] })
        #expect(collapsed == [
            .folder(l1, depth: 0, parentFolderID: nil, isEmpty: false),
            .folder(empty, depth: 0, parentFolderID: nil, isEmpty: true),
            .playlist(rootPlaylist, depth: 0, parentFolderID: nil),
        ])
    }

    @Test func buildVisibleRowsGuardsAgainstCycles() {
        let a = makeFolder(name: "A")
        let b = makeFolder(name: "B", parentID: a.id)
        let children: [UUID?: [PlaylistSidebarNode]] = [
            nil: [.folder(a)],
            a.id: [.folder(b)],
            b.id: [.folder(a)],
        ]

        let rows = SidebarDropResolver.buildVisibleRows(
            collapsedFolderIDs: [], nodesIn: { children[$0] ?? [] })
        #expect(rows.map(\.id) == [a.id, b.id])
        #expect(rows.map(\.depth) == [0, 1])
    }

    @Test func resolveFolderDropHandlesValidAndSelfDrop() {
        let expanded = makeFolder(name: "Expanded")
        let collapsed = makeFolder(name: "Collapsed")
        let empty = makeFolder(name: "Empty")
        let dragged = makePlaylist(name: "Dragged")

        for folder in [expanded, collapsed, empty] {
            let resolved = SidebarDropResolver.resolveFolderDrop(
                draggedID: dragged.id, folderID: folder.id)
            #expect(resolved?.containerID == folder.id)
            #expect(resolved?.anchor == .end)
        }

        // Dropping a folder onto itself is a no-op.
        #expect(
            SidebarDropResolver.resolveFolderDrop(draggedID: expanded.id, folderID: expanded.id)
                == nil)
    }

    @Test func resolveGapDropHandlesTopMiddleChildDragOutBottomAndClamping() {
        let folder = makeFolder(name: "L1")
        let childA = makePlaylist(name: "ChildA", parentID: folder.id)
        let childB = makePlaylist(name: "ChildB", parentID: folder.id)
        let rootA = makePlaylist(name: "RootA")
        let rootB = makePlaylist(name: "RootB")
        let rows: [SidebarVisibleRow] = [
            .folder(folder, depth: 0, parentFolderID: nil, isEmpty: false),
            .playlist(childA, depth: 1, parentFolderID: folder.id),
            .playlist(childB, depth: 1, parentFolderID: folder.id),
            .playlist(rootA, depth: 0, parentFolderID: nil),
            .playlist(rootB, depth: 0, parentFolderID: nil),
        ]

        // Gap 0: before first row (folder at root).
        let gapZero = SidebarDropResolver.resolveGapDrop(
            draggedID: rootB.id, offset: 0, visibleRows: rows)
        #expect(gapZero?.containerID == nil)
        #expect(gapZero?.anchor == .before(folder.id))

        // Middle gap before childA: reorder inside folder or drag into slot.
        let beforeChild = SidebarDropResolver.resolveGapDrop(
            draggedID: rootA.id, offset: 1, visibleRows: rows)
        #expect(beforeChild?.containerID == folder.id)
        #expect(beforeChild?.anchor == .before(childA.id))

        // Reorder inside folder: childB before childA.
        let insideReorder = SidebarDropResolver.resolveGapDrop(
            draggedID: childB.id, offset: 1, visibleRows: rows)
        #expect(insideReorder?.containerID == folder.id)
        #expect(insideReorder?.anchor == .before(childA.id))

        // Drag out of folder to root before rootA (offset 3).
        let dragOutBeforeRoot = SidebarDropResolver.resolveGapDrop(
            draggedID: childA.id, offset: 3, visibleRows: rows)
        #expect(dragOutBeforeRoot?.containerID == nil)
        #expect(dragOutBeforeRoot?.anchor == .before(rootA.id))

        // Drag out of folder to root bottom (offset == rows.count).
        let toEnd = SidebarDropResolver.resolveGapDrop(
            draggedID: childA.id, offset: rows.count, visibleRows: rows)
        #expect(toEnd?.containerID == nil)
        #expect(toEnd?.anchor == .end)

        // Self-anchor is a no-op (gap directly before dragged row).
        let selfGap = SidebarDropResolver.resolveGapDrop(
            draggedID: rootA.id, offset: 3, visibleRows: rows)
        #expect(selfGap == nil)

        // Negative offset clamps to 0; out-of-bounds high offset maps to root .end.
        let negativeOffset = SidebarDropResolver.resolveGapDrop(
            draggedID: rootB.id, offset: -5, visibleRows: rows)
        #expect(negativeOffset?.containerID == nil)
        #expect(negativeOffset?.anchor == .before(folder.id))

        let hugeOffset = SidebarDropResolver.resolveGapDrop(
            draggedID: childA.id, offset: 99, visibleRows: rows)
        #expect(hugeOffset?.containerID == nil)
        #expect(hugeOffset?.anchor == .end)

        // Empty list with offset 0 or negative returns (nil, .end).
        let emptyDrop = SidebarDropResolver.resolveGapDrop(
            draggedID: rootA.id, offset: 0, visibleRows: [])
        #expect(emptyDrop?.containerID == nil)
        #expect(emptyDrop?.anchor == .end)
    }

    @Test func canDropEnforcesDepthCycleReadabilityAndIndexGate() {
        let l1Empty = makeFolder(name: "L1Empty")
        let l1Parent = makeFolder(name: "L1Parent")
        let l2Child = makeFolder(name: "L2Child", parentID: l1Parent.id)
        let l1Other = makeFolder(name: "L1Other")
        let folders = [l1Empty, l1Parent, l2Child, l1Other]

        let readable = makePlaylist(name: "Readable")
        let unreadable = makePlaylist(name: "Unreadable", unreadable: true)
        let summaries = [readable, unreadable]

        func allowed(_ nodeID: UUID, into target: UUID?, canWrite: Bool = true) -> Bool {
            SidebarDropResolver.canDrop(
                nodeID: nodeID, into: target,
                folders: folders, summaries: summaries,
                canWriteFoldersIndex: canWrite)
        }

        // Playlists: readable allowed into root / L1 / L2; unreadable always blocked.
        #expect(allowed(readable.id, into: nil))
        #expect(allowed(readable.id, into: l1Empty.id))
        #expect(allowed(readable.id, into: l2Child.id))
        #expect(!allowed(unreadable.id, into: nil))
        #expect(!allowed(unreadable.id, into: l1Empty.id))

        // Folder without children: root & L1 allowed; L2 blocked.
        #expect(allowed(l1Empty.id, into: nil))
        #expect(allowed(l1Empty.id, into: l1Other.id))
        #expect(!allowed(l1Empty.id, into: l2Child.id))

        // Folder WITH child folder: root allowed; L1 & L2 blocked.
        #expect(allowed(l1Parent.id, into: nil))
        #expect(!allowed(l1Parent.id, into: l1Other.id))
        #expect(!allowed(l1Parent.id, into: l2Child.id))

        // Self & descendant cycles blocked.
        #expect(!allowed(l1Parent.id, into: l1Parent.id))
        #expect(!allowed(l1Parent.id, into: l2Child.id))
        #expect(!allowed(l1Empty.id, into: l1Empty.id))

        // Corrupt / unwritable index blocks all drops.
        #expect(!allowed(readable.id, into: nil, canWrite: false))
        #expect(!allowed(readable.id, into: l1Empty.id, canWrite: false))
        #expect(!allowed(l1Empty.id, into: l1Other.id, canWrite: false))

        // Unknown node / unknown target folder blocked.
        #expect(!allowed(UUID(), into: nil))
        #expect(!allowed(readable.id, into: UUID()))
    }
}
