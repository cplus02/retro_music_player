// SPDX-License-Identifier: GPL-3.0-or-later
// Native macOS Settings (TabView + grouped Forms, Apple HIG).
// Use the system tab bar and form layout.

import MidiEngineCore
import MidiEngineKit
import SwiftUI

public struct SafariSettingsView: View {
    public init() {}

    public var body: some View {
        TabView {
            Tab("一般", systemImage: "gearshape") {
                GeneralSettingsPage()
            }
            Tab("音源", systemImage: "cable.connector") {
                SourceSettingsPage()
            }
            Tab("音色與音場", systemImage: "slider.horizontal.3") {
                Form {
                    Section {
                        SoundStageSettingsView()
                    }
                }
                .formStyle(.grouped)
            }
            Tab("音色庫", systemImage: "music.note") {
                SoundFontStackView()
            }
            Tab("MT-32 ROM", systemImage: "cpu") {
                MT32ROMSettingsView()
            }
            Tab("外觀", systemImage: "paintbrush") {
                AppearanceSettingsPage()
            }
        }
        .frame(width: 560, height: 520)
    }
}

// MARK: - 一般

private struct GeneralSettingsPage: View {
    @Environment(PlayerViewModel.self) private var player
    @State private var gain = 0.0
    @State private var gainTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                LabeledContent("主音量") {
                    HStack(spacing: DesignTokens.space8) {
                        Slider(value: $gain, in: -60...6)
                        Text("\(Int(gain)) dB")
                            .monospacedDigit()
                            .frame(minWidth: 56, alignment: .trailing)
                    }
                }
                Toggle("略過曲首空白", isOn: Binding(
                    get: { player.settings.trimLeadingSilence },
                    set: { player.settings.trimLeadingSilence = $0 }
                ))
            } header: {
                Text("播放")
            } footer: {
                Text("開啟後會略過曲子開頭的空白，按下播放立刻出聲。")
                    .font(.caption)
            }
            Section("文字與總譜") {
                Picker("預設文字編碼", selection: Binding(
                    get: { player.settings.encodingRegion },
                    set: { player.settings.encodingRegion = $0 }
                )) {
                    Text("自動偵測").tag("auto")
                    Text("UTF-8").tag("UTF-8")
                    Text("Big5").tag("Big5")
                    Text("Shift-JIS").tag("Shift-JIS")
                    Text("GB18030").tag("GB18030")
                }
                Toggle("總譜顯示空聲部", isOn: Binding(
                    get: { player.settings.showEmptyChannels },
                    set: { player.settings.showEmptyChannels = $0 }
                ))
            }
        }
        .formStyle(.grouped)
        .onAppear { gain = player.settings.masterGainDB }
        .onChange(of: gain) { _, value in
            gainTask?.cancel()
            gainTask = Task {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                await player.setMasterGain(value)
            }
        }
    }
}

// MARK: - 音源

private struct SourceSettingsPage: View {
    @Environment(PlayerViewModel.self) private var player

    var body: some View {
        Form {
            Section {
                Picker("預設音源", selection: Binding(
                    get: {
                        switch player.backendSelection {
                        case .automatic: "auto"
                        case .fixed(let id): id.rawValue
                        }
                    },
                    set: { raw in
                        let selection: BackendSelection =
                            raw == "auto" ? .automatic : .fixed(BackendID(rawValue: raw) ?? .fluidsynth)
                        Task { await player.setBackend(selection) }
                    }
                )) {
                    Text("自動").tag("auto")
                    Text("FluidSynth").tag(BackendID.fluidsynth.rawValue)
                    Text("OPL3").tag(BackendID.adlmidi.rawValue)
                    Text(mt32Title).tag(BackendID.mt32.rawValue)
                    Text("AU（DLS 備援）").tag(BackendID.audiounit.rawValue)
                }
                .disabled(player.backendChanging)
                Picker("MIDI 標準", selection: Binding(
                    get: { player.standardOverride?.rawValue ?? "auto" },
                    set: { raw in Task { await player.setStandardOverride(MIDIStandard(rawValue: raw)) } }
                )) {
                    Text("自動偵測").tag("auto")
                    ForEach(MIDIStandard.allCases, id: \.rawValue) { standard in
                        Text(displayName(for: standard)).tag(standard.rawValue)
                    }
                }
            } header: {
                Text("合成引擎")
            } footer: {
                Text("鎖定 MIDI 標準後，所有曲子都用這個標準判讀音色。")
                    .font(.caption)
            }
            Section("引擎固定參數") {
                LabeledContent("取樣率", value: "48 kHz")
                LabeledContent("Polyphony", value: "512")
                LabeledContent("輸出裝置", value: "系統預設")
                LabeledContent("Port 策略", value: "折疊")
            }
        }
        .formStyle(.grouped)
    }

    private var mt32Title: String {
        if case .active(let set) = player.activeROMReport { return "MT-32 · \(set.controlDescription)" }
        if let first = player.romLibrary.inspection.complete.first { return "MT-32 · \(first.controlDescription)" }
        return "MT-32 · 降級映射模式（無 ROM）"
    }
}

// MARK: - 外觀

private struct AppearanceSettingsPage: View {
    @Environment(PlayerViewModel.self) private var player

    var body: some View {
        Form {
            Section("顯示") {
                Picker("點陣 LCD 顏色", selection: Binding(
                    get: { player.settings.lcdTintRaw },
                    set: { player.settings.lcdTintRaw = $0 }
                )) {
                    Text("綠色").tag(DesignTokens.LCDTint.green.rawValue)
                    Text("琥珀色").tag(DesignTokens.LCDTint.amber.rawValue)
                }
            }
        }
        .formStyle(.grouped)
    }
}
