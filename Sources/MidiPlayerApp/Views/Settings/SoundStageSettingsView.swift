// SPDX-License-Identifier: GPL-3.0-or-later

import MidiAudio
import SwiftUI

enum StageLayout {
    static let title: CGFloat = 120
    static let value: CGFloat = 72
}

/// The surrounding Settings tab already provides a grouped Form.
public struct SoundStageSettingsView: View {
    @Environment(PlayerViewModel.self) private var player

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.space12) {
            SliderRow(
                title: L10n.tr("insp.row.reverbLevel"), value: binding(\.reverbMix), range: 0...1)
            SliderRow(
                title: L10n.tr("ui.ebde8c3a05"), value: binding(\.width), range: 0...2)
            Toggle(isOn: binding(\.crossfeed)) {
                Text(L10n.tr("ui.efc43fb86b"))
                Text(L10n.tr("ui.b7dea87a97"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.switch)

            Divider()
            DisclosureGroup(L10n.tr("ui.cb0ec56a62")) {
                VStack(spacing: DesignTokens.space4) {
                    ForEach(MixerSettings.bandTitles.indices, id: \.self) { band in
                        SliderRow(
                            title: MixerSettings.bandTitles[band], value: binding(\.eqDB[band]),
                            range: -12...12, isGain: true)
                    }
                }
                .padding(.top, DesignTokens.space4)
            }
            Button(L10n.tr("ui.oplBank.reset")) {
                player.updateMixerSettings { $0 = MixerSettings() }
            }
            .disabled(player.mixerSettings == MixerSettings())
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func binding<Value>(
        _ key: WritableKeyPath<MixerSettings, Value> & Sendable
    ) -> Binding<Value> {
        Binding(
            get: { player.mixerSettings[keyPath: key] },
            set: { value in player.updateMixerSettings { $0[keyPath: key] = value } })
    }
}

public struct SoundStageQuickView: View {
    public init() {}

    public var body: some View {
        SoundStageSettingsView()
            .padding(DesignTokens.space12)
            .frame(width: 400)
    }
}

private struct SliderRow: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    var isGain = false

    var body: some View {
        let valueText =
            isGain
            ? String(format: "%+.1f dB", locale: L10n.interfaceLocale, value)
            : value.formatted(.percent.precision(.fractionLength(0)).locale(L10n.interfaceLocale))
        HStack(spacing: DesignTokens.space8) {
            Text(title)
                .frame(width: StageLayout.title, alignment: .leading)
                .accessibilityHidden(true)
            // Snap to half dB or whole percentages without drawing hundreds of tick marks.
            Slider(
                value: Binding(
                    get: { value },
                    set: { input in
                        let scale: Float = isGain ? 2 : 100
                        value = (input * scale).rounded() / scale
                    }),
                in: range
            )
            .accessibilityLabel(title)
            .accessibilityValue(valueText)
            Text(valueText)
                .monospacedDigit()
                .frame(width: StageLayout.value, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }
}
