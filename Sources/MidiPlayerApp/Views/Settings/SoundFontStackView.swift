// SPDX-License-Identifier: GPL-3.0-or-later
// SoundFont stack (grouped Form; keeps SoundFont hot-swap bookmark / hot-swap / drag / guard).

import MidiEngineKit
import SwiftUI
import UniformTypeIdentifiers

struct SoundFontStackView: View {
    @Environment(PlayerViewModel.self) private var player
    @State private var target = "default"
    @State private var dropTargeted = false
    @State private var dropBatch = UUID()
    @State private var dropPending = 0
    @State private var dropURLs: [Int: URL] = [:]
    private let standards: [(String, String)] = [
        ("gm1", "GM"), ("gm2", "GM2"), ("gs", "GS"), ("xg", "XG"), ("mt32", L10n.tr("ui.a3dee7b4a4")),
    ]
    private var isCustom: Bool { target == "default" || player.soundFontEditor.soundFontOverrides[target] != nil }
    private var entries: [SoundFontEntry] {
        target == "default"
            ? player.soundFontEditor.soundFontDefault : player.soundFontEditor.soundFontOverrides[target] ?? player.soundFontEditor.soundFontDefault
    }
    var body: some View {
        Form {
            Section(L10n.tr("ui.d979d23e57")) {
                Picker(L10n.tr("ui.b1ed97cb8b"), selection: $target) {
                    Text(L10n.tr("ui.1ddcd68fb4")).tag("default")
                    ForEach(standards, id: \.0) { key, name in Text(name).tag(key) }
                }
                HStack {
                    Button(L10n.tr("ui.b5f577c45a")) { chooseFiles() }
                    Button(L10n.tr("ui.97310c09f5")) {
                        let path = SettingsStore.bundledGUPath()
                        guard !path.isEmpty else {
                            player.toasts.enqueue(L10n.tr("ui.30ba33e3ca"))
                            return
                        }
                        var list = player.soundFontEditor.soundFontDefault
                        if let index = list.firstIndex(where: \.isBundled) {
                            list[index].isEnabled = true
                        } else {
                            list.append(
                                SoundFontEntry(url: URL(fileURLWithPath: path), isBundled: true))
                        }
                        player.soundFontEditor.editSoundFonts(
                            defaultStack: list, overrides: player.soundFontEditor.soundFontOverrides)
                    }
                    if target != "default" {
                        Button(isCustom ? L10n.tr("ui.4ce294a610") : L10n.tr("ui.3df24c065f")) {
                            var overrides = player.soundFontEditor.soundFontOverrides
                            overrides[target] = isCustom ? nil : player.soundFontEditor.soundFontDefault
                            player.soundFontEditor.editSoundFonts(
                                defaultStack: player.soundFontEditor.soundFontDefault, overrides: overrides)
                        }
                    }
                    Spacer(minLength: 0)
                    if player.soundFontEditor.soundFontApplying { ProgressView().controlSize(.small) }
                }
                if player.soundFontEditor.soundFontReport?.embeddedDLSOnTop == true {
                    Text(L10n.tr("ui.af94a7c977")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    row(entry, index: index)
                        .focusable()
                        .onMoveCommand { direction in
                            if direction == .up, index > 0 { move(index, by: -1) }
                            if direction == .down, index + 1 < entries.count { move(index, by: 1) }
                        }
                        .onDrag { NSItemProvider(object: entry.id.uuidString as NSString) }
                        .onDrop(of: [.plainText], isTargeted: nil) { providers in
                            guard let provider = providers.first else { return false }
                            _ = provider.loadObject(ofClass: NSString.self) { value, _ in
                                guard let value = value as? NSString,
                                    let id = UUID(uuidString: value as String)
                                else { return }
                                Task { @MainActor in
                                    var list = entries
                                    guard let from = list.firstIndex(where: { $0.id == id }),
                                        let to = list.firstIndex(where: { $0.id == entry.id }),
                                        from != to
                                    else { return }
                                    let item = list.remove(at: from)
                                    list.insert(item, at: to)
                                    apply(list)
                                }
                            }
                            return true
                        }
                }
                .disabled(!isCustom)
                if entries.isEmpty { Text(L10n.tr("ui.540b370d44")).foregroundStyle(.secondary) }
            } header: {
                Text(L10n.tr("ui.0ec3cfa3da"))
            } footer: {
                Text(L10n.tr("ui.daeca505e1"))
                    .font(.caption)
            }
            if let report = player.soundFontEditor.soundFontReport {
                Section(L10n.tr("ui.a271871c85")) {
                    ForEach(report.perPort, id: \.destinationPort) { port in
                        LabeledContent("Port \(port.destinationPort + 1)") {
                            Text(
                                port.loadedPaths.map { URL(fileURLWithPath: $0).lastPathComponent }
                                    .joined(separator: ", ")
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .overlay(alignment: .topTrailing) {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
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
                            await add(dropURLs.sorted { $0.key < $1.key }.map(\.value))
                        }
                    }
                }
            }
            return true
        }
    }
    private func row(_ entry: SoundFontEntry, index: Int) -> some View {
        var resolved = entry
        let url = player.settings.resolveSoundFont(&resolved)
        let protected =
            target == "default" && player.settings.isLastUsableSoundFont(entry.id, in: entries)
        return HStack(spacing: 8) {
            Toggle(
                "",
                isOn: Binding(
                    get: { entry.isEnabled },
                    set: { enabled in
                        var list = entries
                        list[index].isEnabled = enabled
                        apply(list)
                    })
            ).labelsHidden().disabled(protected)
            VStack(alignment: .leading, spacing: 2) {
                Text((url == nil ? "⚠ " : "") + entry.displayName).lineLimit(1)
                    .foregroundStyle(url == nil ? .secondary : .primary)
                    .help(url?.path ?? entry.fallbackPath)
                Text(
                    entry.isBundled
                        ? L10n.tr("ui.f41e61f091") : URL(fileURLWithPath: entry.fallbackPath).pathExtension.uppercased()
                )
                .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let url, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
            if url != nil { SoundFontInfoButton(url: url!, bundled: entry.isBundled) }
            Button {
                move(index, by: -1)
            } label: {
                Image(systemName: "arrow.up")
            }
            .buttonStyle(.plain).disabled(index == 0)
            Button {
                move(index, by: 1)
            } label: {
                Image(systemName: "arrow.down")
            }
            .buttonStyle(.plain).disabled(index == entries.count - 1)
            Menu {
                if url == nil { Button(L10n.tr("copy.relink")) { relink(index) } }
                Button(L10n.tr("copy.revealInFinder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([
                        url ?? URL(fileURLWithPath: entry.fallbackPath)
                    ])
                }
                Button(L10n.tr("copy.remove"), role: .destructive) {
                    var list = entries
                    list.remove(at: index)
                    apply(list)
                }.disabled(protected)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }.help(protected ? L10n.tr("ui.4996b46842") : entry.fallbackPath)
    }
    private func move(_ index: Int, by offset: Int) {
        var list = entries
        list.swapAt(index, index + offset)
        apply(list)
    }
    private func apply(_ list: [SoundFontEntry]) {
        var defaults = player.soundFontEditor.soundFontDefault
        var overrides = player.soundFontEditor.soundFontOverrides
        if target == "default" {
            defaults = list
        } else {
            overrides[target] = list.isEmpty ? nil : list
        }
        player.soundFontEditor.editSoundFonts(defaultStack: defaults, overrides: overrides)
    }
    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = SoundFontFile.extensions.compactMap {
            UTType(filenameExtension: $0)
        }
        if panel.runModal() == .OK { Task { await add(panel.urls) } }
    }
    private func add(_ urls: [URL]) async {
        let destination = target
        await player.soundFontEditor.importSoundFonts(urls, target: destination)
    }
    private func relink(_ index: Int) {
        let original = entries[index]
        let destination = target
        let panel = NSOpenPanel()
        panel.allowedContentTypes = SoundFontFile.extensions.compactMap {
            UTType(filenameExtension: $0)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                _ = try await player.inspectSoundFont(at: url)
                var defaults = player.soundFontEditor.soundFontDefault
                var overrides = player.soundFontEditor.soundFontOverrides
                var list = destination == "default" ? defaults : overrides[destination] ?? defaults
                guard let found = list.firstIndex(where: { $0.id == original.id }) else { return }
                list[found] = SoundFontEntry(
                    id: original.id, url: url, isEnabled: original.isEnabled)
                if destination == "default" {
                    defaults = list
                } else {
                    overrides[destination] = list
                }
                player.soundFontEditor.editSoundFonts(defaultStack: defaults, overrides: overrides)
            } catch { player.toasts.enqueue(L10n.tr("ui.9d1e951f57", "\(error.localizedDescription)")) }
        }
    }
}

private struct SoundFontInfoButton: View {
    @Environment(PlayerViewModel.self) private var player
    let url: URL
    let bundled: Bool
    @State private var showing = false
    @State private var info: SoundFontInfo?
    var body: some View {
        Button {
            showing.toggle()
        } label: {
            Image(systemName: "info.circle")
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showing) {
            VStack(alignment: .leading) {
                if let info {
                    Text(
                        "\(info.format.rawValue.uppercased()) · \(ByteCountFormatter.string(fromByteCount: info.fileSize, countStyle: .file))\(bundled ? L10n.tr("ui.aee3034b76") : "")"
                    )
                    Text(L10n.tr("ui.f8c94497a3", "\(info.presetCount)"))
                    if let copyright = info.copyright { Text(copyright).textSelection(.enabled) }
                } else {
                    ProgressView()
                }
            }.padding().task { info = try? await player.inspectSoundFont(at: url) }
        }
    }
}
