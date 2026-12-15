// SPDX-License-Identifier: GPL-3.0-or-later
// File sheet (centered 640×560). Two jobs, two tabs: 開啟 (drop zone, one
// open button, recent files with play / add) and 目前檔案 (metadata,
// encoding, lyrics, diagnostics, WAV export). Opens on 目前檔案 when the
// toolbar badge reports warnings.

import SwiftUI
import UniformTypeIdentifiers

enum FileSheetTab: Hashable, Sendable {
    case open
    case current
}

public struct FileSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PlayerViewModel.self) private var player
    @State private var tab: FileSheetTab = .open
    @State private var dropTargeted = false
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space12) {
            HStack {
                Text(DesignTokens.Copy.file).font(DesignTokens.songTitleFont)
                Spacer()
                SegmentedGlass(
                    selection: $tab,
                    options: [
                        .init(
                            value: FileSheetTab.open, title: DesignTokens.Copy.openTab,
                            tip: DesignTokens.Copy.openFileOrFolder),
                        .init(
                            value: FileSheetTab.current, title: currentTabTitle,
                            tip: DesignTokens.Copy.currentFileTab),
                    ]
                )
                Spacer()
                Button(DesignTokens.Copy.done) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            switch tab {
            case .open: openPane
            case .current: currentPane
            }
        }
        .padding(DesignTokens.panelInset)
        .frame(width: DesignTokens.fileSheetWidth, height: DesignTokens.fileSheetHeight)
        .overlay(alignment: .top) {
            ToastHost(center: player.toasts).padding(.top, DesignTokens.space8)
        }
        .onAppear {
            tab = player.hasSong && player.fileWarningCount > 0 ? .current : .open
        }
    }

    private var currentTabTitle: String {
        player.fileWarningCount > 0
            ? "\(DesignTokens.Copy.currentFileTab)（\(player.fileWarningCount)）"
            : DesignTokens.Copy.currentFileTab
    }

    // MARK: - 開啟

    private var openPane: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space16) {
            dropZone
            HStack(alignment: .firstTextBaseline) {
                Text(DesignTokens.Copy.recentFiles).font(DesignTokens.bodyFont.weight(.semibold))
                Spacer()
                Button(DesignTokens.Copy.demoSong) {
                    if let url = demoURL() { Task { await player.playNow(url: url) } }
                }
                .buttonStyle(.link)
                .font(DesignTokens.auxFont)
            }
            if player.recentFiles.isEmpty {
                Text("開過的歌曲會列在這裡。")
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                Spacer(minLength: 0)
            } else {
                List(player.recentFiles, id: \.self) { url in
                    RecentFileRow(url: url)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var dropZone: some View {
        VStack(spacing: DesignTokens.space8) {
            Image(systemName: "pianokeys")
                .font(.system(size: DesignTokens.timeSize))
                .foregroundStyle(dropTargeted ? DesignTokens.accentAmber : Color.secondary)
                .accessibilityHidden(true)
            Text(DesignTokens.Copy.dropHint)
                .font(DesignTokens.bodyFont.weight(.semibold))
            Text(DesignTokens.Copy.dropRule + "。支援 .mid .midi .smf .rmi .kar 與 .m3u8 清單。")
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
            Button(DesignTokens.Copy.openFileOrFolder) {
                Task { await player.openDocument() }
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.accentAmber)
            .padding(.top, DesignTokens.space4)
        }
        .padding(DesignTokens.space16)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.dropZoneHeight)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.radiusPanel)
                .fill(
                    DesignTokens.accentAmber.opacity(
                        dropTargeted ? DesignTokens.selectedPillOpacity : 0))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.radiusPanel)
                .strokeBorder(
                    dropTargeted
                        ? DesignTokens.accentAmber
                        : Color.secondary.opacity(DesignTokens.disabledGlyphOpacity),
                    style: StrokeStyle(
                        lineWidth: dropTargeted ? 2 : 1, dash: [DesignTokens.dropZoneDash])
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            Task { await player.open(urls: await MIDIFileIntake.urls(from: providers)) }
            return true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(DesignTokens.Copy.dropHint)
    }

    // MARK: - 目前檔案

    @ViewBuilder
    private var currentPane: some View {
        if let metadata = player.songMetadata {
            Form {
                Section(
                    player.songTitle ?? metadata.url?.deletingPathExtension().lastPathComponent
                        ?? DesignTokens.Copy.currentFileTab
                ) {
                    LabeledContent("格式", value: metadata.formatDescription)
                    LabeledContent("Port", value: "\(metadata.standards.count)")
                    LabeledContent(
                        "偵測標準",
                        value: metadata.formatDescription.hasPrefix("PLAY5/")
                            ? "PLAY5" : metadata.standards.map(displayName).joined(separator: " / ")
                    )
                    LabeledContent(
                        "時長", value: DesignTokens.Copy.formatClock(metadata.durationSeconds))
                    if let measures = player.scoreSnapshot?.segments.reduce(
                        0, { $0 + $1.measures.count })
                    {
                        LabeledContent("小節數", value: "\(measures)")
                    }
                    if let folder = metadata.url?.deletingLastPathComponent().path {
                        LabeledContent("位置") {
                            Text(folder)
                                .lineLimit(1).truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    }
                }
                Section("文字編碼") {
                    LabeledContent("偵測結果", value: metadata.encodingName ?? "UTF-8 / ASCII")
                    Picker(
                        "強制編碼",
                        selection: Binding(
                            get: { player.settings.encodingRegion },
                            set: { value in
                                player.settings.encodingRegion = value
                                if let url = player.songMetadata?.url {
                                    Task { await player.load(url: url) }
                                }
                            })
                    ) {
                        Text("自動").tag("auto")
                        Text("UTF-8").tag("UTF-8")
                        Text("Big5").tag("Big5")
                        Text("Shift-JIS").tag("Shift-JIS")
                        Text("GB18030").tag("GB18030")
                    }
                }
                if !player.lyricTimeline.lines.isEmpty {
                    Section("歌詞") { lyrics }
                }
                Section { DiagnosticsView() }
                Section { ExportView() }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        } else {
            VStack(spacing: DesignTokens.space12) {
                Text(DesignTokens.Copy.noSongLoaded)
                    .foregroundStyle(Color.secondary)
                Button(DesignTokens.Copy.openTab) { tab = .open }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var lyrics: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(Array(player.lyricTimeline.lines.enumerated()), id: \.offset) {
                        index, line in
                        Text(line.text).fontWeight(line == player.currentLyric ? .bold : .regular)
                            .foregroundStyle(
                                line == player.currentLyric
                                    ? DesignTokens.accentAmber : Color.primary
                            ).id(index)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 120)
                .onChange(of: player.currentLyric) { _, current in
                    if let current, let index = player.lyricTimeline.lines.lastIndex(of: current) {
                        withAnimation { proxy.scrollTo(index, anchor: .center) }
                    }
                }
        }
    }

    private func demoURL() -> URL? {
        let dir = player.demoDirectory
        let url = dir.appendingPathComponent("Demo.mid")
        let track: [UInt8] = [
            0, 0x90, 60, 96, 0x83, 0x60, 0x80, 60, 0,
            0, 0x90, 64, 96, 0x83, 0x60, 0x80, 64, 0,
            0, 0x90, 67, 96, 0x83, 0x60, 0x80, 67, 0, 0, 0xff, 0x2f, 0,
        ]
        let data = Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                try data.write(to: url, options: .atomic)
            }
            return url
        } catch {
            player.toasts.enqueue("無法建立示範曲：\(error.localizedDescription)")
            return nil
        }
    }
}

/// Recent file: name + folder; ▶ plays now, ＋ adds to the queue.
private struct RecentFileRow: View {
    let url: URL
    @Environment(PlayerViewModel.self) private var player

    var body: some View {
        let exists = FileManager.default.fileExists(atPath: url.path)
        HStack(spacing: DesignTokens.space8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(DesignTokens.bodyFont)
                    .lineLimit(1).truncationMode(.tail)
                Text(
                    exists
                        ? url.deletingLastPathComponent().lastPathComponent
                        : DesignTokens.Copy.missingFile
                )
                .font(DesignTokens.auxFont)
                .foregroundStyle(exists ? Color.secondary : Color.orange)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
            TipIconButton(
                icon: "play.fill", label: DesignTokens.Copy.play, tip: DesignTokens.Copy.play,
                disabled: !exists
            ) {
                Task { await player.playNow(url: url) }
            }
            TipIconButton(
                icon: "text.badge.plus", label: DesignTokens.Copy.addToQueue,
                tip: DesignTokens.Copy.addToQueue, disabled: !exists
            ) {
                player.appendToQueue(urls: [url])
                player.toasts.enqueue(DesignTokens.Copy.addedToQueue(1))
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if exists { Task { await player.playNow(url: url) } } }
        .help(url.path)
    }
}
