// SPDX-License-Identifier: GPL-3.0-or-later
// FM engine choice and the in-house OPL3 knobs. Shown only when the
// sound-source row is OPL3. The knobs appear only for the in-house engine.

import MidiEngineKit
import SwiftUI
import UniformTypeIdentifiers

struct FMEngineSettings: View {
    @Environment(PlayerViewModel.self) private var player
    @State private var smart = 0.0
    @State private var smartTask: Task<Void, Never>?

    static func isVisible(_ player: PlayerViewModel) -> Bool {
        // Visible when the OPL3 menu row is the fixed selection (the row
        // is represented by ymf262 since WP3-1; isFMEngine no longer
        // identifies the row).
        if case .fixed(let id) = player.backendSelection {
            return id.descriptor.menuRowID == .ymf262
        }
        return false
    }

    var body: some View {
        Group {
            pickerBody
        }
        .onAppear { smart = player.settings.oplSmartClarity }
        .onChange(of: player.settings.oplSmartClarity) { _, value in
            if abs(smart - value) > 0.0001 { smart = value }
        }
        .onChange(of: smart) { _, value in
            smartTask?.cancel()
            smartTask = Task {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                await player.setOplSmart(value)
            }
        }
    }

    @ViewBuilder private var pickerBody: some View {
        Picker(
            L10n.tr("ui.55e0858735"),
            selection: Binding(
                get: { player.settings.fmEngine },
                set: { choice in Task { await player.setFMEngine(choice) } }
            )
        ) {
            Text(L10n.tr("ui.175f934bf5")).tag(FMEngineChoice.adlmidi)
            Text(L10n.tr("ui.ffd2b1e640")).tag(FMEngineChoice.opl3)
        }
        .disabled(player.backendChanging)
        if player.settings.fmEngine == .opl3 {
            LabeledContent(L10n.tr("ui.5b2b28ce92")) {
                HStack(spacing: DesignTokens.space8) {
                    Slider(value: $smart, in: 0...1)
                    Text(smart == 0 ? L10n.tr("ui.c56d81678d") : String(format: "%.2f", smart))
                        .monospacedDigit()
                        .frame(
                            minWidth: DesignTokens.space32 + DesignTokens.space8,
                            alignment: .trailing)
                }
            }
            .help(L10n.tr("ui.16c9bf2537"))
            Toggle(
                L10n.tr("ui.84414f29c9"),
                isOn: Binding(
                    get: { player.settings.oplHonkyTrim },
                    set: { on in Task { await player.setOplHonkyTrim(on) } }
                ))
            Toggle(
                L10n.tr("ui.558f11ec61"),
                isOn: Binding(
                    get: { player.settings.oplModTremoloTrim },
                    set: { on in Task { await player.setOplModTremoloTrim(on) } }
                ))
        }
        LabeledContent(L10n.tr("ui.oplBank.title")) {
            HStack(spacing: DesignTokens.space8) {
                Text(
                    player.settings.oplBankPath.map {
                        URL(fileURLWithPath: $0).lastPathComponent
                    } ?? L10n.tr("ui.oplBank.bundled"))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button(L10n.tr("ui.oplBank.choose")) { chooseBank() }
                if player.settings.oplBankPath != nil {
                    Button(L10n.tr("ui.oplBank.reset")) {
                        Task { await player.clearOplBank() }
                    }
                }
            }
        }
        .help(L10n.tr("ui.oplBank.help"))
        if let notice = player.fmFallbackNotice {
            Text(notice)
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
        }
    }

    private func chooseBank() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        if let woplType = UTType(filenameExtension: "wopl") {
            panel.allowedContentTypes = [woplType]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await player.setOplBank(url: url) }
    }
}
