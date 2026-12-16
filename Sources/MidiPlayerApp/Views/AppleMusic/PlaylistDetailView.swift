// SPDX-License-Identifier: GPL-3.0-or-later

import MidiEngineKit
import SwiftUI
import UniformTypeIdentifiers

/// Saved-playlist detail: header, track list (reorder, highlight scroll,
/// drop-to-add) and its menus. Naming/deletion dialogs stay with the owner.
struct PlaylistDetailView<ManageItems: View>: View {
    @Environment(PlayerViewModel.self) private var shell
    let id: UUID
    let query: String
    @Binding var selectedIDs: Set<UUID>
    let highlightedTrack: HighlightedPlaylistTrack?
    let isDropTargeted: Binding<Bool>
    let onDropFiles: ([NSItemProvider]) -> Bool
    let onBeginRename: (UUID) -> Void
    let onPlayPlaylist: (UUID) -> Void
    let onPendingTrackPlay: (PlaylistDocument, Int, PlaylistItem) -> Void
    let onExportItems: ([PlaylistItem]) -> Void
    let onBeginCreate: ([PlaylistItem]) -> Void
    let manageItems: (UUID, String) -> ManageItems

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let doc = shell.playlistStore.loadDocument(id: id) {
                let items: [(offset: Int, element: PlaylistItem)] = {
                    let all = Array(doc.items.enumerated())
                    guard !query.isEmpty else { return all }
                    return all.filter { $0.element.title.localizedCaseInsensitiveContains(query) }
                }()
                playlistHeader(doc)
                if doc.items.isEmpty {
                    playlistEmptyState(id: id)
                } else if items.isEmpty {
                    Text(DesignTokens.Copy.noSearchResult)
                        .foregroundStyle(Color.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        let durationOf = shell.library.durationLookup()
                        List(selection: $selectedIDs) {
                            ForEach(items, id: \.element.id) { offset, item in
                                let isHighlighted =
                                    highlightedTrack
                                    == HighlightedPlaylistTrack(playlistID: id, itemID: item.id)
                                let category = shell.synthCategory(for: item)
                                let chosenStandard = shell.standardOverride(for: item)
                                PlaylistTrackRow(
                                    item: item, category: category, chosenStandard: chosenStandard,
                                    durationText: (item.durationSec ?? durationOf(item)).flatMap {
                                        $0 > 0 ? DesignTokens.Copy.formatClock($0) : nil
                                    } ?? "--:--"
                                )
                                .tag(item.id)
                                .contentShape(Rectangle())
                                .overlay(alignment: .leading) {
                                    if isHighlighted {
                                        Capsule().fill(Color.accentColor).frame(width: 3)
                                            .padding(.vertical, 1).offset(x: -6)
                                    }
                                }
                                .listRowBackground(
                                    isHighlighted
                                        ? RoundedRectangle(cornerRadius: 6)
                                            .fill(Color.accentColor.opacity(0.22)).padding(
                                                .horizontal, 4)
                                        : nil
                                )
                                .simultaneousGesture(
                                    TapGesture(count: 2).onEnded {
                                        if shell.queueCoordinator.requestPlayPlaylistTrack(
                                            doc, at: offset)
                                        {
                                            onPendingTrackPlay(doc, offset, item)
                                        }
                                    }
                                )
                            }
                            // Reordering only makes sense on the unfiltered list.
                            .onMove(
                                perform: query.isEmpty
                                    ? { source, destination in
                                        shell.queueCoordinator.movePlaylistItems(
                                            from: source, to: destination, in: id)
                                    }
                                    : nil)
                            Color.clear
                                .frame(height: 72)
                                .listRowSeparator(.hidden)
                        }
                        .listStyle(.inset)
                        .onDeleteCommand { removeSelected(from: doc) }
                        .contextMenu(forSelectionType: UUID.self) { ids in
                            playlistItemMenu(ids: ids, in: doc)
                        }
                        .onChange(of: highlightedTrack, initial: true) { _, target in
                            guard let target, target.playlistID == id else { return }
                            Task { @MainActor in
                                // Let the list lay out its rows before scrolling.
                                try? await Task.sleep(for: .milliseconds(120))
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    proxy.scrollTo(target.itemID, anchor: .center)
                                }
                            }
                        }
                    }
                }
            } else {
                Text("找不到這張清單").foregroundStyle(Color.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay {
            if isDropTargeted.wrappedValue {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: isDropTargeted) { providers in
            onDropFiles(providers)
        }
    }

    private func playlistHeader(_ doc: PlaylistDocument) -> some View {
        HStack(spacing: DesignTokens.space8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: DesignTokens.space8) {
                    Text(doc.name)
                        .font(DesignTokens.songTitleFont)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Button {
                        onBeginRename(doc.id)
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.secondary)
                    .help("重新命名播放清單")
                    .accessibilityLabel("重新命名播放清單")
                }
                Text("\(doc.items.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
            }
            Spacer(minLength: DesignTokens.space8)
            if !selectedIDs.isEmpty {
                Text("已選 \(selectedIDs.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            Button {
                shell.queueCoordinator.pickFilesForPlaylist(listID: doc.id)
            } label: {
                Image(systemName: "plus")
            }
            .help("新增曲目…")
            .accessibilityLabel("新增曲目")
            Button {
                onPlayPlaylist(doc.id)
            } label: {
                Image(systemName: "play.fill")
            }
            .disabled(doc.items.isEmpty)
            .help("播放此清單")
            .accessibilityLabel("播放")
            Button {
                shell.queueCoordinator.appendListToQueue(id: doc.id)
            } label: {
                Image(systemName: "text.badge.plus")
            }
            .disabled(doc.items.isEmpty)
            .help("加入待播清單")
            .accessibilityLabel("加入待播")
            Menu {
                manageItems(doc.id, doc.name)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help("更多")
            .accessibilityLabel("更多")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(DesignTokens.panelInset)
    }

    private func playlistEmptyState(id: UUID) -> some View {
        VStack(spacing: DesignTokens.space12) {
            Image(systemName: "music.note.list")
                .font(.system(size: DesignTokens.songTitleSize))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
            Text("這張播放清單還沒有曲目。可將 MIDI 檔案拖放到這裡，或點擊下方按鈕加入。")
                .font(DesignTokens.bodyFont)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
            Button("新增曲目…") { shell.queueCoordinator.pickFilesForPlaylist(listID: id) }
                .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, DesignTokens.space32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Right-click menu on playlist songs (blank area → 新增曲目…). Removing
    /// only edits the list; MIDI files on disk stay.
    @ViewBuilder
    private func playlistItemMenu(ids: Set<UUID>, in doc: PlaylistDocument) -> some View {
        let picked = doc.items.filter { ids.contains($0.id) }
        if picked.isEmpty {
            Button("新增曲目…") { shell.queueCoordinator.pickFilesForPlaylist(listID: doc.id) }
        } else {
            if picked.count == 1, let item = picked.first,
                let index = doc.items.firstIndex(where: { $0.id == item.id })
            {
                Button("播放") {
                    shell.queueCoordinator.openList(doc, force: true)
                    Task {
                        await shell.queueCoordinator.playQueueItem(
                            at: min(index, shell.queueCoordinator.queue.queue.count - 1))
                    }
                }
            }
            StandardOverrideMenu(
                values: picked.map { shell.standardOverride(for: $0) },
                onSelect: { shell.setStandardOverride($0, for: picked) })
            Button("加入待播清單") { shell.queueCoordinator.appendItemsToQueue(picked) }
            AddToPlaylistMenu(
                items: picked, excluding: doc.id, title: "加入到其他播放清單",
                targets: shell.playlistStore.summaries,
                onAdd: { shell.queueCoordinator.addItemsToPlaylist($0, listID: $1) },
                onCreate: onBeginCreate)
            Divider()
            if picked.count == 1, let item = picked.first {
                Button("匯出…") { onExportItems([item]) }
            } else {
                Button("匯出已選的 \(picked.count) 首…") { onExportItems(picked) }
            }
            Divider()
            Button("從此播放清單移除", role: .destructive) {
                shell.queueCoordinator.removeItemsFromPlaylist(
                    ids: Set(picked.map(\.id)), listID: doc.id)
                selectedIDs.subtract(picked.map(\.id))
            }
        }
    }

    private func removeSelected(from doc: PlaylistDocument) {
        let ids = selectedIDs.intersection(doc.items.map(\.id))
        guard !ids.isEmpty else { return }
        shell.queueCoordinator.removeItemsFromPlaylist(ids: ids, listID: doc.id)
        selectedIDs.subtract(ids)
    }

}

/// One playlist track row (title + fixed-slot synth label + mono duration).
/// Selection tag, highlight chrome and gestures stay at the call site.
private struct PlaylistTrackRow: View {
    let item: PlaylistItem
    let category: SynthCategory
    let chosenStandard: MIDIStandard?
    let durationText: String

    var body: some View {
        HStack(spacing: DesignTokens.space8) {
            Text(item.title).font(DesignTokens.bodyFont)
                .lineLimit(1)
            Spacer(minLength: DesignTokens.space4)
            HStack(spacing: 3) {
                if chosenStandard != nil {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                        .accessibilityHidden(true)
                }
                Label(category.title, systemImage: category.symbolName)
                    .labelStyle(.titleAndIcon)
            }
            .font(DesignTokens.auxFont)
            .foregroundStyle(
                chosenStandard == nil
                    ? Color.secondary : DesignTokens.accentAmber
            )
            .help(
                chosenStandard.map {
                    "已指定 \(displayName(for: $0))，重新偵測不會清除"
                } ?? category.detail)
            Text(durationText)
                .font(DesignTokens.auxFont)
                .monospacedDigit()
                .foregroundStyle(Color.secondary)
                .frame(width: 44, alignment: .trailing)
        }
    }
}
