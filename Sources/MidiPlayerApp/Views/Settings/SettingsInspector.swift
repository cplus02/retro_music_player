// SPDX-License-Identifier: GPL-3.0-or-later
import MidiEngineCore
import SwiftUI

public struct SettingsInspector: View {
    @Environment(PlayerViewModel.self) private var player
    @State private var masterGain = 0.0
    @State private var gainTask: Task<Void, Never>?
    public init() {}
    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.blockGap) {
            HStack {
                Text(DesignTokens.Copy.settings).font(DesignTokens.songTitleFont)
                Spacer()
                TipIconButton(icon: "xmark", label: DesignTokens.Copy.closeSettings, tip: DesignTokens.Copy.closeSettings) { player.settingsPinned = false }
            }
            Divider()
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.space16) {
                    SettingsGroup("音源") {
                        BackendPicker()
                        Picker("標準", selection: Binding(get: { player.standardOverride?.rawValue ?? "auto" }, set: { raw in
                            Task { await player.setStandardOverride(MIDIStandard(rawValue: raw)) }
                        })) {
                            Text("自動偵測").tag("auto")
                            ForEach(MIDIStandard.allCases, id: \.rawValue) { standard in Text(displayName(for: standard)).tag(standard.rawValue) }
                        }
                        if let songStandard = player.songStandardOverride {
                            Text("此曲已指定 \(displayName(for: songStandard))，優先於全域標準")
                                .font(DesignTokens.auxFont)
                                .foregroundStyle(DesignTokens.accentAmber)
                        }
                        Toggle("音源與格式不符時提醒", isOn: Binding(
                            get: { player.settings.backendMismatchHintEnabled },
                            set: { player.settings.backendMismatchHintEnabled = $0 }
                        ))
                        .help("例如固定用 OPL3 卻播 MT-32 曲時提醒切換；按過「不再提醒」後在這裡重新開啟")
                    }
                    if FMEngineSettings.isVisible(player) {
                        SettingsGroup("FM 引擎") { FMEngineSettings() }
                    }
                    SettingsGroup("播放") {
                        LabeledContent("主音量") {
                            HStack(spacing: DesignTokens.space8) {
                                Slider(value: $masterGain, in: -60...6)
                                Text("\(Int(masterGain)) dB")
                                    .monospacedDigit()
                                    .frame(minWidth: DesignTokens.space32 + DesignTokens.space8, alignment: .trailing)
                            }
                        }
                        Toggle("曲首修剪", isOn: Binding(get: { player.settings.trimLeadingSilence }, set: { player.settings.trimLeadingSilence = $0 }))
                            .help("略過曲子開頭的空白，按下播放立刻出聲")
                    }
                    SettingsGroup("音色與音場") { SoundStageSettingsView() }.id("soundstage")
                    SettingsGroup(nil) { SoundFontStackView() }.id("soundfonts")
                    SettingsGroup(nil) { MT32ROMSettingsView() }.id("mt32")
                    SettingsGroup("顯示") {
                        LabeledContent("LCD 顏色") {
                            HStack(spacing: DesignTokens.space8) {
                                ForEach(DesignTokens.LCDTint.allCases, id: \.self) { tint in
                                    LCDTintSwatch(tint: tint, selected: player.lcdTint == tint) {
                                        player.settings.lcdTintRaw = tint.rawValue
                                    }
                                }
                            }
                        }
                        Toggle("顯示空頻道", isOn: Binding(get: { player.settings.showEmptyChannels }, set: { player.settings.showEmptyChannels = $0 }))
                    }
                    SettingsGroup(nil) {
                        DisclosureGroup("引擎固定參數") {
                            VStack(alignment: .leading, spacing: DesignTokens.space4) {
                                LabeledContent("取樣率", value: "48 kHz")
                                LabeledContent("Polyphony", value: "512")
                                LabeledContent("輸出裝置", value: "系統預設")
                                LabeledContent("Port 策略", value: "折疊")
                                LabeledContent("CoreMIDI 輸出", value: "Phase 2")
                                LabeledContent("LCD 型號", value: "尚未提供")
                            }
                            .font(DesignTokens.auxFont)
                            .foregroundStyle(Color.secondary)
                            .padding(.top, DesignTokens.space4)
                        }
                        .help("這些值目前由引擎固定，之後版本才能調整")
                    }
                }
            }
            .onAppear {
                if let target = player.settingsScrollTarget { proxy.scrollTo(target, anchor: .top) }
            }
            .onChange(of: player.settingsScrollTarget) { _, target in
                if let target { withAnimation { proxy.scrollTo(target, anchor: .top) } }
            }
            }
        }
        .padding(DesignTokens.panelInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassPanel(.l1)
        .onAppear {
            masterGain = player.settings.masterGainDB
            if let warning = player.romMigrationWarning {
                player.toasts.enqueue(warning)
                player.romMigrationWarning = nil
            }
        }
        .onChange(of: player.romMigrationWarning) { _, warning in
            if let warning {
                player.toasts.enqueue(warning)
                player.romMigrationWarning = nil
            }
        }
        .onChange(of: masterGain) { _, value in
            gainTask?.cancel()
            gainTask = Task {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                await player.setMasterGain(value)
            }
        }
    }
}

/// One settings group: optional quiet heading + a softly filled block.
private struct SettingsGroup<Content: View>: View {
    let title: String?
    let content: Content

    init(_ title: String?, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            if let title {
                Text(title)
                    .font(DesignTokens.bodyFont.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: DesignTokens.space8) { content }
                .padding(DesignTokens.space12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.radiusWidget)
                        .fill(Color.primary.opacity(DesignTokens.settingsGroupFillOpacity))
                )
        }
    }
}

/// LCD tint choice shown as a tiny piece of the LCD itself.
private struct LCDTintSwatch: View {
    let tint: DesignTokens.LCDTint
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("READY")
                .font(DesignTokens.lcdStatusFont.weight(.semibold))
                .tracking(1)
                .foregroundStyle(tint.color)
                .padding(.horizontal, DesignTokens.space8)
                .padding(.vertical, DesignTokens.space4)
                .glassPanel(.hardwareInset, cornerRadius: DesignTokens.space4 + 2)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.space4 + 2)
                        .strokeBorder(selected ? DesignTokens.accentAmber : Color.clear, lineWidth: 2)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tint == .green ? "綠色 LCD" : "琥珀色 LCD")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}
