// SPDX-License-Identifier: GPL-3.0-or-later
// ROM folder settings. MT-32 imports copies, MU-2000 also accepts validated in-place sets.

import MidiEngineKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MT32ROMSettingsView: View {
    @Environment(PlayerViewModel.self) private var player
    @State private var showingPreview = false
    @AppStorage("MT32LastImportFolder") private var mtSource = ""
    @State private var pendingSource = ""
    @State private var invalidMT = false
    @State private var importing = false
    @State private var scanningMT = false
    @State private var removal: ROMRemoval?
    @State private var checkingROM = false
    @State private var invalidROM = false
    @State private var partialMU = false
    @State private var source: ROMSource?
    @AppStorage("MU2000ROMDirectory") private var mu2000ROMDirectory = ""
    var body: some View {
        Form {
            RolandROMSection()
            Section {
                ROMFolderRow(
                    title: L10n.tr("rom.folder"),
                    path: mu2000ROMDirectory.isEmpty
                        ? "~/Library/Application Support/Retro Music Player/MU2000/rom"
                        : mu2000ROMDirectory,
                    tip: L10n.tr("rom.tip"), select: validateMU
                )
                .disabled(checkingROM)
                if checkingROM {
                    ProgressView().controlSize(.small)
                } else if partialMU {
                    Text(L10n.tr("rom.partial")).font(.caption)
                } else if invalidROM {
                    Label(L10n.tr("rom.invalid"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).font(.caption)
                }
                if !mu2000ROMDirectory.isEmpty {
                    Button(L10n.tr("rom.reset")) { mu2000ROMDirectory = ""; invalidROM = false; partialMU = false }
                        .disabled(checkingROM)
                }
            } header: {
                Text("MU-2000 ROM")
            } footer: {
                Text(L10n.tr("rom.required"))
            }
            Section {
                ROMFolderRow(
                    title: L10n.tr("rom.source"), path: mtSource,
                    tip: L10n.tr("rom.mtTip"), select: preview
                )
                .disabled(scanningMT)
                if scanningMT {
                    ProgressView().controlSize(.small)
                } else if invalidMT {
                    Label(L10n.tr("rom.mtEmpty"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).font(.caption)
                }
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
                        Text(set.machineID.hasPrefix("cm32ln_")
                            ? L10n.tr("rom.experimentalLA", set.controlDescription)
                            : set.controlDescription).tag(set.machineID)
                    }
                }
            } header: {
                Text("MT-32 ROM")
            } footer: {
                Text(L10n.tr("ui.41cdc17c67"))
                    .font(.caption)
            }
            if !player.romLibrary.inspection.complete.isEmpty {
                Section(L10n.tr("ui.1cea03d96c")) {
                    ForEach(player.romLibrary.inspection.complete, id: \.machineID) { set in
                        ROMSetRow(set: set, active: player.activeROMReport) {
                            removal = ROMRemoval(
                                machineID: set.machineID,
                                hashes: player.romLibrary.inspection.identifiedFiles.filter {
                                    $0.matchedMachineIDs.contains(set.machineID)
                                }.map(\.sha1))
                        }
                    }
                }
            }
            if !player.romLibrary.inspection.incomplete.isEmpty {
                Section(L10n.tr("ui.d03e36e37c")) {
                    ForEach(player.romLibrary.inspection.incomplete, id: \.machineID) { set in
                        HStack {
                            Text(
                                L10n.tr("ui.bf00c5700a", "\(set.machineID)", "\(set.missing == .pcm ? "PCM" : set.missing.rawValue.capitalized)")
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
        .sheet(isPresented: $showingPreview, onDismiss: { player.romLibrary.discardPreview(); source = nil }) {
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
                                L10n.tr("ui.bf00c5700a", "\(set.machineID)", "\(set.missing == .pcm ? "PCM" : set.missing.rawValue.capitalized)"))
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
                        .keyboardShortcut(.cancelAction).disabled(importing)
                    Button(L10n.tr("ui.11e6267c28")) {
                        importing = true
                        Task {
                            await commit()
                            importing = false
                            showingPreview = false
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(importing || player.romLibrary.preview?.identifiedFiles.isEmpty != false)
                }
            }.padding().frame(width: 480, height: 380).interactiveDismissDisabled(importing)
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
    private func preview(_ folder: URL) async {
        guard !scanningMT else { return }
        scanningMT = true
        defer { scanningMT = false }
        invalidMT = false
        await player.ensureROMLibraryReady()
        guard let scan = await Task.detached(priority: .userInitiated, operation: {
            try? ROMSource(folder, mu: false)
        }).value else { invalidMT = true; return }
        await player.romLibrary.inspectSelection(scan.files)
        guard let result = player.romLibrary.preview else { return }
        guard !result.identifiedFiles.isEmpty else {
            player.romLibrary.discardPreview()
            invalidMT = true
            return
        }
        source = scan
        pendingSource = folder.path
        showingPreview = true
    }

    private func commit() async {
        guard player.romLibrary.preview?.identifiedFiles.isEmpty == false else { return }
        do {
            try await player.romLibrary.importPreview()
            mtSource = pendingSource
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
                    file.matchedMachineIDs.contains($0.machineID)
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

    private func validateMU(_ folder: URL) async {
        guard !checkingROM else { return }
        checkingROM = true
        defer { checkingROM = false }
        invalidROM = false
        partialMU = false
        let root = AppPaths.applicationSupportDirectory.appendingPathComponent("Retro Music Player/MU2000/Imported")
        do {
            if let result = try await player.resolveMU2000ROM(at: folder, into: root) {
                mu2000ROMDirectory = result.path
            } else { partialMU = true }
        } catch { invalidROM = true }
    }
}

private struct RolandROMSection: View {
    @AppStorage("RolandROMDirectory") private var path = ""
    @AppStorage("RolandROMModel") private var model = ""
    @State private var available: [String] = []
    @State private var checking = false
    @State private var invalid = false

    var body: some View {
        Section {
            ROMFolderRow(title: L10n.tr("rom.folder"), path: path,
                tip: L10n.tr("rom.rolandTip")) { url in
                    await inspect(url, replacing: true)
                }
            if checking {
                ProgressView().controlSize(.small)
            } else if invalid {
                Label(L10n.tr("rom.rolandInvalid"), systemImage: "exclamationmark.triangle").font(.caption)
            }
            if !path.isEmpty {
                Picker(L10n.tr("ui.285afb528f"), selection: $model) {
                    Text(L10n.tr("rom.rolandAuto")).tag("")
                    ForEach(available.sorted(), id: \.self) { key in
                        Text(verbatim: RolandROM.name(key)).tag(key)
                    }
                    if !model.isEmpty && !available.contains(model) {
                        Text(verbatim: RolandROM.name(model)).tag(model)
                    }
                }
                if !checking && !model.isEmpty && !available.contains(model) {
                    Label(L10n.tr("rom.rolandMissing"), systemImage: "exclamationmark.triangle").font(.caption)
                }
                Button(L10n.tr("rom.reset")) { path = ""; model = ""; available = []; invalid = false }
            }
        } header: {
            Text("Roland Sound Canvas · GS/GM")
        } footer: {
            Text(L10n.tr("rom.rolandTip"))
        }
        .disabled(checking)
        .task { if !path.isEmpty { await inspect(URL(fileURLWithPath: path), replacing: false) } }
    }

    private func inspect(_ directory: URL, replacing: Bool) async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        let root = AppPaths.applicationSupportDirectory.appendingPathComponent("Retro Music Player/Roland/Imported")
        let (resolved, keys) = await Task.detached(priority: .userInitiated) {
            (try? ROMSource.resolveRoland(directory, into: root)) ?? (directory, [String]())
        }.value
        guard !Task.isCancelled else { return }
        invalid = keys.isEmpty
        if replacing && invalid { return }
        available = keys
        if replacing { path = resolved.path }
    }
}

private struct ROMFolderRow: View {
    let title: String
    let path: String
    let tip: String
    let select: @MainActor (URL) async -> Void
    @State private var showingHelp = false
    @State private var panelOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(title)
                Button { showingHelp.toggle() } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.plain).help(tip).accessibilityLabel(tip)
                    .popover(isPresented: $showingHelp) { Text(tip).frame(width: 280).padding() }
            }
            HStack(spacing: 12) {
                Label(path.isEmpty ? L10n.tr("rom.none") : (path as NSString).abbreviatingWithTildeInPath,
                      systemImage: ROMSource.extensions.contains((path as NSString).pathExtension.lowercased()) ? "doc.zipper" : "folder")
                    .foregroundStyle(.secondary).font(.callout)
                    .lineLimit(1).truncationMode(.middle)
                    .help(path.isEmpty ? tip : (path as NSString).expandingTildeInPath)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(L10n.tr("rom.choose")) {
                    guard !panelOpen, let window = NSApp.keyWindow else { return }
                    panelOpen = true
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = true
                    panel.allowedContentTypes = [.folder, .zip] + [UTType(filenameExtension: "7z")].compactMap { $0 }
                    panel.allowsMultipleSelection = false
                    panel.canCreateDirectories = false
                    panel.prompt = L10n.tr("rom.select")
                    panel.message = tip
                    panel.beginSheetModal(for: window) { result in
                        panelOpen = false
                        guard result == .OK, let url = panel.url else { return }
                        Task { await select(url) }
                    }
                }
                .disabled(panelOpen)
                .fixedSize()
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard !panelOpen, urls.count == 1, let url = urls.first, url.isFileURL,
                (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                    || ROMSource.extensions.contains(url.pathExtension.lowercased())
            else { return false }
            Task { await select(url) }
            return true
        }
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
