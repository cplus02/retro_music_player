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
        case .wav: L10n.tr("ExportView.wav")
        case .flac: L10n.tr("ExportView.flac")
        case .m4aAAC: L10n.tr("ExportView.m4aAAC")
        case .alac: L10n.tr("ExportView.alac")
        case .aiff: L10n.tr("ExportView.aiff")
        case .mp4Video: L10n.tr("ExportView.mp4Video")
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
    @State private var mix: ExportCoordinator.Mix = .standard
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
                Section(L10n.tr("ui.df63088084")) {
                    Picker(L10n.tr("ui.9c84223500"), selection: $scope) {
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
                Section(L10n.tr("ui.df63088084")) {
                    Label(named.title, systemImage: "music.note.list")
                }
            }
            Section {
                if targets.isEmpty {
                    Text(L10n.tr("ui.165d6a03f3")).foregroundStyle(.secondary)
                } else if !isBatch, let target = targets.first {
                    LabeledContent(L10n.tr("ui.bd8f5c0264"), value: target.title)
                    if skipped > 0 {
                        Text(L10n.tr("ui.32929c4fb9", Int64(skipped)))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(L10n.tr("ui.9deba3d895", Int64(targets.count)))
                        .font(.headline)
                    ForEach(targets.prefix(8)) { target in
                        Text(target.title).lineLimit(1)
                    }
                    if targets.count > 8 {
                        Text(L10n.tr("ui.1901702b64", Int64(targets.count))).foregroundStyle(.secondary)
                    }
                    if skipped > 0 {
                        Text(L10n.tr("ui.0b9e02ebb0", "\(skipped)", "\(targets.count)"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(
                    targets.count <= 1
                        ? (targets.first.map { L10n.tr("ui.df6ff6eb35", "\($0.title)") } ?? L10n.tr("ui.894aa2f237"))
                        : L10n.tr("ui.a04dbb6783")
                )
            }
            Section(L10n.tr("ui.9d2601c843")) {
                Picker(L10n.tr("ui.9d2601c843"), selection: $mediaFormat) {
                    ForEach(ExportMediaFormat.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }
                .onChange(of: mediaFormat) { _, format in
                    quality = quality.normalized(for: format)
                }
                if !mediaFormat.supportedBitDepths.isEmpty {
                    Picker(L10n.tr("ui.dc904985e8"), selection: $quality.bitDepth) {
                        ForEach(mediaFormat.supportedBitDepths) { depth in
                            Text(mediaFormat == .wav ? depth.wavTitle : depth.title).tag(depth)
                        }
                    }
                }
                if !mediaFormat.supportedBitrates.isEmpty, !mediaFormat.isVideo {
                    Picker(L10n.tr("ui.cf47e808e9"), selection: $quality.aacBitrateKbps) {
                        ForEach(mediaFormat.supportedBitrates, id: \.self) { rate in
                            Text("\(rate) kbps").tag(rate)
                        }
                    }
                }
            }
            if mediaFormat.isVideo { videoSections }
            Section(L10n.tr("copy.settings")) {
                Stepper(L10n.tr("ui.11a3f3fa56", "\(rounds)"), value: $rounds, in: 1...99)
                HStack {
                    Text(L10n.tr("ui.10e3c34afe"))
                    Spacer()
                    TextField("", text: $fadeText)
                        .frame(width: 50)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                    Text(L10n.tr("ui.eb6aaba1a1")).foregroundStyle(.secondary)
                    Stepper("", onIncrement: { stepFade(by: 1) }, onDecrement: { stepFade(by: -1) })
                        .labelsHidden()
                }
                HStack {
                    Text(L10n.tr("ui.44f4534e7b"))
                    Spacer()
                    TextField("", text: $limitText)
                        .frame(width: 50)
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                    Text(L10n.tr("ui.eb6aaba1a1")).foregroundStyle(.secondary)
                    Stepper(
                        "", onIncrement: { stepLimit(by: 1) }, onDecrement: { stepLimit(by: -1) }
                    )
                    .labelsHidden()
                }
                Picker(L10n.tr("ExportView.mix"), selection: $mix) {
                    Text(L10n.tr("ExportView.mix.standard")).tag(ExportCoordinator.Mix.standard)
                    Text(L10n.tr("ExportView.mix.headphones")).tag(ExportCoordinator.Mix.headphones)
                    Text(L10n.tr("ExportView.mix.raw")).tag(ExportCoordinator.Mix.raw)
                }
                .pickerStyle(.menu)
                Toggle(L10n.tr("ui.9e32ecf735"), isOn: $applyPerformance)
                    .font(.body)
                if isBatch {
                    Text(L10n.tr("ui.b23b7f9eaf"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                if player.exports.exportProgress != nil {
                    if let status = player.exports.exportBatchStatus {
                        Text(status).font(.body)
                    }
                    ProgressView(value: player.exports.exportProgress)
                    Button(L10n.tr("ui.4d0b4688c7"), role: .cancel) { player.exports.cancelExport() }
                } else {
                    Button(isBatch ? L10n.tr("ui.668d4eca7f") : L10n.tr("ui.4efc359878")) {
                        startExport()
                    }
                    .disabled(targets.isEmpty)
                }
            } header: {
                Text(L10n.tr("ui.310ecfe988"))
            } footer: {
                Text(L10n.tr("ui.708410ac1f"))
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
        Section(L10n.tr("ui.0832444c23")) {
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
            .accessibilityLabel(L10n.tr("ui.0832444c23"))
            Text(L10n.tr("ui.b9ed5b39db"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .task(id: previewKey) { await refreshPreview() }

        Section(L10n.tr("ui.b13d33a528")) {
            HStack {
                Button(L10n.tr("ui.f5de98486d")) { chooseBackground() }
                if let url = video.backgroundImageURL {
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.tr("ui.7b15e5e8e7")) { video.backgroundImageURL = nil }
                } else {
                    Spacer()
                    Text(L10n.tr("ui.78f5634e25")).foregroundStyle(.secondary)
                }
            }
            if video.backgroundImageURL != nil {
                Picker(L10n.tr("ui.2bc1a46a13"), selection: $video.backgroundScaleMode) {
                    ForEach(VideoBackgroundScaleMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            HStack {
                Text(L10n.tr("ui.1ceb98fdfc"))
                Slider(value: $video.backgroundDimOpacity, in: 0...VideoExportSettings.maxDim)
                Text("\(Int((video.backgroundDimOpacity * 100).rounded()))%")
                    .monospacedDigit().frame(width: 44, alignment: .trailing)
            }
        }

        Section(L10n.tr("ui.bba8e68892")) {
            Toggle(L10n.tr("ui.007d8927c0"), isOn: $video.showTitle)
            if video.showTitle {
                TextField(L10n.tr("ui.bec815141b"), text: $video.customTitle)
                if isBatch {
                    Text(L10n.tr("ui.e799a21b16"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField(L10n.tr("ui.bc078d28c7"), text: $video.customSubtitle)
            }
            TextField(L10n.tr("ui.6f4c02bbee"), text: $video.customFooter)
        }

        Section(L10n.tr("ui.a33d9abbaa")) {
            Picker(L10n.tr("ui.8450f4168b"), selection: $video.resolution) {
                ForEach(VideoResolution.allCases) { Text($0.title).tag($0) }
            }
            Picker(L10n.tr("ui.7f6d71f218"), selection: $video.audioBitrateKbps) {
                ForEach(VideoExportSettings.audioBitrates, id: \.self) {
                    Text("\($0) kbps").tag($0)
                }
            }
            Picker(L10n.tr("ui.5cd6b1a732"), selection: $video.accentTheme) {
                ForEach(VideoAccentTheme.allCases) { Text($0.title).tag($0) }
            }
            Toggle(L10n.tr("ui.fdd7f56457"), isOn: $video.showStandardBadge)
            Toggle(L10n.tr("ui.4f71fe85b3"), isOn: $video.showSynthSource)
            Toggle(L10n.tr("ui.2cafdc3dac"), isOn: $video.showSpectrum)
            Toggle(L10n.tr("ui.6b15fd939f"), isOn: $video.showProgressBar)
            Text(L10n.tr("ui.32261fe0b3"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func chooseBackground() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = L10n.tr("ui.c0ac5af297")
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
            ?? VideoSongInfo(title: L10n.tr("ui.caeac8b0e5"), standardBadge: "GS", synthSource: L10n.tr("EngineMessage+Display.gmGS"))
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
            player.toasts.enqueue(L10n.tr("ui.17383f531f"))
            return
        }
        let q = quality.normalized(for: mediaFormat)
        if isBatch {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = L10n.tr("ui.47a8edc0e8")
            guard panel.runModal() == .OK, let dir = panel.url else { return }
            player.exports.exportMedia(
                targets: targets, to: dir, mediaFormat: mediaFormat, quality: q,
                rounds: rounds, fade: fade, limit: limit > 0 ? limit : nil,
                applyCurrentPerformance: applyPerformance, mix: mix, videoSettings: video)
        } else if let target = targets.first {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [mediaFormat.contentType]
            panel.nameFieldStringValue = mediaFormat.fileName(
                base: sanitizedExportBaseName(target.title))
            guard panel.runModal() == .OK, let url = panel.url else { return }
            player.exports.exportMedia(
                targets: [target], to: url, mediaFormat: mediaFormat, quality: q,
                rounds: rounds, fade: fade, limit: limit > 0 ? limit : nil,
                applyCurrentPerformance: applyPerformance, mix: mix, videoSettings: video)
        }
    }
}
