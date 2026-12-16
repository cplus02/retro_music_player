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
                Text("\(category.detail) · \(entries.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if !selectedIDs.isEmpty {
                Text("已選 \(selectedIDs.count) 首")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
            }
            if !entries.isEmpty {
                Button("全部加入待播") { shell.appendSynthEntriesToQueue(entries) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .controlSize(.small)
            }
            Button("重新偵測") { shell.reinspectSynthTracks(entries) }
                .buttonStyle(.plain)
                .foregroundStyle(entries.isEmpty ? Color.secondary.opacity(0.5) : Color.accentColor)
                .controlSize(.small)
                .disabled(entries.isEmpty)
                .help("重新讀取這些檔案，更新合成器種類")
        }
        .padding(DesignTokens.panelInset)
    }

    var body: some View {
        let entries = shell.synthEntries(for: category)
        let shown = filteredSynth(entries)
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
                            standardOverride: shell.standardOverride(for: entry.item)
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
                Text("沒有待辨識的曲目")
                    .font(DesignTokens.bodyFont)
                Text("所有曲目都已偵測完成。")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
            } else {
                Text("沒有 \(category.title) 曲目")
                    .font(DesignTokens.bodyFont)
                Text("目前播放清單與待播清單中沒有 \(category.title) 曲目。將 MIDI 加入待播清單或播放清單後，會自動偵測合成器種類。")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, DesignTokens.space32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Category right-click menu: play, queue, export (never deletes files).
    @ViewBuilder
    private func synthMenu(ids: Set<UUID>, in entries: [SynthTrackEntry]) -> some View {
        let picked = entries.filter { ids.contains($0.id) }
        if picked.count == 1, let entry = picked.first {
            Button("播放") { Task { await shell.playSynthEntry(entry) } }
            Button("匯出…") { onExportItems([entry.item]) }
        } else if picked.count > 1 {
            Button("匯出已選的 \(picked.count) 首…") {
                onExportItems(picked.map(\.item))
            }
        }
        StandardOverrideMenu(
            values: picked.map { shell.standardOverride(for: $0.item) },
            onSelect: { shell.setStandardOverride($0, for: picked.map(\.item)) })
        Button("加入待播清單") { shell.appendSynthEntriesToQueue(picked) }
            .disabled(picked.isEmpty)
        AddToPlaylistMenu(
            items: picked.map(\.item), targets: shell.playlistStore.summaries,
            onAdd: { shell.queueCoordinator.addItemsToPlaylist($0, listID: $1) },
            onCreate: onBeginCreate)
    }
}
