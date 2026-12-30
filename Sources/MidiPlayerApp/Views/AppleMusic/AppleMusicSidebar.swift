// SPDX-License-Identifier: GPL-3.0-or-later
// Main-window sidebar extracted so drag-hover highlights and sidebar row
// flattening stay isolated from main-column / queue-column state updates.
//
// Drag-and-drop uses macOS 27's native `.dragContainer` + `ForEach.dropDestination`
// + `folderRow.dropDestination` (Hypothesis X4):
// - `.onDrag` inside `List(selection:)` freezes `NSTableView.mouseDown:`.
// - `.reorderable` swallows folder-row `.dropConfiguration`/`.onDropSessionUpdated`
//   on macOS 27.3.1, and mixing `.reorderable` with `.dragContainer` hits an
//   internal SwiftUI MoveInteraction error.
// - Draggable playlist rows use `.draggable(containerItemID:)` + `.tag(...)`
//   instead of `NavigationLink(value:)` so both selection and repeated drags work.

import SwiftUI
import UniformTypeIdentifiers

struct AppleMusicSidebar<ManageItems: View>: View {
    @Environment(PlayerViewModel.self) private var shell
    @Binding var selection: AppleMusicSelection?
    @Binding var collapsedFolderIDs: Set<UUID>
    let onBeginCreate: () -> Void
    let onBeginNewFolder: (UUID?) -> Void
    let onBeginRenameFolder: (PlaylistFolder) -> Void
    let onBeginDeleteFlattenFolder: (PlaylistFolder) -> Void
    let onPlayFolder: (UUID) -> Void
    let onPlayPlaylist: (UUID) -> Void
    let onDropFiles: ([NSItemProvider], UUID) -> Bool
    let manageItems: (UUID, String) -> ManageItems

    @State private var folderDropTargetID: UUID?

    private var canWriteFoldersIndex: Bool {
        let state = shell.playlistStore.foldersIndexState
        return state == .missing || state == .ok
    }

    var body: some View {
        let rows = SidebarDropResolver.buildVisibleRows(
            collapsedFolderIDs: collapsedFolderIDs,
            nodesIn: { shell.playlistStore.sidebarNodes(in: $0) })
        List(selection: $selection) {
            Section(L10n.tr("AppleMusicWindow.nowPlaying")) {
                NavigationLink(value: AppleMusicSelection.nowPlaying) {
                    Label(L10n.tr("AppleMusicWindow.nowPlaying"), systemImage: "play.circle")
                }
            }
            Section(L10n.tr("ui.9f927b9c55")) {
                ForEach(SynthCategory.primaryCategories, id: \.self) { category in
                    synthSidebarRow(category)
                }
                if shell.synthCount(for: .unidentified) > 0 || selection == .synth(.unidentified) {
                    synthSidebarRow(.unidentified)
                }
            }
            Section {
                ForEach(rows) { row in
                    switch row {
                    case .folder(let folder, let depth, _, let isEmpty):
                        folderSidebarRow(folder, depth: depth, isEmpty: isEmpty)
                    case .playlist(let summary, let depth, _):
                        playlistSidebarRow(summary, depth: depth)
                    }
                }
                .dropDestination(for: SidebarDragItem.self) { items, offset in
                    handleGapDrop(items: items, offset: offset, rows: rows)
                }
                if rows.isEmpty {
                    Button {
                        onBeginCreate()
                    } label: {
                        Label(L10n.tr("ui.86bd9852c0"), systemImage: "plus.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.secondary)
                    .help(L10n.tr("ui.f3e847e1b4"))
                }
            } header: {
                HStack {
                    Text(L10n.tr("copy.playlist"))
                    Spacer()
                    Button {
                        onBeginNewFolder(nil)
                    } label: {
                        Image(systemName: "folder.badge.plus")
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.tr("ui.folder.new"))
                    .accessibilityLabel(L10n.tr("ui.folder.new"))
                    Button {
                        onBeginCreate()
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.tr("ui.f3e847e1b4"))
                    .accessibilityLabel(L10n.tr("ui.f3e847e1b4"))
                }
                .padding(.trailing, 6)
            }
        }
        .listStyle(.sidebar)
        .dragContainer(for: SidebarDragItem.self, itemID: \.id) { ids in
            ids.map(SidebarDragItem.init)
        }
        .navigationTitle("Retro Music Player")
    }

    private func synthSidebarRow(_ category: SynthCategory) -> some View {
        // badge/help live INSIDE the link's label: modifiers wrapped around the
        // NavigationLink itself hide its value from the List, so the row would
        // highlight without ever updating `selection`.
        NavigationLink(value: AppleMusicSelection.synth(category)) {
            Label(category.title, systemImage: category.symbolName)
                .badge(shell.synthCount(for: category))
                .help(category.detail)
        }
    }

    private func toggleFolder(_ id: UUID) {
        withAnimation(.easeInOut(duration: 0.2)) {
            if collapsedFolderIDs.contains(id) {
                collapsedFolderIDs.remove(id)
            } else {
                collapsedFolderIDs.insert(id)
            }
        }
    }

    private func folderSidebarRow(_ folder: PlaylistFolder, depth: Int, isEmpty: Bool) -> some View {
        let isCollapsed = collapsedFolderIDs.contains(folder.id)
        return HStack(spacing: 6) {
            Button {
                toggleFolder(folder.id)
            } label: {
                Image(systemName: "chevron.down")
                    .frame(width: 14)
                    .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                    .animation(.easeInOut(duration: 0.2), value: isCollapsed)
            }
            .buttonStyle(.plain)
            Label(folder.name, systemImage: "folder")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture(count: 2).onEnded { toggleFolder(folder.id) })
        }
        .padding(.leading, CGFloat(depth) * 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .selectionDisabled()
        .background(folderDropTargetID == folder.id ? Color.accentColor.opacity(0.15) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .draggable(containerItemID: folder.id)
        .dropDestination(for: SidebarDragItem.self) { items, session in
            handleFolderDrop(items: items, session: session, folderID: folder.id)
        }
        .dropConfiguration { session in
            guard let draggedID = session.localSession?.draggedItemIDs(for: UUID.self).first,
                SidebarDropResolver.canDrop(
                    nodeID: draggedID, into: folder.id,
                    folders: shell.playlistStore.folders,
                    summaries: shell.playlistStore.summaries,
                    canWriteFoldersIndex: canWriteFoldersIndex)
            else {
                return DropConfiguration(operation: .forbidden)
            }
            return DropConfiguration(operation: .move)
        }
        .onDropSessionUpdated { session in
            switch session.phase {
            case .entering, .active:
                if let draggedID = session.localSession?.draggedItemIDs(for: UUID.self).first,
                    SidebarDropResolver.canDrop(
                        nodeID: draggedID, into: folder.id,
                        folders: shell.playlistStore.folders,
                        summaries: shell.playlistStore.summaries,
                        canWriteFoldersIndex: canWriteFoldersIndex)
                {
                    if folderDropTargetID != folder.id {
                        folderDropTargetID = folder.id
                    }
                } else if folderDropTargetID == folder.id {
                    folderDropTargetID = nil
                }
            case .exiting, .ended, .dataTransferCompleted:
                if folderDropTargetID == folder.id {
                    folderDropTargetID = nil
                }
            @unknown default:
                if folderDropTargetID == folder.id {
                    folderDropTargetID = nil
                }
            }
        }
        .contextMenu {
            Button(L10n.tr("ui.cc2b62a5a6")) {
                onPlayFolder(folder.id)
            }
            if PlaylistFoldersCodec.depth(of: folder.id, in: shell.playlistStore.folders) == 1 {
                Button(L10n.tr("ui.folder.newChild")) {
                    onBeginNewFolder(folder.id)
                }
            }
            Button(L10n.tr("ui.folder.rename")) {
                onBeginRenameFolder(folder)
            }
            Button(L10n.tr("ui.folder.deleteFlatten")) {
                onBeginDeleteFlattenFolder(folder)
            }
            if isEmpty {
                Button(L10n.tr("ui.folder.deleteEmpty")) {
                    shell.playlistStore.deleteEmptyFolder(id: folder.id)
                    collapsedFolderIDs.remove(folder.id)
                }
            }
        }
    }

    private func playlistSidebarRow(_ summary: PlaylistSummary, depth: Int) -> some View {
        // Use `.draggable(containerItemID:)` + `.tag(...)` instead of
        // `NavigationLink(value:)` so both selection and repeated drags work
        // reliably on macOS 27.3.1.
        HStack(spacing: 0) {
            Color.clear
                .frame(width: 20)
            Label(summary.name, systemImage: "music.note")
                .badge(summary.count)
        }
        .padding(.leading, CGFloat(depth) * 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            onDropFiles(providers, summary.id)
        }
        .contextMenu {
            Button(L10n.tr("ui.cc2b62a5a6")) {
                onPlayPlaylist(summary.id)
            }
            Button(L10n.tr("ui.4548fcc14c")) {
                let before = shell.queueCoordinator.queue.queue.count
                shell.queueCoordinator.appendListToQueue(id: summary.id)
                if shell.queueCoordinator.queue.queue.count != before {
                    selection = .nowPlaying
                }
            }
            if !shell.playlistStore.folders.isEmpty {
                Menu(L10n.tr("ui.folder.moveTo")) {
                    Button(L10n.tr("ui.folder.root")) {
                        _ = shell.playlistStore.applySidebarDrop(
                            nodeID: summary.id, to: nil, anchor: .end)
                    }
                    ForEach(moveDestinations(for: summary)) { folder in
                        Button(folder.name) {
                            _ = shell.playlistStore.applySidebarDrop(
                                nodeID: summary.id, to: folder.id, anchor: .end)
                        }
                    }
                }
            }
            Divider()
            manageItems(summary.id, summary.name)
        }
        .draggable(containerItemID: summary.id)
        .tag(AppleMusicSelection.playlist(summary.id))
    }

    /// 「移至資料夾」可選目的地：判定與 applySidebarDrop 對清單時相同
    /// （清單 level 0、高度 0），深度讀不到（父鏈懸空／成環／過深）的
    /// 資料夾不列出；目前所在的容器也保留，選用即移到該容器尾端。
    private func moveDestinations(for playlist: PlaylistSummary) -> [PlaylistFolder] {
        let folders = shell.playlistStore.folders
        return folders.filter { folder in
            guard let depth = PlaylistFoldersCodec.depth(of: folder.id, in: folders)
            else { return false }
            return PlaylistFoldersCodec.isLegalReparent(
                nodeLevel: 0, subtreeHeight: 0, targetDepth: depth)
        }
    }

    private func handleFolderDrop(
        items: [SidebarDragItem],
        session: DropSession,
        folderID: UUID
    ) {
        if folderDropTargetID == folderID {
            folderDropTargetID = nil
        }
        guard let draggedID = items.first?.id
            ?? session.localSession?.draggedItemIDs(for: UUID.self).first,
            let resolved = SidebarDropResolver.resolveFolderDrop(
                draggedID: draggedID, folderID: folderID),
            SidebarDropResolver.canDrop(
                nodeID: draggedID,
                into: resolved.containerID,
                folders: shell.playlistStore.folders,
                summaries: shell.playlistStore.summaries,
                canWriteFoldersIndex: canWriteFoldersIndex)
        else { return }
        if shell.playlistStore.applySidebarDrop(
            nodeID: draggedID,
            to: resolved.containerID,
            anchor: resolved.anchor)
        {
            collapsedFolderIDs.remove(folderID)
        }
    }

    private func handleGapDrop(
        items: [SidebarDragItem],
        offset: Int,
        rows: [SidebarVisibleRow]
    ) {
        guard let draggedID = items.first?.id,
            let resolved = SidebarDropResolver.resolveGapDrop(
                draggedID: draggedID,
                offset: offset,
                visibleRows: rows),
            SidebarDropResolver.canDrop(
                nodeID: draggedID,
                into: resolved.containerID,
                folders: shell.playlistStore.folders,
                summaries: shell.playlistStore.summaries,
                canWriteFoldersIndex: canWriteFoldersIndex)
        else { return }
        _ = shell.playlistStore.applySidebarDrop(
            nodeID: draggedID,
            to: resolved.containerID,
            anchor: resolved.anchor)
    }
}
