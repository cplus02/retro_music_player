// SPDX-License-Identifier: GPL-3.0-or-later
// Export sheet: pick what to export (scope), the format and its quality,
// then choose the destination. Works for one song (save panel) or many
// (folder panel).

import CoreGraphics
import MidiAudio
import SwiftUI
import UniformTypeIdentifiers

extension ExportMediaFormat {
    /// Menu name. Presentation lives in the app layer; the engine-side
    /// enum carries only technical identifiers.
    var displayName: String {
        switch self {
        case .wav: "WAV（無損）"
        case .flac: "FLAC（無損壓縮）"
        case .m4aAAC: "M4A / AAC（高相容壓縮）"
        case .alac: "ALAC（Apple 無損）"
        case .aiff: "AIFF（無損）"
        case .mp4Video: "MP4 影片（H.264 + AAC）"
        }
    }
}

struct ExportView: View {
    @Environment(PlayerViewModel.self) private var player
    private let choices: [ExportScopeChoice]
    @State private var scope: ExportScope
    @State private var mediaFormat: ExportMediaFormat = .wav
    @State private var quality = ExportQuality.default(for: .wav)
    @State private var rounds = 1
    @State private var fadeText = "0"
    @State private var limitText = "0"
    @State private var applyPerformance: Bool
    @State private var video = VideoExportSettings()
    /// The title last typed by the app itself (not the user), so a scope
    /// change re-fills it only while the user has not edited it.
    @State private var autoTitle = ""
    @State private var previewImage: CGImage?
    /// Set when shown as its own sheet: the sheet gets a roomier minimum size.
    private let sheetSizing: Bool

    init(choices: [ExportScopeChoice], initialScope: ExportScope, sheetSizing: Bool = false) {
        self.sheetSizing = sheetSizing
        let usable =
            choices.contains { $0.scope == initialScope }
            ? initialScope : (choices.first?.scope ?? .currentSong)
        self.choices = choices
        _scope = State(initialValue: usable)
        let count = choices.first { $0.scope == usable }?.targets.count ?? 0
        _applyPerformance = State(initialValue: count <= 1)
    }

    /// Legacy entry: an explicit list of targets (or none, from the file sheet).
    init(targets: [ExportTarget] = [], skipped: Int = 0) {
        self.init(
            choices: [
                ExportScopeChoice(
                    scope: targets.count > 1 ? .selected : .currentSong,
                    targets: targets, skipped: skipped)
            ],
            initialScope: targets.count > 1 ? .selected : .currentSong)
    }

    private var current: ExportScopeChoice? { choices.first { $0.scope == scope } }
    private var targets: [ExportTarget] { current?.targets ?? [] }
    private var skipped: Int { current?.skipped ?? 0 }
    private var isBatch: Bool { targets.count > 1 }
    /// Scopes shown in the picker: the ones with songs, plus the active one.
    private var visibleChoices: [ExportScopeChoice] {
        choices.filter { $0.isAvailable || $0.scope == scope }
    }

    var body: some View {
        Form {
            if visibleChoices.count > 1 {
                Section("匯出範圍") {
                    Picker("範圍", selection: $scope) {
                        ForEach(visibleChoices) { choice in
                            Text(choice.title).tag(choice.scope)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: scope) { _, _ in
                        applyPerformance = targets.count <= 1
                    }
                }
            } else if let named = current, named.scope == .wholeList,
                let name = named.labelOverride, !name.isEmpty
            {
                // Only one scope on offer (sidebar right-click): still say
                // which playlist this exports.
                Section("匯出範圍") {
                    Label(named.title, systemImage: "music.note.list")
                }
            }
            Section {
                if targets.isEmpty {
                    Text("沒有可匯出的曲目").foregroundStyle(.secondary)
                } else if !isBatch, let target = targets.first {
                    LabeledContent("匯出曲目", value: target.title)
                    if skipped > 0 {
                        Text("有 \(skipped) 首找不到檔案，已略過。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("批次匯出 \(targets.count) 首曲目")
                        .font(.headline)
                    ForEach(targets.prefix(8)) { target in
                        Text(target.title).lineLimit(1)
                    }
                    if targets.count > 8 {
                        Text("…等 \(targets.count) 首").foregroundStyle(.secondary)
                    }
                    if skipped > 0 {
                        Text("其中 \(skipped) 首找不到檔案，將略過，只匯出其餘 \(targets.count) 首。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(
                    targets.count <= 1
                        ? (targets.first.map { "匯出「\($0.title)」" } ?? "匯出")
                        : "批次匯出"
                )
            }
            Section("格式") {
                Picker("格式", selection: $mediaFormat) {
                    ForEach(ExportMediaFormat.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }
                .onChange(of: mediaFormat) { _, format in
                    quality = quality.normalized(for: format)
                }
                if !mediaFormat.supportedBitDepths.isEmpty {
                    Picker("位元深度", selection: $quality.bitDepth) {
                        ForEach(mediaFormat.supportedBitDepths) { depth in
                            Text(mediaFormat == .wav ? depth.wavTitle : depth.title).tag(depth)
                        }
                    }
                }
                if !mediaFormat.supportedBitrates.isEmpty, !mediaFormat.isVideo {
                    Picker("位元率", selection: $quality.aacBitrateKbps) {
                        ForEach(mediaFormat.supportedBitrates, id: \.self) { rate in
                            Text("\(rate) kbps").tag(rate)
                        }
                    }
                }
            }
            if mediaFormat.isVideo { videoSections }
            Section("設定") {
                Stepper("輪數：\(rounds)", value: $rounds, in: 1...99)
                HStack {
                    Text("淡出秒數")
                    Spacer()
                    TextField("", text: $fadeText)
                        .frame(width: 50)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                    Text("秒").foregroundStyle(.secondary)
                    Stepper("", onIncrement: { stepFade(by: 1) }, onDecrement: { stepFade(by: -1) })
                        .labelsHidden()
                }
                HStack {
                    Text("上限秒數（0 為不限）")
                    Spacer()
                    TextField("", text: $limitText)
                        .frame(width: 50)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                    Text("秒").foregroundStyle(.secondary)
                    Stepper(
                        "", onIncrement: { stepLimit(by: 1) }, onDecrement: { stepLimit(by: -1) }
                    )
                    .labelsHidden()
                }
                Toggle("套用目前演奏狀態（速度／移調／靜音獨奏）", isOn: $applyPerformance)
                    .font(.body)
                if isBatch {
                    Text("多首批次預設關閉，避免把單首靜音套到整批不同編制的曲子。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                if player.exports.exportProgress != nil {
                    if let status = player.exports.exportBatchStatus {
                        Text(status).font(.body)
                    }
                    ProgressView(value: player.exports.exportProgress)
                    Button("取消", role: .cancel) { player.exports.cancelExport() }
                } else {
                    Button(isBatch ? "選擇資料夾並匯出…" : "選擇位置並匯出…") {
                        startExport()
                    }
                    .disabled(targets.isEmpty)
                }
            } header: {
                Text("輸出")
            } footer: {
                Text("匯出在背景執行，關閉此視窗後仍會繼續，進度顯示於底部膠囊。")
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
        .frame(
            minWidth: sheetSizing ? 560 : nil, idealWidth: sheetSizing ? 600 : nil,
            minHeight: sheetSizing ? (mediaFormat.isVideo ? 640 : 480) : nil,
            idealHeight: sheetSizing ? (mediaFormat.isVideo ? 820 : 680) : nil
        )
        .onAppear {
            video.accentTheme = VideoAccentTheme(lcdTint: player.lcdTint)
            refillTitle()
        }
        .onChange(of: scope) { _, _ in refillTitle() }
    }

    // MARK: MP4 video options

    private func refillTitle() {
        let wanted = targets.count == 1 ? (targets.first?.title ?? "") : ""
        if video.customTitle == autoTitle { video.customTitle = wanted }
        autoTitle = wanted
    }

    private struct PreviewKey: Hashable {
        var video: VideoExportSettings
        var songTitle: String
        var showing: Bool
    }

    private var previewKey: PreviewKey {
        PreviewKey(
            video: video, songTitle: targets.first?.title ?? "", showing: mediaFormat.isVideo)
    }

    @ViewBuilder private var videoSections: some View {
        Section("影片預覽") {
            Group {
                if let image = previewImage {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.12)))
                } else {
                    RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.35))
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay(ProgressView().controlSize(.small))
                }
            }
            .accessibilityLabel("影片預覽")
            Text("預覽為示意畫面（頻譜與進度為範例），實際影片依曲目即時產生。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task(id: previewKey) { await refreshPreview() }

        Section("背景") {
            HStack {
                Button("選擇背景圖片…") { chooseBackground() }
                if let url = video.backgroundImageURL {
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("清除") { video.backgroundImageURL = nil }
                } else {
                    Spacer()
                    Text("未選擇（使用預設 LCD 背景）").foregroundStyle(.secondary)
                }
            }
            if video.backgroundImageURL != nil {
                Picker("縮放方式", selection: $video.backgroundScaleMode) {
                    ForEach(VideoBackgroundScaleMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            HStack {
                Text("背景變暗")
                Slider(value: $video.backgroundDimOpacity, in: 0...VideoExportSettings.maxDim)
                Text("\(Int((video.backgroundDimOpacity * 100).rounded()))%")
                    .monospacedDigit().frame(width: 44, alignment: .trailing)
            }
        }

        Section("自訂訊息") {
            Toggle("顯示標題與副標題", isOn: $video.showTitle)
            if video.showTitle {
                TextField("標題", text: $video.customTitle)
                if isBatch {
                    Text("留空自動套用各曲曲名；填入則所有曲目都使用此標題。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField("副標題／作者", text: $video.customSubtitle)
            }
            TextField("頁尾文字（留空則不顯示）", text: $video.customFooter)
        }

        Section("影片元素與品質") {
            Picker("解析度", selection: $video.resolution) {
                ForEach(VideoResolution.allCases) { Text($0.title).tag($0) }
            }
            Picker("音訊位元率", selection: $video.audioBitrateKbps) {
                ForEach(VideoExportSettings.audioBitrates, id: \.self) {
                    Text("\($0) kbps").tag($0)
                }
            }
            Picker("主題色", selection: $video.accentTheme) {
                ForEach(VideoAccentTheme.allCases) { Text($0.title).tag($0) }
            }
            Toggle("顯示標準標籤（GM／GS／XG…）", isOn: $video.showStandardBadge)
            Toggle("顯示音源名稱", isOn: $video.showSynthSource)
            Toggle("顯示頻譜", isOn: $video.showSpectrum)
            Toggle("顯示進度條", isOn: $video.showProgressBar)
            Text("固定 30 fps，H.264 影片 + AAC 音訊。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func chooseBackground() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "選擇"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        video.backgroundImageURL = url
    }

    private func refreshPreview() async {
        guard mediaFormat.isVideo else { return }
        try? await Task.sleep(for: .milliseconds(150))
        if Task.isCancelled { return }
        let settings = video
        let info =
            targets.first.map { player.exports.videoSongInfo(for: $0) }
            ?? VideoSongInfo(title: "曲名", standardBadge: "GS", synthSource: "FluidSynth")
        let image = await Task.detached(priority: .userInitiated) {
            VideoFrameRenderer.renderPreviewImage(
                settings: settings, metadata: info, size: CGSize(width: 800, height: 450))
        }.value
        if !Task.isCancelled { previewImage = image }
    }

    private func stepFade(by delta: Double) {
        let current = Double(fadeText) ?? 0
        let next = max(0, current + delta)
        fadeText = next.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(next))" : "\(next)"
    }

    private func stepLimit(by delta: Double) {
        let current = Double(limitText) ?? 0
        let next = max(0, current + delta)
        limitText = next.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(next))" : "\(next)"
    }

    private func startExport() {
        guard !targets.isEmpty else { return }
        guard let fade = Double(fadeText), fade.isFinite, fade >= 0,
            let limit = Double(limitText), limit.isFinite, limit >= 0
        else {
            player.toasts.enqueue("請輸入有效的秒數")
            return
        }
        let q = quality.normalized(for: mediaFormat)
        if isBatch {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "匯出到此資料夾"
            guard panel.runModal() == .OK, let dir = panel.url else { return }
            player.exports.exportMedia(
                targets: targets, to: dir, mediaFormat: mediaFormat, quality: q,
                rounds: rounds, fade: fade, limit: limit > 0 ? limit : nil,
                applyCurrentPerformance: applyPerformance, videoSettings: video)
        } else if let target = targets.first {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [mediaFormat.contentType]
            panel.nameFieldStringValue = mediaFormat.fileName(
                base: sanitizedExportBaseName(target.title))
            guard panel.runModal() == .OK, let url = panel.url else { return }
            player.exports.exportMedia(
                targets: [target], to: url, mediaFormat: mediaFormat, quality: q,
                rounds: rounds, fade: fade, limit: limit > 0 ? limit : nil,
                applyCurrentPerformance: applyPerformance, videoSettings: video)
        }
    }
}
