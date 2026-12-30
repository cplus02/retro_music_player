// SPDX-License-Identifier: GPL-3.0-or-later

import MidiEngineKit
import SwiftUI

/// 合成器種類內容區 (songs of saved playlists + queue, by detected standard).
/// Page skeleton (title, capsule spacing) stays with the main window struct.
struct SynthCategoryView: View {
    @Environment(PlayerViewModel.self) private var shell
    let category: SynthCategory
    let query: String
    @Binding var selectedIDs: Set<UUID>
    let onExportItems: ([PlaylistItem]) -> Void
    let onBeginCreate: ([PlaylistItem]) -> Void
    /// After a successful append-to-queue click: the owner jumps to Now Playing.
    let onAppendToQueue: () -> Void

    private func filteredSynth(_ entries: [SynthTrackEntry]) -> [SynthTrackEntry] {
        guard !query.isEmpty else { return entries }
        return entries.filter { entry in
            entry.item.title.localizedCaseInsensitiveContains(query)
                || entry.folderName.localizedCaseInsensitiveContains(query)
                || entry.sourceNames.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    private func synthHeader(_ category: SynthCategory, entries: [SynthTrackEntry]) -> some View {
        HStack(spacing: DesignTokens.space12) {
            Image(systemName: category.symbolName)
                .font(.system(size: DesignTokens.songTitleSize))
                .foregroundStyle(Color.accentColor)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(category.title).font(DesignTokens.songTitleFont)
                Text(L10n.tr("ui.4c0e9759a8", "\(category.detail)", Int64(entries.count)))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if !selectedIDs.isEmpty {
                Text(L10n.tr("ui.6eab8bd4d1", Int64(selectedIDs.count)))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
            }
            if !entries.isEmpty {
                Button(L10n.tr("ui.ba05657fe8")) {
                    appendToQueue { shell.appendSynthEntriesToQueue(entries) }
                }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .controlSize(.small)
            }
            Button(L10n.tr("ui.bb9ee544ec")) { shell.reinspectSynthTracks(entries) }
                .buttonStyle(.plain)
                .foregroundStyle(entries.isEmpty ? Color.secondary.opacity(0.5) : Color.accentColor)
                .controlSize(.small)
                .disabled(entries.isEmpty)
                .help(L10n.tr("ui.f57089e07a"))
        }
        .padding(DesignTokens.panelInset)
    }

    var body: some View {
        let entries = shell.synthEntries(for: category)
        let shown = filteredSynth(entries)
        let playbackSources = shell.playbackSources
        return VStack(alignment: .leading, spacing: 0) {
            synthHeader(category, entries: entries)
            if entries.isEmpty {
                synthEmptyNote(category)
            } else if shown.isEmpty {
                Text(DesignTokens.Copy.noSearchResult)
                    .foregroundStyle(Color.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedIDs) {
                    ForEach(shown) { entry in
                        SynthTrackRow(
                            entry: entry, isMissing: shell.playlistStore.isMissing(entry.item),
                            standardOverride: shell.standardOverride(for: entry.item),
                            specifiedPlaybackSource: PlaybackSourcePresentation.specified(
                                id: shell.playbackSource(for: entry.item), among: playbackSources)
                        )
                        .tag(entry.id)
                        .contentShape(Rectangle())
                        .simultaneousGesture(
                            TapGesture(count: 2).onEnded {
                                Task { await shell.playSynthEntry(entry) }
                            }
                        )
                    }
                    Color.clear
                        .frame(height: 72)
                        .listRowSeparator(.hidden)
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: UUID.self) { ids in
                    synthMenu(ids: ids, in: entries)
                }
            }
        }
    }

    private func synthEmptyNote(_ category: SynthCategory) -> some View {
        VStack(spacing: DesignTokens.space8) {
            Image(systemName: category.symbolName)
                .font(.system(size: DesignTokens.songTitleSize))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
            if category == .unidentified {
                Text(L10n.tr("ui.0ea194235e"))
                    .font(DesignTokens.bodyFont)
                Text(L10n.tr("ui.21a8c3efd1"))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
            } else {
                Text(L10n.tr("ui.9cf4d3dc93", "\(category.title)"))
                    .font(DesignTokens.bodyFont)
                Text(L10n.tr("ui.8080d0e713", "\(category.title)"))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .multilineTextAlignment(.center)
            }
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

    /// Category right-click menu: play, queue, export (never deletes files).
    @ViewBuilder
    private func synthMenu(ids: Set<UUID>, in entries: [SynthTrackEntry]) -> some View {
        let picked = entries.filter { ids.contains($0.id) }
        if picked.count == 1, let entry = picked.first {
            Button(L10n.tr("copy.play")) { Task { await shell.playSynthEntry(entry) } }
            Button(L10n.tr("ui.b7ce4590c6")) { onExportItems([entry.item]) }
        } else if picked.count > 1 {
            Button(L10n.tr("ui.d562a674af", Int64(picked.count))) {
                onExportItems(picked.map(\.item))
            }
        }
        StandardOverrideMenu(
            values: picked.map { shell.standardOverride(for: $0.item) },
            onSelect: { shell.setStandardOverride($0, for: picked.map(\.item)) })
        PlaybackSourceOverrideMenu(
            values: picked.map { shell.playbackSource(for: $0.item) },
            options: shell.playbackSources,
            onSelect: { shell.setPlaybackSource($0, for: picked.map(\.item)) })
        Button(L10n.tr("ui.4548fcc14c")) {
            appendToQueue { shell.appendSynthEntriesToQueue(picked) }
        }
        .disabled(picked.isEmpty)
        AddToPlaylistMenu(
            items: picked.map(\.item), targets: shell.playlistStore.summaries,
            onAdd: { shell.queueCoordinator.addItemsToPlaylist($0, listID: $1) },
            onCreate: onBeginCreate)
        if !picked.isEmpty {
            Divider()
            RevealTracksInFinderButton(
                items: picked.map(\.item), missingIDs: shell.playlistStore.missingIDs)
        }
    }
}
