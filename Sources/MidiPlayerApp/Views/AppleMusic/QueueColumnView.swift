// SPDX-License-Identifier: GPL-3.0-or-later

import MidiEngineKit
import SwiftUI
import UniformTypeIdentifiers

/// Permanent queue column (only the queue, nothing else). The drop target
/// keeps `isTargeted: nil`: this column never tracked a drop-target ID.
struct QueueColumnView: View {
    @Environment(PlayerViewModel.self) private var shell
    @Binding var selectedIDs: Set<UUID>
    let onSaveQueue: () -> Void
    let onExportItems: ([PlaylistItem]) -> Void
    let onBeginCreate: ([PlaylistItem]) -> Void

    @ViewBuilder
    private func autoSortOption(_ title: String, _ mode: QueueAutoSort) -> some View {
        Button {
            shell.queueCoordinator.setQueueAutoSort(mode)
        } label: {
            if shell.settings.queueAutoSort == mode {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var durationLabel: String {
        let duration = shell.queueCoordinator.queueDuration
        if duration.unknownCount == 0 {
            return L10n.tr("queue.totalDuration", duration.clock)
        }
        if duration.unknownCount == shell.queueCoordinator.queue.count {
            return L10n.tr("queue.unknownDuration")
        }
        return L10n.tr("queue.partialDuration", duration.clock, Int64(duration.unknownCount))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DesignTokens.space8) {
                Text(L10n.tr("copy.queueSourceName"))
                    .font(DesignTokens.bodyFont.weight(.semibold))
                Text(L10n.tr("ui.08cad27423", Int64(shell.queueCoordinator.queue.queue.count)))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button {
                    onSaveQueue()
                } label: {
                    Image(systemName: "text.badge.plus")
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    shell.queueCoordinator.queue.queue.isEmpty
                        ? Color.secondary.opacity(0.5) : Color.accentColor
                )
                .disabled(shell.queueCoordinator.queue.queue.isEmpty)
                .help(L10n.tr("ui.f6565a4967"))
                .accessibilityLabel(L10n.tr("AppleMusicWindow.saveQueue"))
                Menu {
                    Button(L10n.tr("ui.000011690f")) {
                        shell.queueCoordinator.sortQueue(ascending: true)
                    }
                    .disabled(shell.queueCoordinator.queue.queue.count < 2)
                    Button(L10n.tr("ui.6ea608bf7d")) {
                        shell.queueCoordinator.sortQueue(ascending: false)
                    }
                    .disabled(shell.queueCoordinator.queue.queue.count < 2)
                    Divider()
                    Section(L10n.tr("ui.99e3330469")) {
                        autoSortOption(L10n.tr("ui.b79d19f356"), .ascending)
                        autoSortOption("Z → A", .descending)
                        autoSortOption(L10n.tr("ui.7860018e9c"), .off)
                    }
                } label: {
                    Label(L10n.tr("ui.dc35af8d69"), systemImage: "arrow.up.arrow.down")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L10n.tr("ui.4a394bee83"))
                Button(L10n.tr("ui.84fcd70d42")) {
                    Task { await shell.queueCoordinator.clearQueue() }
                }
                .buttonStyle(.plain)
                .foregroundStyle(
                    shell.queueCoordinator.queue.queue.isEmpty
                        ? Color.secondary.opacity(0.5) : Color.accentColor
                )
                .disabled(shell.queueCoordinator.queue.queue.isEmpty)
            }
            .padding(.horizontal, DesignTokens.space12)
            .padding(.vertical, DesignTokens.space8)
            Divider()
            if shell.queueCoordinator.queue.queue.isEmpty {
                VStack(spacing: DesignTokens.space8) {
                    Image(systemName: "music.note.list")
                        .foregroundStyle(Color.secondary)
                    Text(L10n.tr("ui.ec23c4bcdf"))
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let durationOf = shell.library.durationLookup()
                let skipPref = shell.queueCoordinator.effectiveShortTrackSkip
                let playbackSources = shell.playbackSources
                List(selection: $selectedIDs) {
                    ForEach(
                        Array(shell.queueCoordinator.queue.queue.enumerated()), id: \.element.id
                    ) {
                        index, item in
                        let knownDuration =
                            item.durationSec.flatMap { $0 >= 0 && $0.isFinite ? $0 : nil }
                            ?? durationOf(item)
                        QueueRow(
                            item: item, index: index,
                            isCurrent: shell.queueCoordinator.queue.currentIndex == index,
                            isMissing: shell.playlistStore.isMissing(item),
                            scannedDuration: durationOf(item),
                            category: shell.synthCategory(for: item),
                            standardOverride: shell.standardOverride(for: item),
                            specifiedPlaybackSource: PlaybackSourcePresentation.specified(
                                id: shell.playbackSource(for: item), among: playbackSources),
                            isSkippedShort: index != shell.queueCoordinator.queue.currentIndex
                                && skipPref.shouldSkip(durationSeconds: knownDuration)
                        )
                        .tag(item.id)
                        .contentShape(Rectangle())
                        .simultaneousGesture(
                            TapGesture(count: 2).onEnded {
                                Task { await shell.queueCoordinator.playQueueItem(at: index) }
                            }
                        )
                    }
                    .onMove { source, destination in
                        shell.queueCoordinator.moveQueue(from: source, to: destination)
                    }
                    .onDelete { offsets in
                        shell.queueCoordinator.removeQueue(at: offsets)
                    }
                }
                .listStyle(.plain)
                .onDeleteCommand {
                    let ids = selectedIDs
                    let offsets = IndexSet(
                        shell.queueCoordinator.queue.queue.enumerated().compactMap {
                            index, item in ids.contains(item.id) ? index : nil
                        })
                    if !offsets.isEmpty {
                        shell.queueCoordinator.removeQueue(at: offsets)
                    }
                }
                .contextMenu(forSelectionType: UUID.self) { ids in
                    let picked = shell.queueCoordinator.queue.queue.filter { ids.contains($0.id) }
                    if picked.count == 1, let item = picked.first,
                        let idx = shell.queueCoordinator.queue.queue.firstIndex(where: {
                            $0.id == item.id
                        })
                    {
                        Button(L10n.tr("copy.play")) {
                            Task { await shell.queueCoordinator.playQueueItem(at: idx) }
                        }
                        Button(L10n.tr("ui.b7ce4590c6")) { onExportItems([item]) }
                    } else if picked.count > 1 {
                        Button(L10n.tr("ui.d562a674af", Int64(picked.count))) {
                            onExportItems(picked)
                        }
                    }
                    AddToPlaylistMenu(
                        items: picked, targets: shell.playlistStore.summaries,
                        onAdd: { shell.queueCoordinator.addItemsToPlaylist($0, listID: $1) },
                        onCreate: onBeginCreate)
                    StandardOverrideMenu(
                        values: picked.map { shell.standardOverride(for: $0) },
                        onSelect: { std in shell.setStandardOverride(std, for: picked) }
                    )
                    PlaybackSourceOverrideMenu(
                        values: picked.map { shell.playbackSource(for: $0) },
                        options: shell.playbackSources,
                        onSelect: { src in shell.setPlaybackSource(src, for: picked) }
                    )
                    if !picked.isEmpty {
                        Divider()
                        RevealTracksInFinderButton(
                            items: picked, missingIDs: shell.playlistStore.missingIDs)
                    }
                    Divider()
                    Button(L10n.tr("ui.f4cfb1e90c"), role: .destructive) {
                        let offsets = IndexSet(
                            picked.compactMap { item in
                                shell.queueCoordinator.queue.queue.firstIndex(where: {
                                    $0.id == item.id
                                })
                            })
                        if !offsets.isEmpty { shell.queueCoordinator.removeQueue(at: offsets) }
                    }
                    .disabled(picked.isEmpty)
                }
            }
            Divider()
            Text(durationLabel)
                .font(DesignTokens.auxFont)
                .monospacedDigit()
                .foregroundStyle(Color.secondary)
                .padding(.horizontal, DesignTokens.space12)
                .padding(.vertical, DesignTokens.space8)
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            Task {
                let urls = await MIDIFileIntake.urls(from: providers)
                let midis = MIDIFileIntake.midiFiles(in: urls)
                if !midis.isEmpty { shell.queueCoordinator.appendToQueue(urls: midis) }
            }
            return true
        }
    }
}
