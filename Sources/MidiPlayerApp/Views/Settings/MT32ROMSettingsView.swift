// SPDX-License-Identifier: GPL-3.0-or-later
// MT-32 ROM settings (grouped Form; keeps E27 preview / drag / SHA1 / confirm).

import MidiEngineKit
import SwiftUI
import UniformTypeIdentifiers

struct MT32ROMSettingsView: View {
    @Environment(PlayerViewModel.self) private var player
    @State private var showingPreview = false
    @State private var dropping = false
    @State private var dropBatch = UUID()
    @State private var dropPending = 0
    @State private var dropURLs: [Int: URL] = [:]
    @State private var removal: ROMRemoval?
    var body: some View {
        Form {
            Section {
                LabeledContent("目前使用", value: activeName)
                Picker(
                    "偏好機型",
                    selection: Binding(
                        get: { player.settings.mt32MachineID ?? "auto" },
                        set: { value in
                            Task { await player.selectMT32Machine(value == "auto" ? nil : value) }
                        }
                    )
                ) {
                    Text("自動（CM-32L > MT-32 New > MT-32 Old）").tag("auto")
                    ForEach(player.romLibrary.inspection.complete, id: \.machineID) { set in
                        Text(set.controlDescription).tag(set.machineID)
                    }
                }
                LabeledContent("ROM 檔案") {
                    Button("匯入 ROM…") { choose() }
                }
            } header: {
                Text("狀態與機型")
            } footer: {
                Text("支援拖放匯入；請只使用您擁有版權的 ROM（BYOR），App 不提供 ROM。")
                    .font(.caption)
            }
            Section("已辨識的完整機型") {
                ForEach(player.romLibrary.inspection.complete, id: \.machineID) { set in
                    ROMSetRow(set: set, active: player.activeROMReport) {
                        removal = ROMRemoval(
                            machineID: set.machineID, hashes: [set.controlSHA1, set.pcmSHA1])
                    }
                }
            }
            if !player.romLibrary.inspection.incomplete.isEmpty {
                Section("不完整（待補齊）") {
                    ForEach(player.romLibrary.inspection.incomplete, id: \.machineID) { set in
                        HStack {
                            Text(
                                "\(set.machineID)：缺 \(set.missing == .pcm ? "PCM" : "Control") ROM"
                            ).font(.caption)
                            Spacer()
                            Button("移除") {
                                let hashes = player.romLibrary.inspection.identifiedFiles.filter {
                                    $0.matchedMachineIDs.contains(set.machineID)
                                }.map(\.sha1)
                                removal = ROMRemoval(machineID: set.machineID, hashes: hashes)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            let batch = UUID()
            dropBatch = batch
            dropPending = providers.count
            dropURLs = [:]
            for (index, provider) in providers.enumerated() {
                _ = provider.loadDataRepresentation(for: .fileURL) { data, _ in
                    let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    Task { @MainActor in
                        guard dropBatch == batch else { return }
                        if let url { dropURLs[index] = url }
                        dropPending -= 1
                        if dropPending == 0, !dropURLs.isEmpty {
                            await preview(dropURLs.sorted { $0.key < $1.key }.map(\.value))
                        }
                    }
                }
            }
            return true
        }
        .sheet(isPresented: $showingPreview, onDismiss: { player.romLibrary.discardPreview() }) {
            VStack(alignment: .leading, spacing: 12) {
                Text("匯入 ROM 預覽").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("可加入").font(.subheadline.bold())
                        ForEach(player.romLibrary.preview?.identifiedFiles ?? [], id: \.sourceURL) {
                            file in
                            Text("\(file.sourceURL.lastPathComponent) · \(file.sha1.prefix(8))")
                        }
                        Text("不完整（將保留待補齊）").font(.subheadline.bold())
                        ForEach(player.romLibrary.preview?.incomplete ?? [], id: \.machineID) {
                            set in
                            Text(
                                "\(set.machineID)：缺 \(set.missing == .pcm ? "PCM" : "Control") ROM")
                        }
                        Text("無法辨識（不匯入）").font(.subheadline.bold())
                        ForEach(player.romLibrary.preview?.unrecognized ?? [], id: \.self) { url in
                            Text(url.lastPathComponent)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("取消") { showingPreview = false }
                    Button("匯入") {
                        Task {
                            await commit()
                            showingPreview = false
                        }
                    }
                    .disabled(player.romLibrary.preview?.identifiedFiles.isEmpty != false)
                }
            }.padding().frame(width: 480, height: 380)
        }
        .alert(
            "移除 ROM？",
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            presenting: removal
        ) { request in
            Button("取消", role: .cancel) { removal = nil }
            Button("移除", role: .destructive) { Task { await remove(request) } }
        } message: { _ in
            Text("其他完整機型共用的 ROM 會保留；播放中的音源會維持到下次切換或載曲。")
        }
    }
    private var activeName: String {
        switch player.activeROMReport {
        case .notInUse: "未使用"
        case .fallbackMapping: "降級映射模式"
        case .active(let set): set.controlDescription
        }
    }
    private func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        if panel.runModal() == .OK { Task { await preview(panel.urls) } }
    }
    private func preview(_ urls: [URL]) async {
        await player.ensureROMLibraryReady()
        await player.romLibrary.inspectSelection(urls)
        if player.romLibrary.preview != nil { showingPreview = true }
    }
    private func commit() async {
        do {
            try await player.romLibrary.importPreview()
            await player.engine.setMT32ROM(
                directory: player.romLibrary.directory, machineID: player.settings.mt32MachineID)
            if player.isPlaying, !player.romLibrary.inspection.complete.isEmpty,
                case .fallbackMapping = player.activeROMReport,
                player.backendSelection == .automatic || player.backendSelection == .fixed(.mt32)
            {
                player.toasts.enqueue("已匯入 MT-32 ROM", action: .switchMT32)
            } else {
                player.toasts.enqueue("ROM 匯入完成")
            }
        } catch { player.toasts.enqueue("ROM 匯入失敗：\(error.localizedDescription)") }
    }
    private func remove(_ request: ROMRemoval) async {
        do {
            let files = player.romLibrary.inspection.identifiedFiles.filter {
                request.hashes.contains($0.sha1)
            }
            let otherSets = player.romLibrary.inspection.complete.filter {
                $0.machineID != request.machineID
            }
            for file in files {
                if otherSets.contains(where: {
                    $0.controlSHA1 == file.sha1 || $0.pcmSHA1 == file.sha1
                }) {
                    continue
                }
                let url = file.sourceURL
                guard
                    url.deletingLastPathComponent().standardizedFileURL
                        == player.romLibrary.directory.standardizedFileURL
                else { continue }
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
            }
            if player.settings.mt32MachineID == request.machineID {
                await player.selectMT32Machine(nil)
            }
            await player.romLibrary.refresh()
            player.toasts.enqueue("下次切換或載曲後生效")
        } catch { player.toasts.enqueue("移除失敗：\(error.localizedDescription)") }
        removal = nil
    }
}

private struct ROMRemoval {
    var machineID: String
    var hashes: [String]
}

private struct ROMSetRow: View {
    let set: MT32ROMSetInfo
    let active: MT32ROMActiveReport
    let remove: () -> Void
    @State private var showingDetails = false
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(set.controlDescription)
                Text("\(set.controlSHA1.prefix(8)) · \(set.pcmSHA1.prefix(8))")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color.secondary)
            }
            Spacer(minLength: 8)
            if case .active(let current) = active, current.machineID == set.machineID {
                Text("使用中").font(.caption).foregroundStyle(.secondary)
            }
            Button {
                showingDetails.toggle()
            } label: {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showingDetails) {
                VStack(alignment: .leading) {
                    Text(set.controlDescription)
                    Text("Control：\(set.controlSHA1)").textSelection(.enabled)
                    Text("PCM：\(set.pcmSHA1)").textSelection(.enabled)
                }.padding()
            }
            Button("移除", action: remove)
        }
    }
}
