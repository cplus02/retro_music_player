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

private enum StageLayout {
    static let title: CGFloat = 76
    static let value: CGFloat = 64
    static let picker: CGFloat = 148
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
                "啟用音色與音場",
                isOn: Binding(
                    get: { stage.enabled },
                    set: { value in player.updateSoundStage { $0.enabled = value } })
            )
            .help("關閉就是原音：聲音完全不經過任何處理，你的設定都會保留")
            statusLine(stage.enabled ? "目前：已套用（可隨時關閉回到原音）" : "目前：原音（以下設定已保留，未套用）")
        }
    }

    // MARK: EQ

    private var eqSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            sectionTitle("音色")
            LabeledContent("預設") {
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
            gainRow("低音 125 Hz", value: simple.low) { v in
                player.updateSoundStage { $0.setSimpleEQ(low: v) }
            }
            gainRow("中音 1 kHz", value: simple.mid) { v in
                player.updateSoundStage { $0.setSimpleEQ(mid: v) }
            }
            gainRow("高音 8 kHz", value: simple.high) { v in
                player.updateSoundStage { $0.setSimpleEQ(high: v) }
            }
            DisclosureGroup("十段細調", isExpanded: $showTenBands) {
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
                "自動降低音量防止爆音",
                isOn: Binding(
                    get: { stage.eq.autoHeadroom },
                    set: { value in player.updateSoundStage { $0.eq.autoHeadroom = value } })
            )
            .help("加強某些頻率時，自動把整體音量稍微調低，避免聲音破掉")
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
            sectionTitle("音場")
            LabeledContent("空間") {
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
                title: "強度", valueText: "\(Int((stage.spaceAmount * 100).rounded())) %",
                value: Binding(
                    get: { Double(stage.spaceAmount) },
                    set: { v in player.updateSoundStage { $0.spaceAmount = Float(v) } }),
                range: 0...1, step: 0.01)
            LabeledContent("座位") {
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
                .frame(width: StageLayout.picker)
            }
            DisclosureGroup("自訂空間參數", isExpanded: $showCustomSpace) {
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
                title: "預延遲", valueText: "\(Int(c.preDelayMs.rounded())) ms",
                value: customBinding(\.preDelayMs), range: CustomSpace.preDelayRangeMs, step: 1)
            SliderRow(
                title: "殘響時間", valueText: String(format: "%.1f s", c.rt60),
                value: customBinding(\.rt60), range: CustomSpace.rt60Range, step: 0.1)
            SliderRow(
                title: "高頻衰減", valueText: "\(Int((c.hfRatio * 100).rounded())) %",
                value: customBinding(\.hfRatio), range: CustomSpace.hfRatioRange, step: 0.01)
            SliderRow(
                title: "早期反射", valueText: String(format: "%.0f dB", c.erLevelDB),
                value: customBinding(\.erLevelDB), range: CustomSpace.levelRangeDB, step: 1)
            SliderRow(
                title: "尾音音量", valueText: String(format: "%.0f dB", c.lateLevelDB),
                value: customBinding(\.lateLevelDB), range: CustomSpace.levelRangeDB, step: 1)
            SliderRow(
                title: "低頻濾除", valueText: Self.hz(c.wetHPFHz),
                value: customBinding(\.wetHPFHz), range: CustomSpace.wetHPFRange, step: 10)
            SliderRow(
                title: "高頻濾除", valueText: Self.hz(c.wetLPFHz),
                value: customBinding(\.wetLPFHz), range: CustomSpace.wetLPFRange, step: 250)
            SliderRow(
                title: "擴散度", valueText: "\(Int((c.diffusion * 100).rounded())) %",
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
            sectionTitle("曲內殘響")
            LabeledContent("處理方式") {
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
                .frame(width: StageLayout.picker)
            }
            .disabled(!player.songReverbAdjustable)
            SliderRow(
                title: "手動比例",
                valueText: "\(Int(((stage.songReverbScale ?? 1) * 100).rounded())) %",
                value: Binding(
                    get: { Double(stage.songReverbScale ?? 1) },
                    set: { v in player.updateSoundStage { $0.setSongReverbPercent(v * 100) } }),
                range: 0...1.5, step: 0.01
            )
            .disabled(!player.songReverbAdjustable || stage.songReverbMode != .manual)
            statusLine(
                player.songReverbAdjustable
                    ? "可降低樂曲本身的殘響，避免和音場疊成一團（只在啟用時生效）"
                    : "目前音源不支援曲內殘響調整")
        }
    }

    // MARK: Output

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space8) {
            sectionTitle("輸出")
            SliderRow(
                title: "立體寬度", valueText: "\(Int((stage.stereoWidth * 100).rounded())) %",
                value: Binding(
                    get: { Double(stage.stereoWidth) },
                    set: { v in player.updateSoundStage { $0.stereoWidth = Float(v) } }),
                range: 0...1.5, step: 0.01)
            Toggle(
                "音量補償（只用於即時播放）",
                isOn: Binding(
                    get: { stage.loudnessMatch },
                    set: { value in player.updateSoundStage { $0.loudnessMatch = value } })
            )
            .help("處理後的聲音若變大，就稍微調低，方便公平比較開關前後的差異。匯出檔案不套用")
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
                "啟用音色與音場",
                isOn: Binding(
                    get: { stage.enabled },
                    set: { value in player.updateSoundStage { $0.enabled = value } })
            )
            .help("關閉就是原音：聲音完全不經過任何處理，你的設定都會保留")
            Divider()
            LabeledContent("音色") {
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
            quickGain("低音", value: simple.low) { v in
                player.updateSoundStage { $0.setSimpleEQ(low: v) }
            }
            quickGain("中音", value: simple.mid) { v in
                player.updateSoundStage { $0.setSimpleEQ(mid: v) }
            }
            quickGain("高音", value: simple.high) { v in
                player.updateSoundStage { $0.setSimpleEQ(high: v) }
            }
            Divider()
            LabeledContent("空間") {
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
                title: "強度", valueText: "\(Int((stage.spaceAmount * 100).rounded())) %",
                value: Binding(
                    get: { Double(stage.spaceAmount) },
                    set: { v in player.updateSoundStage { $0.spaceAmount = Float(v) } }),
                range: 0...1, step: 0.01)
            Divider()
            Button("更多設定…") {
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
