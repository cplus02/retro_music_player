// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Pure presentation of playlist search results; navigation and highlight
/// timing stay with the owner (the main window struct).
struct PlaylistSearchResultsView: View {
    let query: String
    let documents: [PlaylistDocument]
    let categoryOf: (PlaylistItem) -> SynthCategory
    let onSelectPlaylist: (UUID) -> Void
    let onSelectTrack: (UUID, UUID) -> Void

    var body: some View {
        let result = PlaylistSearchEngine.search(query: query, in: documents)
        return Group {
            if result.isEmpty {
                VStack(spacing: DesignTokens.space8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: DesignTokens.songTitleSize))
                        .foregroundStyle(Color.secondary)
                        .accessibilityHidden(true)
                    Text("在播放清單中找不到「\(query)」")
                        .font(DesignTokens.bodyFont)
                    Text("此搜尋涵蓋所有播放清單名稱與清單內的曲目")
                        .font(DesignTokens.auxFont)
                        .foregroundStyle(Color.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, DesignTokens.space32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !result.playlists.isEmpty {
                        Section("播放清單（\(result.playlists.count)）") {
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
                                        Text("\(match.trackCount) 首")
                                            .font(DesignTokens.auxFont)
                                            .monospacedDigit()
                                            .foregroundStyle(Color.secondary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("播放清單 \(match.name)，\(match.trackCount) 首")
                            }
                        }
                    }
                    if !result.tracks.isEmpty {
                        Section("播放清單內的曲目（\(result.tracks.count)）") {
                            ForEach(result.tracks) { match in
                                let category = categoryOf(match.item)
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
                                            Text("位於「\(match.playlistName)」")
                                                .font(DesignTokens.auxFont)
                                                .foregroundStyle(Color.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: DesignTokens.space4)
                                        Label(category.title, systemImage: category.symbolName)
                                            .font(DesignTokens.auxFont)
                                            .foregroundStyle(Color.secondary)
                                            .help(category.detail)
                                        Text(
                                            match.item.durationSec.flatMap {
                                                $0 > 0 ? DesignTokens.Copy.formatClock($0) : nil
                                            } ?? "--:--"
                                        )
                                        .font(DesignTokens.auxFont)
                                        .monospacedDigit()
                                        .foregroundStyle(Color.secondary)
                                        .frame(width: 44, alignment: .trailing)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("\(match.item.title)，位於 \(match.playlistName)")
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
