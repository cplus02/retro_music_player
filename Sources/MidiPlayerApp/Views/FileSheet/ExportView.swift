// SPDX-License-Identifier: GPL-3.0-or-later
// Export sheet: single or batch WAV targets in a native grouped form.

import MidiAudio
import SwiftUI
import UniformTypeIdentifiers

struct ExportView: View {
    @Environment(PlayerViewModel.self) private var player
    @Environment(\.dismiss) private var dismiss
    var targets: [ExportTarget]
    var skipped: Int = 0
    @State private var format = 0
    @State private var rounds = 1
    @State private var fadeText = "0"
    @State private var limitText = "0"
    @State private var applyPerformance: Bool

    init(targets: [ExportTarget] = [], skipped: Int = 0) {
        self.targets = targets
        self.skipped = skipped
        _applyPerformance = State(initialValue: targets.count <= 1)
    }

    private var isBatch: Bool { targets.count > 1 }
    private var selectedFormat: WAVFormat {
        format == 0 ? .pcm16 : format == 1 ? .pcm24 : .float32
    }

    var body: some View {
        Form {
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
                    Text("批次匯出已選取的 \(targets.count) 首曲目")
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
                        ? (targets.first.map { "匯出「\($0.title)」" } ?? "匯出 WAV")
                        : "批次匯出"
                )
            }
            Section("設定") {
                Picker("位元深度", selection: $format) {
                    Text("16-bit PCM").tag(0)
                    Text("24-bit PCM").tag(1)
                    Text("Float32").tag(2)
                }
                Stepper("輪數：\(rounds)", value: $rounds, in: 1...99)
                HStack {
                    Text("淡出秒數")
                    Spacer()
                    TextField("秒", text: $fadeText).frame(width: 70).multilineTextAlignment(.trailing)
                }
                HStack {
                    Text("上限秒數（0 為不限）")
                    Spacer()
                    TextField("秒", text: $limitText).frame(width: 70).multilineTextAlignment(.trailing)
                }
                Toggle("套用目前演奏狀態（速度／移調／靜音獨奏）", isOn: $applyPerformance)
                    .font(.body)
                if isBatch {
                    Text("多首批次預設關閉，避免把單首靜音套到整批不同編制的曲子。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                if player.exportProgress != nil {
                    if let status = player.exportBatchStatus {
                        Text(status).font(.body)
                    }
                    ProgressView(value: player.exportProgress)
                    Button("取消", role: .cancel) { player.cancelExport() }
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
            Section {
                Button("關閉", role: .close) { dismiss() }
            }
        }
        .formStyle(.grouped)
    }

    private func startExport() {
        guard !targets.isEmpty else { return }
        guard let fade = Double(fadeText), fade.isFinite, fade >= 0,
              let limit = Double(limitText), limit.isFinite, limit >= 0 else {
            player.toasts.enqueue("請輸入有效的秒數")
            return
        }
        if isBatch {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "匯出到此資料夾"
            guard panel.runModal() == .OK, let dir = panel.url else { return }
            player.exportWAV(
                targets: targets, to: dir, format: selectedFormat,
                rounds: rounds, fade: fade, limit: limit > 0 ? limit : nil,
                applyCurrentPerformance: applyPerformance)
        } else if let target = targets.first {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.wav]
            panel.nameFieldStringValue = sanitizedExportBaseName(target.title) + ".wav"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            player.exportWAV(
                targets: [target], to: url, format: selectedFormat,
                rounds: rounds, fade: fade, limit: limit > 0 ? limit : nil,
                applyCurrentPerformance: applyPerformance)
        }
    }
}
