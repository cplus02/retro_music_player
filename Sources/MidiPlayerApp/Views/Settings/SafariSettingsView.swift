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
            Tab("OPL3", systemImage: "waveform") {
                OPL3SettingsPage()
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
                Toggle(
                    "略過曲首空白",
                    isOn: Binding(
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
                Picker(
                    "預設文字編碼",
                    selection: Binding(
                        get: { player.settings.encodingRegion },
                        set: { player.settings.encodingRegion = $0 }
                    )
                ) {
                    Text("自動偵測").tag("auto")
                    Text("UTF-8").tag("UTF-8")
                    Text("Big5").tag("Big5")
                    Text("Shift-JIS").tag("Shift-JIS")
                    Text("GB18030").tag("GB18030")
                }
                Toggle(
                    "總譜顯示空聲部",
                    isOn: Binding(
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
                Picker("預設音源", selection: BackendChoices.binding(player)) {
                    BackendChoices.options(player)
                }
                .disabled(player.backendChanging)
                Picker(
                    "MIDI 標準",
                    selection: Binding(
                        get: { player.standardOverride?.rawValue ?? "auto" },
                        set: { raw in
                            Task { await player.setStandardOverride(MIDIStandard(rawValue: raw)) }
                        }
                    )
                ) {
                    Text("自動偵測").tag("auto")
                    ForEach(MIDIStandard.allCases, id: \.rawValue) { standard in
                        Text(displayName(for: standard)).tag(standard.rawValue)
                    }
                }
                if let songStandard = player.songStandardOverride {
                    LabeledContent("此曲") {
                        Text("已指定 \(displayName(for: songStandard))")
                            .foregroundStyle(DesignTokens.accentAmber)
                    }
                    .help("單曲指定優先於全域標準；可在播放面板的「音源」選單恢復自動")
                }
                Toggle(
                    "音源與曲目格式不符時提醒",
                    isOn: Binding(
                        get: { player.settings.backendMismatchHintEnabled },
                        set: { player.settings.backendMismatchHintEnabled = $0 }
                    )
                )
                .help("例如固定用 OPL3 卻播 MT-32 曲時提醒切換；按過「不再提醒」後在這裡重新開啟")
            } header: {
                Text("合成引擎")
            } footer: {
                Text("鎖定 MIDI 標準後，所有曲子都用這個標準判讀音色。FM 引擎的選擇與微調在「OPL3」分頁。")
                    .font(.caption)
            }
            if FMEngineSettings.isVisible(player) {
                LabeledContent(
                    "FM 引擎", value: player.settings.fmEngine == .opl3 ? "自製 OPL3" : "libADLMIDI")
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
}

// MARK: - OPL3

private struct OPL3SettingsPage: View {
    @Environment(PlayerViewModel.self) private var player

    var body: some View {
        Form {
            Section {
                FMEngineSettings()
            } header: {
                Text("FM 引擎")
            } footer: {
                Text("音源選「OPL3」時才會用到這裡的設定。預設是 libADLMIDI；選了自製 OPL3 才會出現旋鈕與微調，播放中可以改。")
                    .font(.caption)
            }
            Section("目前音源") {
                LabeledContent("預設音源", value: currentSourceName)
                if !FMEngineSettings.isVisible(player) {
                    Text("這個音源不會用到 FM 引擎。到「音源」分頁把預設音源改成 OPL3，這裡的設定才會生效。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var currentSourceName: String {
        switch player.backendSelection {
        case .automatic: "自動"
        case .fixed(let id): displayName(for: id == .opl3 ? .adlmidi : id)
        }
    }
}

// MARK: - 外觀

private struct AppearanceSettingsPage: View {
    @Environment(PlayerViewModel.self) private var player

    var body: some View {
        Form {
            Section("顯示") {
                Picker(
                    "點陣 LCD 顏色",
                    selection: Binding(
                        get: { player.settings.lcdTintRaw },
                        set: { player.settings.lcdTintRaw = $0 }
                    )
                ) {
                    Text("綠色").tag(DesignTokens.LCDTint.green.rawValue)
                    Text("琥珀色").tag(DesignTokens.LCDTint.amber.rawValue)
                }
            }
        }
        .formStyle(.grouped)
    }
}
