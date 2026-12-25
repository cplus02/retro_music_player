// SPDX-License-Identifier: GPL-3.0-or-later
import MidiEngineKit
import SwiftUI

struct BackendPicker: View {
    @Environment(PlayerViewModel.self) private var player
    var body: some View {
        VStack(alignment: .leading) {
            Picker(L10n.tr("ui.32590f2e04"), selection: BackendChoices.binding(player)) {
                BackendChoices.options(player)
            }
            .disabled(player.backendChanging || player.fluidOptionsChanging)
        }
    }
}

/// Shared by the settings picker and the toolbar menu so both write the same
/// selection. Takes the view model explicitly: toolbar content is hosted by
/// NSToolbar and does not inherit the scene's `.environment(...)` (reading
/// `@Environment(PlayerViewModel.self)` there crashes at launch).
@MainActor
public enum BackendChoices {
    static func binding(_ player: PlayerViewModel) -> Binding<String> {
        Binding(
            get: {
                switch player.backendSelection {
                case .automatic: "auto"
                case .fixed(let id): id.descriptor.menuRowID.rawValue
                }
            },
            set: { raw in
                let selection: BackendSelection
                if raw == "auto" {
                    selection = .automatic
                } else {
                    selection = .fixed(BackendID(rawValue: raw) ?? .fluidsynth)
                }
                Task { await player.setBackend(selection) }
            })
    }

    // nil is automatic. Keep the picker and the Playback menu in the same order.
    static var rows: [BackendID?] {
        [nil] + BackendID.allCases.filter { $0.descriptor.menuTitle != nil }.map { Optional($0) }
    }

    private static func title(_ id: BackendID?, _ player: PlayerViewModel) -> String {
        guard let descriptor = id?.descriptor else { return L10n.tr("SafariSettingsView.automatic") }
        return descriptor.usesROMSetTitle
            ? mt32Title(player) : (descriptor.menuTitle ?? descriptor.displayName)
    }

    @ViewBuilder static func options(_ player: PlayerViewModel) -> some View {
        ForEach(rows, id: \.self) { id in
            Text(title(id, player)).tag(id?.rawValue ?? "auto")
        }
    }

    static func shortcut(_ id: BackendID?, editing: Bool) -> KeyboardShortcut? {
        guard !editing, let index = rows.firstIndex(of: id), index < 10 else { return nil }
        return KeyboardShortcut(KeyEquivalent(Character(String(index))), modifiers: [.command, .option])
    }

    public static func commandMenu(_ player: PlayerViewModel, editing: Bool) -> some View {
        let selection = binding(player)
        return Menu(L10n.tr("ui.32590f2e04")) {
            ForEach(rows, id: \.self) { id in
                let raw = id?.rawValue ?? "auto"
                Toggle(title(id, player), isOn: Binding(
                    get: { selection.wrappedValue == raw },
                    set: { _ in selection.wrappedValue = raw }))
                    .keyboardShortcut(shortcut(id, editing: editing))
            }
        }
        .disabled(player.backendChanging || player.oplModeChanging || player.fluidOptionsChanging)
    }

    static func mt32Title(_ player: PlayerViewModel) -> String {
        if case .active(let set) = player.activeROMReport {
            return "MT-32 · \(set.controlDescription)"
        }
        if let first = player.romLibrary.inspection.complete.first {
            return "MT-32 · \(first.controlDescription)"
        }
        return L10n.tr("ui.e94b2e92c1")
    }
}

/// Capsule label shared by the toolbar dropdowns (Safari-style): the icon
/// plus a small explicit chevron. The system menu indicator is hidden so the
/// chevron is the only one.
struct ToolbarDropdownLabel: View {
    let systemImage: String
    let title: String
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

/// Toolbar sound-source dropdown: the options (✓ on the active choice), then
/// what is playing now and a shortcut to the sound settings.
struct BackendMenu: View {
    let player: PlayerViewModel
    var openSettings: () -> Void = {}

    /// "MT-32 · CM-32L" style line for the backend actually sounding, or nil
    /// when nothing is loaded.
    private var currentlyUsing: String? {
        guard player.hasSong, let name = player.backendName else { return nil }
        return player.activeBackendID?.descriptor.usesROMSetTitle == true
            ? BackendChoices.mt32Title(player) : name
    }

    var body: some View {
        Menu {
            Picker(L10n.tr("ui.32590f2e04"), selection: BackendChoices.binding(player)) {
                BackendChoices.options(player)
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            if let currentlyUsing {
                Text(L10n.tr("ui.ed8ff3c950", "\(currentlyUsing)"))
            }
            Button(L10n.tr("ui.a8848b7256")) { openSettings() }
        } label: {
            ToolbarDropdownLabel(systemImage: "cable.connector", title: L10n.tr("ui.32590f2e04"))
        }
        .menuIndicator(.hidden)
        .disabled(player.backendChanging || player.fluidOptionsChanging)
        .help(L10n.tr("ui.690189091b"))
    }
}
