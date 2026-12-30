// SPDX-License-Identifier: GPL-3.0-or-later

import MidiEngineKit
import SwiftUI

/// Pure presentation of playlist search results; navigation and highlight
/// timing stay with the owner (the main window struct).
struct PlaylistSearchResultsView: View {
    let query: String
    let documents: [PlaylistDocument]
    let categoryOf: (PlaylistItem) -> SynthCategory
    /// 逐曲指定規格與播放音源（nil = 自動／跟隨全域）。與其他曲目列一樣
    /// 交給共用的 TrackFormatBadge（播放清單模式）顯示：指定音源時只顯示
    /// music.note＋裝置名；預設不指定，呼叫端有資料時才傳入。
    var standardOverrideOf: (PlaylistItem) -> MIDIStandard? = { _ in nil }
    var specifiedPlaybackSourceOf: (PlaylistItem) -> SpecifiedPlaybackSource? = { _ in nil }
    /// Library-scan duration lookup (same fallback the playlist detail
    /// and queue rows use; stored items often carry no durationSec).
    let durationOf: (PlaylistItem) -> Double?
    /// Missing item ids from the playlist store; disables Finder reveal when
    /// the track's file cannot be resolved.
    let missingIDs: Set<UUID>
    let onSelectPlaylist: (UUID) -> Void
    let onSelectTrack: (UUID, UUID) -> Void

    /// Item's own duration first, then the library scan's; "--:--" when
    /// neither is known (same rule as the playlist detail rows).
    static func durationText(for item: PlaylistItem, scannedDuration: Double?) -> String {
        (item.durationSec ?? scannedDuration).flatMap {
            $0 > 0 ? DesignTokens.Copy.formatClock($0) : nil
        } ?? "--:--"
    }

    var body: some View {
        let result = PlaylistSearchEngine.search(query: query, in: documents)
        return Group {
            if result.isEmpty {
                VStack(spacing: DesignTokens.space8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: DesignTokens.songTitleSize))
                        .foregroundStyle(Color.secondary)
                        .accessibilityHidden(true)
                    Text(L10n.tr("ui.1c69dc2180", "\(query)"))
                        .font(DesignTokens.bodyFont)
                    Text(L10n.tr("ui.4ea5a97d83"))
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, DesignTokens.space32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !result.playlists.isEmpty {
                        Section(L10n.tr("ui.907b4c2cec", "\(result.playlists.count)")) {
                            ForEach(result.playlists) { match in
                                Button {
                                    onSelectPlaylist(match.id)
                                } label: {
                                    HStack(spacing: DesignTokens.space8) {
                                        Image(systemName: "music.note.list")
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 20)
                                            .accessibilityHidden(true)
                                        Text(match.name).font(DesignTokens.bodyFont)
                                            .lineLimit(1)
                                        Spacer(minLength: DesignTokens.space4)
                                        Text(L10n.tr("ui.08cad27423", Int64(match.trackCount)))
                                            .font(DesignTokens.auxFont)
                                            .monospacedDigit()
                                            .foregroundStyle(Color.secondary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(
                                    L10n.tr(
                                        "ui.8fb5115018", "\(match.name)", Int64(match.trackCount)))
                            }
                        }
                    }
                    if !result.tracks.isEmpty {
                        Section(L10n.tr("ui.024f795892", "\(result.tracks.count)")) {
                            ForEach(result.tracks) { match in
                                let category = categoryOf(match.item)
                                let chosenStandard = standardOverrideOf(match.item)
                                let specifiedSource = specifiedPlaybackSourceOf(match.item)
                                let badge = TrackFormatBadgePresentation.make(
                                    category: category, chosenStandard: chosenStandard,
                                    specifiedPlaybackSource: specifiedSource)
                                Button {
                                    onSelectTrack(match.playlistID, match.item.id)
                                } label: {
                                    HStack(spacing: DesignTokens.space8) {
                                        Image(systemName: "music.note")
                                            .foregroundStyle(Color.secondary)
                                            .frame(width: 20)
                                            .accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(match.item.title).font(DesignTokens.bodyFont)
                                                .lineLimit(1)
                                                .trackPathHelp(match.item.fallbackPath)
                                            Text(L10n.tr("ui.426c75a865", "\(match.playlistName)"))
                                                .font(DesignTokens.auxFont)
                                                .foregroundStyle(Color.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: DesignTokens.space4)
                                        TrackFormatBadge(
                                            category: category, chosenStandard: chosenStandard,
                                            specifiedPlaybackSource: specifiedSource)
                                        Text(
                                            Self.durationText(
                                                for: match.item,
                                                scannedDuration: durationOf(match.item))
                                        )
                                        .font(DesignTokens.auxFont)
                                        .monospacedDigit()
                                        .foregroundStyle(Color.secondary)
                                        .frame(width: 44, alignment: .trailing)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(
                                    L10n.tr(
                                        "ui.130f7890c5", "\(match.item.title)",
                                        "\(match.playlistName)")
                                        + badge.accessibilityFragment
                                )
                                .contextMenu {
                                    RevealTracksInFinderButton(
                                        items: [match.item], missingIDs: missingIDs)
                                }
                            }
                        }
                    }
                    // Keep the last rows clear of the floating player capsule.
                    Color.clear.frame(height: 72).listRowSeparator(.hidden)
                }
                .listStyle(.inset)
            }
        }
    }
}
