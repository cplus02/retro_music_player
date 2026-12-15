// SPDX-License-Identifier: GPL-3.0-or-later
// FM engine choice and the in-house OPL3 knobs. Shown only when the
// sound-source row is OPL3. The knobs appear only for the in-house engine.

import MidiEngineKit
import SwiftUI

struct FMEngineSettings: View {
    @Environment(PlayerViewModel.self) private var player
    @State private var smart = 0.0
    @State private var smartTask: Task<Void, Never>?

    static func isVisible(_ player: PlayerViewModel) -> Bool {
        switch player.backendSelection {
        case .fixed(.adlmidi), .fixed(.opl3): true
        case .automatic, .fixed: false
        }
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
            "FM 引擎",
            selection: Binding(
                get: { player.settings.fmEngine },
                set: { choice in Task { await player.setFMEngine(choice) } }
            )
        ) {
            Text("libADLMIDI（預設）").tag(FMEngineChoice.adlmidi)
            Text("自製 OPL3").tag(FMEngineChoice.opl3)
        }
        .disabled(player.backendChanging)
        if player.settings.fmEngine == .opl3 {
            LabeledContent("智慧旋鈕") {
                HStack(spacing: DesignTokens.space8) {
                    Slider(value: $smart, in: 0...1)
                    Text(smart == 0 ? "關" : String(format: "%.2f", smart))
                        .monospacedDigit()
                        .frame(
                            minWidth: DesignTokens.space32 + DesignTokens.space8,
                            alignment: .trailing)
                }
            }
            .help("0 是晶片原來的算法。開大之後，只有偵測到會嗚的聲音才平滑收掉。播放中約 30 毫秒滑過去。")
            Toggle(
                "酒吧鋼琴調制 ×0.75",
                isOn: Binding(
                    get: { player.settings.oplHonkyTrim },
                    set: { on in Task { await player.setOplHonkyTrim(on) } }
                ))
            Toggle(
                "調制器震音留一半",
                isOn: Binding(
                    get: { player.settings.oplModTremoloTrim },
                    set: { on in Task { await player.setOplModTremoloTrim(on) } }
                ))
        }
        if let notice = player.fmFallbackNotice {
            Text(notice)
                .font(DesignTokens.auxFont)
                .foregroundStyle(Color.secondary)
        }
    }
}
