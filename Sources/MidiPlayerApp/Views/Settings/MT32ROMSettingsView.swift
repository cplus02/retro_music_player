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
                LabeledContent(L10n.tr("ui.e078e5ac13"), value: activeName)
                Picker(
                    L10n.tr("ui.285afb528f"),
                    selection: Binding(
                        get: { player.settings.mt32MachineID ?? "auto" },
                        set: { value in
                            Task { await player.selectMT32Machine(value == "auto" ? nil : value) }
                        }
                    )
                ) {
                    Text(L10n.tr("ui.8b9680ce5f")).tag("auto")
                    ForEach(player.romLibrary.inspection.complete, id: \.machineID) { set in
                        Text(set.controlDescription).tag(set.machineID)
                    }
                }
                LabeledContent(L10n.tr("ui.b6ac33575a")) {
                    Button(L10n.tr("ui.35b48611cf")) { choose() }
                }
            } header: {
                Text(L10n.tr("ui.232674dc82"))
            } footer: {
                Text(L10n.tr("ui.41cdc17c67"))
                    .font(.caption)
            }
            Section(L10n.tr("ui.1cea03d96c")) {
                ForEach(player.romLibrary.inspection.complete, id: \.machineID) { set in
                    ROMSetRow(set: set, active: player.activeROMReport) {
                        removal = ROMRemoval(
                            machineID: set.machineID, hashes: [set.controlSHA1, set.pcmSHA1])
                    }
                }
            }
            if !player.romLibrary.inspection.incomplete.isEmpty {
                Section(L10n.tr("ui.d03e36e37c")) {
                    ForEach(player.romLibrary.inspection.incomplete, id: \.machineID) { set in
                        HStack {
                            Text(
                                L10n.tr("ui.bf00c5700a", "\(set.machineID)", "\(set.missing == .pcm ? "PCM" : "Control")")
                            ).font(.caption)
                            Spacer()
                            Button(L10n.tr("copy.remove")) {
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
                Text(L10n.tr("ui.e538eb8b61")).font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.tr("ui.ce6b3ac150")).font(.subheadline.bold())
                        ForEach(player.romLibrary.preview?.identifiedFiles ?? [], id: \.sourceURL) {
                            file in
                            Text("\(file.sourceURL.lastPathComponent) · \(file.sha1.prefix(8))")
                        }
                        Text(L10n.tr("ui.2f19fb66b8")).font(.subheadline.bold())
                        ForEach(player.romLibrary.preview?.incomplete ?? [], id: \.machineID) {
                            set in
                            Text(
                                L10n.tr("ui.bf00c5700a", "\(set.machineID)", "\(set.missing == .pcm ? "PCM" : "Control")"))
                        }
                        Text(L10n.tr("ui.7c86341832")).font(.subheadline.bold())
                        ForEach(player.romLibrary.preview?.unrecognized ?? [], id: \.self) { url in
                            Text(url.lastPathComponent)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button(L10n.tr("ui.4d0b4688c7")) { showingPreview = false }
                    Button(L10n.tr("ui.11e6267c28")) {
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
            L10n.tr("ui.023a0aee14"),
            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
            presenting: removal
        ) { request in
            Button(L10n.tr("ui.4d0b4688c7"), role: .cancel) { removal = nil }
            Button(L10n.tr("copy.remove"), role: .destructive) { Task { await remove(request) } }
        } message: { _ in
            Text(L10n.tr("ui.b7183962a7"))
        }
    }
    private var activeName: String {
        switch player.activeROMReport {
        case .notInUse: L10n.tr("MT32ROMSettingsView.notInUse")
        case .fallbackMapping: L10n.tr("copy.degradedMode")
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
            await player.saveMT32ROMSettings()
            if player.transport.isPlaying, !player.romLibrary.inspection.complete.isEmpty,
                case .fallbackMapping = player.activeROMReport,
                player.backendSelection == .automatic || player.backendSelection == .fixed(.mt32)
            {
                player.toasts.enqueue(L10n.tr("ui.326778880b"), action: .switchMT32)
            } else {
                player.toasts.enqueue(L10n.tr("ui.f42f66cb4e"))
            }
        } catch { player.toasts.enqueue(L10n.tr("ui.c80b3d0b82", "\(error.localizedDescription)")) }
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
            player.toasts.enqueue(L10n.tr("ui.c9f0401083"))
        } catch { player.toasts.enqueue(L10n.tr("ui.1c131a2cb3", "\(error.localizedDescription)")) }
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
                Text(L10n.tr("ui.e6aa2cbd7b")).font(.caption).foregroundStyle(.secondary)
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
                    Text(L10n.tr("format.label", "Control", set.controlSHA1)).textSelection(.enabled)
                    Text(L10n.tr("format.label", "PCM", set.pcmSHA1)).textSelection(.enabled)
                }.padding()
            }
            Button(L10n.tr("copy.remove"), action: remove)
        }
    }
}
