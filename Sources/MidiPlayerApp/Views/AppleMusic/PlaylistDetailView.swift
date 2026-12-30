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
    /// After a successful append-to-queue click: the owner jumps to Now Playing.
    let onAppendToQueue: () -> Void
    /// A track started playing right away (empty-queue double-click / this
    /// menu's Play): the owner jumps to Now Playing.
    let onShowNowPlaying: () -> Void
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
                        let playbackSources = shell.playbackSources
                        List(selection: $selectedIDs) {
                            ForEach(items, id: \.element.id) { offset, item in
                                let isHighlighted =
                                    highlightedTrack
                                    == HighlightedPlaylistTrack(playlistID: id, itemID: item.id)
                                let category = shell.synthCategory(for: item)
                                let chosenStandard = shell.standardOverride(for: item)
                                let specifiedPlaybackSource = PlaybackSourcePresentation.specified(
                                    id: shell.playbackSource(for: item), among: playbackSources)
                                PlaylistTrackRow(
                                    item: item, category: category, chosenStandard: chosenStandard,
                                    specifiedPlaybackSource: specifiedPlaybackSource,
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
                                        } else {
                                            onShowNowPlaying()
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
                Text(L10n.tr("ui.a5c52514e6")).foregroundStyle(Color.secondary)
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
                    .help(L10n.tr("AppleMusicWindow.rename"))
                    .accessibilityLabel(L10n.tr("AppleMusicWindow.rename"))
                }
                Text(L10n.tr("ui.08cad27423", Int64(doc.items.count)))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
            }
            Spacer(minLength: DesignTokens.space8)
            if !selectedIDs.isEmpty {
                Text(L10n.tr("ui.6eab8bd4d1", Int64(selectedIDs.count)))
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
            .help(L10n.tr("ui.ed42a456bd"))
            .accessibilityLabel(L10n.tr("ui.3ac228c8e1"))
            Button {
                onPlayPlaylist(doc.id)
            } label: {
                Image(systemName: "play.fill")
            }
            .disabled(doc.items.isEmpty)
            .help(L10n.tr("ui.cc2b62a5a6"))
            .accessibilityLabel(L10n.tr("copy.play"))
            Button {
                appendToQueue { shell.queueCoordinator.appendListToQueue(id: doc.id) }
            } label: {
                Image(systemName: "text.badge.plus")
            }
            .disabled(doc.items.isEmpty)
            .help(L10n.tr("ui.4548fcc14c"))
            .accessibilityLabel(L10n.tr("ui.06f05d3531"))
            Menu {
                manageItems(doc.id, doc.name)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L10n.tr("ui.9b0c6c7858"))
            .accessibilityLabel(L10n.tr("ui.9b0c6c7858"))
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
            Text(L10n.tr("ui.e404a01eca"))
                .font(DesignTokens.bodyFont)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
            Button(L10n.tr("ui.ed42a456bd")) {
                shell.queueCoordinator.pickFilesForPlaylist(listID: id)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, DesignTokens.space32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Runs an append, then jumps to Now Playing when anything was
    /// actually added (all-missing appends stay put).
    private func appendToQueue(_ action: () -> Void) {
        let before = shell.queueCoordinator.queue.queue.count
        action()
        if shell.queueCoordinator.queue.queue.count != before { onAppendToQueue() }
    }

    /// Right-click menu on playlist songs (blank area → 新增曲目…). Removing
    /// only edits the list; MIDI files on disk stay.
    @ViewBuilder
    private func playlistItemMenu(ids: Set<UUID>, in doc: PlaylistDocument) -> some View {
        let picked = doc.items.filter { ids.contains($0.id) }
        if picked.isEmpty {
            Button(L10n.tr("ui.ed42a456bd")) {
                shell.queueCoordinator.pickFilesForPlaylist(listID: doc.id)
            }
        } else {
            if picked.count == 1, let item = picked.first,
                let index = doc.items.firstIndex(where: { $0.id == item.id })
            {
                Button(L10n.tr("copy.play")) {
                    onShowNowPlaying()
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
            PlaybackSourceOverrideMenu(
                values: picked.map { shell.playbackSource(for: $0) },
                options: shell.playbackSources,
                onSelect: { shell.setPlaybackSource($0, for: picked) })
            Button(L10n.tr("ui.4548fcc14c")) {
                appendToQueue { shell.queueCoordinator.appendItemsToQueue(picked) }
            }
            AddToPlaylistMenu(
                items: picked, excluding: doc.id, title: L10n.tr("ui.5bca94837e"),
                targets: shell.playlistStore.summaries,
                onAdd: { shell.queueCoordinator.addItemsToPlaylist($0, listID: $1) },
                onCreate: onBeginCreate)
            Divider()
            if picked.count == 1, let item = picked.first {
                Button(L10n.tr("ui.b7ce4590c6")) { onExportItems([item]) }
            } else {
                Button(L10n.tr("ui.d562a674af", Int64(picked.count))) { onExportItems(picked) }
            }
            Divider()
            RevealTracksInFinderButton(items: picked, missingIDs: shell.playlistStore.missingIDs)
            Divider()
            Button(L10n.tr("ui.aa020eea7e"), role: .destructive) {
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
    /// 逐曲指定播放音源（nil = 跟隨全域），與規格指定共用同一組徽章
    /// （TrackFormatBadge 播放清單模式）：指定時只顯示 music.note＋裝置名，
    /// 不顯示圖釘、規格圖示或規格名，本列不另畫標示。
    let specifiedPlaybackSource: SpecifiedPlaybackSource?
    let durationText: String

    var body: some View {
        HStack(spacing: DesignTokens.space8) {
            Text(item.title).font(DesignTokens.bodyFont)
                .lineLimit(1)
                .trackPathHelp(item.fallbackPath)
            Spacer(minLength: DesignTokens.space4)
            TrackFormatBadge(
                category: category, chosenStandard: chosenStandard,
                specifiedPlaybackSource: specifiedPlaybackSource)
            Text(durationText)
                .font(DesignTokens.auxFont)
                .monospacedDigit()
                .foregroundStyle(Color.secondary)
                .frame(width: 44, alignment: .trailing)
        }
    }
}
