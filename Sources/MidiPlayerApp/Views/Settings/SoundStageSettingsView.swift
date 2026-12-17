// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06c: 「音色與音場」 inspector section (EQ + space + in-song reverb).
//
// Layout rules (AGENTS.md): every row has a fixed-width title slot on the left
// and a fixed-width, monospaced-digit value slot on the right; pickers have a
// fixed width; rows that only apply to some choices stay in place (disabled)
// instead of appearing and disappearing; the status lines are one fixed line
// whose text changes but not its height. Nothing moves when a value or a
// preset changes.

import MidiAudio
import MidiEngineKit
import SwiftUI

enum StageLayout {
    // 標題欄與分段按鈕要容得下英文、日文的長標籤（Midrange 1 kHz、
    // Front Row / Middle Row / Back Row、No Adjustment / Auto / Manual）。
    static let title: CGFloat = 120
    static let value: CGFloat = 64
    static let picker: CGFloat = 148
    static let segmented: CGFloat = 288
    static let statusHeight: CGFloat = 16
}

public struct SoundStageSettingsView: View {
    @Environment(PlayerViewModel.self) private var player
    @State private var showTenBands = false
    @State private var showCustomSpace = false

    public init() {}

    private var stage: SoundStageSettings { player.soundStage }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space12) {
            masterSwitch
            eqSection
            spaceSection
            songReverbSection
            outputSection
        }
    }

    // MARK: Master switch

    private var masterSwitch: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space4) {
            Toggle(
                L10n.tr("ui.d94f6bb50f"),
                isOn: Binding(
                    get: { stage.enabled },
                    set: { value in player.updateSoundStage { $0.enabled = value } })
            )
            .help(L10n.tr("ui.ec977a3af4"))
            statusLine(stage.enabled ? L10n.tr("ui.537fd23702") : L10n.tr("ui.afbefb43e2"))
        }
    }

    // MARK: EQ

    private var eqSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            sectionTitle(L10n.tr("ui.c4301894a2"))
            LabeledContent(L10n.tr("ui.f7f7807b99")) {
                Picker(
                    "",
                    selection: Binding(
                        get: { stage.eq.preset },
                        set: { value in player.updateSoundStage { $0.selectEQPreset(value) } })
                ) {
                    ForEach(EQPreset.allCases, id: \.self) {
                        Text(SoundStageVocab.name(of: $0)).tag($0)
                    }
                }
                .labelsHidden()
                .frame(width: StageLayout.picker)
            }
            let simple = stage.simpleEQ
            gainRow(L10n.tr("ui.fdb8d0f772"), value: simple.low) { v in
                player.updateSoundStage { $0.setSimpleEQ(low: v) }
            }
            gainRow(L10n.tr("ui.1ab2d78962"), value: simple.mid) { v in
                player.updateSoundStage { $0.setSimpleEQ(mid: v) }
            }
            gainRow(L10n.tr("ui.b40aee5bbb"), value: simple.high) { v in
                player.updateSoundStage { $0.setSimpleEQ(high: v) }
            }
            DisclosureGroup(L10n.tr("ui.cb0ec56a62"), isExpanded: $showTenBands) {
                VStack(alignment: .leading, spacing: DesignTokens.space4) {
                    ForEach(0..<EQ10Layout.bandCount, id: \.self) { band in
                        gainRow(
                            SoundStageVocab.bandTitles[band], value: stage.eq.validatedGains[band]
                        ) { v in player.updateSoundStage { $0.setBand(band, gainDB: v) } }
                    }
                }
                .padding(.top, DesignTokens.space4)
            }
            Toggle(
                L10n.tr("ui.73d8162e83"),
                isOn: Binding(
                    get: { stage.eq.autoHeadroom },
                    set: { value in player.updateSoundStage { $0.eq.autoHeadroom = value } })
            )
            .help(L10n.tr("ui.c732a5ded5"))
        }
    }

    private func gainRow(_ title: String, value: Float, set: @escaping (Float) -> Void) -> some View
    {
        SliderRow(
            title: title, valueText: String(format: "%+.1f dB", value),
            value: Binding(get: { Double(value) }, set: { set(Float($0)) }),
            range: -12...12, step: 0.5)
    }

    // MARK: Space

    private var spaceSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            sectionTitle(L10n.tr("ui.4fafb45351"))
            LabeledContent(L10n.tr("ui.aa1c5add6e")) {
                Picker(
                    "",
                    selection: Binding(
                        get: { stage.currentSpace },
                        set: { value in player.updateSoundStage { $0.selectSpace(value) } })
                ) {
                    ForEach(SpaceChoice.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: StageLayout.picker)
            }
            SliderRow(
                title: L10n.tr("ui.0d542bef34"), valueText: "\(Int((stage.spaceAmount * 100).rounded())) %",
                value: Binding(
                    get: { Double(stage.spaceAmount) },
                    set: { v in player.updateSoundStage { $0.spaceAmount = Float(v) } }),
                range: 0...1, step: 0.01)
            LabeledContent(L10n.tr("ui.d3b8067d92")) {
                Picker(
                    "",
                    selection: Binding(
                        get: { stage.seat },
                        set: { value in player.updateSoundStage { $0.seat = value } })
                ) {
                    ForEach(ListeningSeat.allCases, id: \.self) {
                        Text(SoundStageVocab.name(of: $0)).tag($0)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: StageLayout.segmented)
            }
            DisclosureGroup(L10n.tr("ui.ed3ac0a4ad"), isExpanded: $showCustomSpace) {
                customRows
                    .padding(.top, DesignTokens.space4)
            }
        }
    }

    /// Always present (disabled unless 「自訂」 is the chosen space) so that
    /// switching presets never adds or removes rows.
    private var customRows: some View {
        let c = stage.customSpace
        let editable = stage.currentSpace == .custom
        return VStack(alignment: .leading, spacing: DesignTokens.space4) {
            SliderRow(
                title: L10n.tr("ui.336f7a7044"), valueText: "\(Int(c.preDelayMs.rounded())) ms",
                value: customBinding(\.preDelayMs), range: CustomSpace.preDelayRangeMs, step: 1)
            SliderRow(
                title: L10n.tr("ui.dc03ab1275"), valueText: String(format: "%.1f s", c.rt60),
                value: customBinding(\.rt60), range: CustomSpace.rt60Range, step: 0.1)
            SliderRow(
                title: L10n.tr("ui.2d36cbbc54"), valueText: "\(Int((c.hfRatio * 100).rounded())) %",
                value: customBinding(\.hfRatio), range: CustomSpace.hfRatioRange, step: 0.01)
            SliderRow(
                title: L10n.tr("ui.6ed756c83e"), valueText: String(format: "%.0f dB", c.erLevelDB),
                value: customBinding(\.erLevelDB), range: CustomSpace.levelRangeDB, step: 1)
            SliderRow(
                title: L10n.tr("ui.f8a81bf62e"), valueText: String(format: "%.0f dB", c.lateLevelDB),
                value: customBinding(\.lateLevelDB), range: CustomSpace.levelRangeDB, step: 1)
            SliderRow(
                title: L10n.tr("ui.f4046df248"), valueText: Self.hz(c.wetHPFHz),
                value: customBinding(\.wetHPFHz), range: CustomSpace.wetHPFRange, step: 10)
            SliderRow(
                title: L10n.tr("ui.a87eb863f1"), valueText: Self.hz(c.wetLPFHz),
                value: customBinding(\.wetLPFHz), range: CustomSpace.wetLPFRange, step: 250)
            SliderRow(
                title: L10n.tr("ui.26b09c35b1"), valueText: "\(Int((c.diffusion * 100).rounded())) %",
                value: customBinding(\.diffusion), range: CustomSpace.diffusionRange, step: 0.01)
        }
        .disabled(!editable)
        .opacity(editable ? 1 : 0.5)
    }

    private func customBinding(_ key: WritableKeyPath<CustomSpace, Double>) -> Binding<Double> {
        Binding(
            get: { stage.customSpace[keyPath: key] },
            set: { v in player.updateSoundStage { $0.customSpace[keyPath: key] = v } })
    }

    private static func hz(_ value: Double) -> String {
        value >= 1000 ? String(format: "%.1f kHz", value / 1000) : "\(Int(value.rounded())) Hz"
    }

    // MARK: In-song reverb

    private var songReverbSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            sectionTitle(L10n.tr("ui.473c03b638"))
            LabeledContent(L10n.tr("ui.06d13bbce7")) {
                Picker(
                    "",
                    selection: Binding(
                        get: { stage.songReverbMode },
                        set: { value in player.updateSoundStage { $0.setSongReverbMode(value) } })
                ) {
                    ForEach(SongReverbMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: StageLayout.segmented)
            }
            .disabled(!player.songReverbAdjustable)
            SliderRow(
                title: L10n.tr("ui.78f699e7c9"),
                valueText: "\(Int(((stage.songReverbScale ?? 1) * 100).rounded())) %",
                value: Binding(
                    get: { Double(stage.songReverbScale ?? 1) },
                    set: { v in player.updateSoundStage { $0.setSongReverbPercent(v * 100) } }),
                range: 0...1.5, step: 0.01
            )
            .disabled(!player.songReverbAdjustable || stage.songReverbMode != .manual)
            statusLine(
                player.songReverbAdjustable
                    ? L10n.tr("ui.e6c6644763")
                    : L10n.tr("ui.15a60f9cfa"))
        }
    }

    // MARK: Output

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            sectionTitle(L10n.tr("ui.310ecfe988"))
            SliderRow(
                title: L10n.tr("ui.ebde8c3a05"), valueText: "\(Int((stage.stereoWidth * 100).rounded())) %",
                value: Binding(
                    get: { Double(stage.stereoWidth) },
                    set: { v in player.updateSoundStage { $0.stereoWidth = Float(v) } }),
                range: 0...1.5, step: 0.01)
            VStack(alignment: .leading, spacing: DesignTokens.space4) {
                Toggle(
                    L10n.tr("ui.efc43fb86b"),
                    isOn: Binding(
                        get: { stage.headphoneCrossfeed },
                        set: { value in player.updateSoundStage { $0.headphoneCrossfeed = value } })
                )
                // 說明文字固定顯示（不只放在提示框裡），並允許換行。
                Text(L10n.tr("ui.b7dea87a97"))
                    .font(DesignTokens.auxFont)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(
                L10n.tr("ui.bee968737c"),
                isOn: Binding(
                    get: { stage.loudnessMatch },
                    set: { value in player.updateSoundStage { $0.loudnessMatch = value } })
            )
            .help(L10n.tr("ui.8e1be862aa"))
        }
    }

    // MARK: Pieces

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(DesignTokens.auxFont.weight(.semibold))
            .foregroundStyle(Color.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    /// One fixed-height line; only its text changes.
    private func statusLine(_ text: String) -> some View {
        Text(text)
            .font(DesignTokens.auxFont)
            .foregroundStyle(Color.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, minHeight: StageLayout.statusHeight, alignment: .leading)
            .help(text)
    }
}

/// 主播放介面的「音場」快速面板：只放最常調的項目（開關、EQ 預設與低中高音、
/// 空間與強度）。進階項目（十段、自訂空間、曲內殘響、輸出）留在設定視窗。
/// 版面規則同設定頁：標題與數值固定寬度槽位，沒有會出現／消失的列。
public struct SoundStageQuickView: View {
    @Environment(PlayerViewModel.self) private var player
    @Environment(\.openSettings) private var openSettings

    public init() {}

    private var stage: SoundStageSettings { player.soundStage }

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            Toggle(
                L10n.tr("ui.d94f6bb50f"),
                isOn: Binding(
                    get: { stage.enabled },
                    set: { value in player.updateSoundStage { $0.enabled = value } })
            )
            .help(L10n.tr("ui.ec977a3af4"))
            Divider()
            LabeledContent(L10n.tr("ui.c4301894a2")) {
                Picker(
                    "",
                    selection: Binding(
                        get: { stage.eq.preset },
                        set: { value in player.updateSoundStage { $0.selectEQPreset(value) } })
                ) {
                    ForEach(EQPreset.allCases, id: \.self) {
                        Text(SoundStageVocab.name(of: $0)).tag($0)
                    }
                }
                .labelsHidden()
                .frame(width: StageLayout.picker)
            }
            let simple = stage.simpleEQ
            quickGain(L10n.tr("ui.06f926f003"), value: simple.low) { v in
                player.updateSoundStage { $0.setSimpleEQ(low: v) }
            }
            quickGain(L10n.tr("ui.97badeb615"), value: simple.mid) { v in
                player.updateSoundStage { $0.setSimpleEQ(mid: v) }
            }
            quickGain(L10n.tr("ui.b56fe6a255"), value: simple.high) { v in
                player.updateSoundStage { $0.setSimpleEQ(high: v) }
            }
            Divider()
            LabeledContent(L10n.tr("ui.aa1c5add6e")) {
                Picker(
                    "",
                    selection: Binding(
                        get: { stage.currentSpace },
                        set: { value in player.updateSoundStage { $0.selectSpace(value) } })
                ) {
                    ForEach(SpaceChoice.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(width: StageLayout.picker)
            }
            SliderRow(
                title: L10n.tr("ui.0d542bef34"), valueText: "\(Int((stage.spaceAmount * 100).rounded())) %",
                value: Binding(
                    get: { Double(stage.spaceAmount) },
                    set: { v in player.updateSoundStage { $0.spaceAmount = Float(v) } }),
                range: 0...1, step: 0.01)
            Divider()
            Button(L10n.tr("ui.5cf7a929cd")) {
                openSettings()
            }
            .buttonStyle(.link)
            .font(DesignTokens.auxFont)
        }
        .padding(DesignTokens.space12)
        .frame(
            width: StageLayout.title + StageLayout.picker + StageLayout.value + DesignTokens.space12
                * 2)
    }

    private func quickGain(_ title: String, value: Float, set: @escaping (Float) -> Void)
        -> some View
    {
        SliderRow(
            title: title, valueText: String(format: "%+.1f dB", value),
            value: Binding(get: { Double(value) }, set: { set(Float($0)) }),
            range: -12...12, step: 0.5)
    }
}

/// Title (fixed slot, left) · slider · value (fixed slot, monospaced digits).
private struct SliderRow: View {
    let title: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    var body: some View {
        HStack(spacing: DesignTokens.space8) {
            Text(title)
                .font(DesignTokens.auxFont)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: StageLayout.title, alignment: .leading)
            // 不用 Slider 的 step 參數：macOS 會因此在滑桿下畫刻度。
            // 改在綁定裡自行量化到 step，滑桿本身保持連續、無刻度。
            Slider(
                value: Binding(
                    get: { value },
                    set: { value = ($0 / step).rounded() * step }),
                in: range)
            Text(valueText)
                .font(DesignTokens.auxFont)
                .monospacedDigit()
                .lineLimit(1)
                .frame(width: StageLayout.value, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(valueText)
    }
}
