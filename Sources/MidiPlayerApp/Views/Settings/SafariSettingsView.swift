// SPDX-License-Identifier: GPL-3.0-or-later
// Native macOS Settings (TabView + grouped Forms, Apple HIG).
// Use the system tab bar and form layout.

import MidiEngineKit
import SwiftUI

public struct SafariSettingsView: View {
    private enum SettingsTab: Hashable {
        case general, source, soundStage, soundFonts, rom, fm, appearance, about
    }

    @Environment(PlayerViewModel.self) private var player
    @State private var selectedTab: SettingsTab = .general

    public init() {}

    public var body: some View {
        TabView(selection: $selectedTab) {
            Tab(L10n.tr("ui.f0aaccbc0d"), systemImage: "gearshape", value: SettingsTab.general) {
                GeneralSettingsPage()
            }
            Tab(L10n.tr("ui.32590f2e04"), systemImage: "cable.connector", value: SettingsTab.source)
            {
                SourceSettingsPage()
            }
            Tab(
                L10n.tr("ui.ef2a6e9a83"), systemImage: "slider.horizontal.3",
                value: SettingsTab.soundStage
            ) {
                Form {
                    Section {
                        SoundStageSettingsView()
                    }
                }
                .formStyle(.grouped)
            }
            Tab(L10n.tr("ui.1c760e6a84"), systemImage: "music.note", value: SettingsTab.soundFonts)
            {
                SoundFontStackView()
            }
            Tab(L10n.tr("rom.tab"), systemImage: "externaldrive", value: SettingsTab.rom) {
                MT32ROMSettingsView()
            }
            Tab(L10n.tr("ui.3b84e2053b"), systemImage: "waveform", value: SettingsTab.fm) {
                OPL3BankSettings()
            }
            Tab(L10n.tr("ui.3231c51541"), systemImage: "paintbrush", value: SettingsTab.appearance)
            {
                AppearanceSettingsPage()
            }
            Tab(L10n.tr("ui.9c419c9559"), systemImage: "info.circle", value: SettingsTab.about) {
                AboutLicensesView()
            }
        }
        .frame(width: 720, height: 520)
        .onAppear { applyScrollTarget(player.settingsScrollTarget) }
        .onChange(of: player.settingsScrollTarget) { _, target in
            applyScrollTarget(target)
        }
    }

    private func applyScrollTarget(_ target: String?) {
        guard let target else { return }
        switch target {
        case "mt32", "rom": selectedTab = .rom
        case "soundfonts": selectedTab = .soundFonts
        case "source": selectedTab = .source
        case "fm": selectedTab = .fm
        case "general", "updates": selectedTab = .general
        default: break
        }
        player.settingsScrollTarget = nil
    }
}

// MARK: - 一般

private struct GeneralSettingsPage: View {
    @Environment(PlayerViewModel.self) private var player
    @State private var gain = 0.0

    var body: some View {
        Form {
            Section {
                LabeledContent(L10n.tr("ui.5b292b448f")) {
                    HStack(spacing: DesignTokens.space8) {
                        Slider(value: $gain, in: -60...6)
                        Text("\(Int(gain)) dB")
                            .monospacedDigit()
                            .frame(minWidth: 56, alignment: .trailing)
                    }
                }
                Toggle(
                    L10n.tr("ui.1eb815f9d1"),
                    isOn: Binding(
                        get: { player.settings.trimLeadingSilence },
                        set: { player.settings.trimLeadingSilence = $0 }
                    ))
            } header: {
                Text(L10n.tr("copy.play"))
            } footer: {
                Text(L10n.tr("ui.cdd33a2aac"))
                    .font(.caption)
            }
            Section(L10n.tr("ui.308fedb3bb")) {
                Picker(
                    L10n.tr("ui.a3fcab139b"),
                    selection: Binding(
                        get: { player.settings.encodingRegion },
                        set: { player.settings.encodingRegion = $0 }
                    )
                ) {
                    Text(L10n.tr("ui.6d3f981a9a")).tag("auto")
                    Text("UTF-8").tag("UTF-8")
                    Text("Big5").tag("Big5")
                    Text("Shift-JIS").tag("Shift-JIS")
                    Text("GB18030").tag("GB18030")
                }
                Toggle(
                    L10n.tr("ui.b147e5bd4d"),
                    isOn: Binding(
                        get: { player.settings.showEmptyChannels },
                        set: { player.settings.showEmptyChannels = $0 }
                    ))
                Toggle(
                    L10n.tr("ui.f793bb6770"),
                    isOn: Binding(
                        get: { player.settings.showTrackPathOnHover },
                        set: { player.settings.showTrackPathOnHover = $0 }
                    ))
            }
            Section {
                Toggle(
                    L10n.tr("update.settings.autoCheck"),
                    isOn: Binding(
                        get: { player.settings.automaticallyChecksForUpdates },
                        set: { player.settings.automaticallyChecksForUpdates = $0 }
                    ))
                LabeledContent(L10n.tr("update.settings.lastChecked"), value: lastCheckedDisplay)
                LabeledContent(L10n.tr("update.settings.status")) {
                    HStack(spacing: DesignTokens.space8) {
                        updateStatusSummary
                        Button(L10n.tr("update.settings.checkNow")) {
                            Task { await player.updates.checkManually() }
                        }
                        .disabled(player.updates.isChecking)
                    }
                }
            } header: {
                Text(L10n.tr("update.settings.section"))
            }
        }
        .formStyle(.grouped)
        .onAppear { gain = player.settings.masterGainDB }
        .onChange(of: gain) { _, value in
            player.scheduleMasterGain(value)
        }
        .onChange(of: player.settings.masterGainDB) { _, value in
            if abs(gain - value) > 0.01 { gain = value }
        }
    }

    private var lastCheckedDisplay: String {
        guard let date = player.settings.lastSuccessfulUpdateCheckAt else {
            return L10n.tr("update.settings.neverChecked")
        }
        return date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.interfaceLocale))
    }

    @ViewBuilder
    private var updateStatusSummary: some View {
        if player.updates.isChecking {
            HStack(spacing: DesignTokens.space4) {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.tr("update.settings.checking"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            switch player.updates.manualCheckState {
            case .updateAvailable(let release):
                HStack(spacing: DesignTokens.space8) {
                    Text(
                        L10n.tr(
                            "update.settings.availableInline", "\(release.version.canonicalString)")
                    )
                    .font(.caption)
                    .foregroundStyle(DesignTokens.accentAmber)
                    Button(L10n.tr("update.action.viewUpdate")) {
                        player.updates.viewUpdate(release)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            case .upToDate(let current):
                Text(L10n.tr("update.settings.upToDateInline", "\(current)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            case .failed(let error):
                Text(SoftwareUpdateWindowView.errorMessage(for: error))
                    .font(.caption)
                    .foregroundStyle(DesignTokens.accentAmber)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            case .idle, .checking:
                if let release = player.updates.latestAvailableRelease {
                    if player.settings.skippedUpdateVersion == release.version.canonicalString {
                        Text(
                            L10n.tr(
                                "update.settings.skippedInline",
                                "\(release.version.canonicalString)")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: DesignTokens.space8) {
                            Text(
                                L10n.tr(
                                    "update.settings.availableInline",
                                    "\(release.version.canonicalString)")
                            )
                            .font(.caption)
                            .foregroundStyle(DesignTokens.accentAmber)
                            Button(L10n.tr("update.action.viewUpdate")) {
                                player.updates.viewUpdate(release)
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                } else if let skipped = player.settings.skippedUpdateVersion {
                    Text(L10n.tr("update.settings.skippedInline", "\(skipped)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
                Picker(L10n.tr("ui.fecfa30d93"), selection: BackendChoices.binding(player)) {
                    BackendChoices.options(player)
                }
                .disabled(player.backendChanging || player.fluidOptionsChanging)
                Picker(
                    L10n.tr("ui.9672839569"),
                    selection: Binding(
                        get: { player.transport.standardOverride?.rawValue ?? "auto" },
                        set: { raw in
                            Task {
                                await player.transport.setStandardOverride(
                                    MIDIStandard(rawValue: raw))
                            }
                        }
                    )
                ) {
                    Text(L10n.tr("ui.6d3f981a9a")).tag("auto")
                    ForEach(MIDIStandard.allCases, id: \.rawValue) { standard in
                        Text(displayName(for: standard)).tag(standard.rawValue)
                    }
                }
                if let songStandard = player.transport.songStandardOverride {
                    LabeledContent(L10n.tr("ui.c41896d6a9")) {
                        Text(L10n.tr("ui.73118b9d25", "\(displayName(for: songStandard))"))
                            .foregroundStyle(DesignTokens.accentAmber)
                    }
                    .help(L10n.tr("ui.6e0ff2cf07"))
                }
                Toggle(
                    L10n.tr("ui.78e9b4bb92"),
                    isOn: Binding(
                        get: { player.settings.backendMismatchHintEnabled },
                        set: { player.settings.backendMismatchHintEnabled = $0 }
                    )
                )
                .help(L10n.tr("ui.5d81bc0761"))
                Toggle(
                    L10n.tr("loudness.balance"),
                    isOn: Binding(
                        get: { player.settings.loudnessBalanceEnabled },
                        set: { value in
                            Task { await player.setLoudnessBalanceEnabled(value) }
                        }
                    )
                )
                .help(L10n.tr("loudness.balance.help"))
            } header: {
                Text(L10n.tr("ui.32590f2e04"))
            } footer: {
                Text(L10n.tr("ui.1e8cea9ac7"))
                    .font(.caption)
            }
            Section {
                Toggle(
                    L10n.tr("source.fluidsynth.profx"),
                    isOn: Binding(
                        get: { player.settings.fluidProFXEnabled },
                        set: { value in Task { await player.setFluidProFXEnabled(value) } }
                    )
                )
                .help(L10n.tr("source.fluidsynth.profx.help"))
                Toggle(
                    L10n.tr("source.fluidsynth.guMapping"),
                    isOn: Binding(
                        get: { player.settings.fluidGeneralUserMappingEnabled },
                        set: { value in
                            Task { await player.setFluidGeneralUserMappingEnabled(value) }
                        }
                    )
                )
                .help(L10n.tr("source.fluidsynth.guMapping.help"))
                Picker(
                    L10n.tr("source.fluidsynth.quality"),
                    selection: Binding(
                        get: { player.settings.fluidQuality },
                        set: { value in Task { await player.setFluidQuality(value) } }
                    )
                ) {
                    Text(L10n.tr("source.fluidsynth.quality.normal"))
                        .tag(FluidSynthQuality.normal)
                    Text(L10n.tr("source.fluidsynth.quality.high"))
                        .tag(FluidSynthQuality.high)
                }
                .pickerStyle(.segmented)
                .help(L10n.tr("source.fluidsynth.quality.help"))
            } header: {
                Text(L10n.tr("source.fluidsynth.section"))
            } footer: {
                Text(L10n.tr("source.fluidsynth.footer"))
                    .font(.caption)
            }
            .disabled(player.backendChanging || player.oplModeChanging || player.fluidOptionsChanging)
            Section(L10n.tr("ui.de96e2cccb")) {
                LabeledContent(L10n.tr("ui.e1f87e2cf4"), value: "48 kHz")
                if player.backendSelection != .fixed(.ymf262) {
                    LabeledContent(L10n.tr("ui.7755970e3a"), value: "512")
                }
                LabeledContent(L10n.tr("ui.4fd4bfe8fb"), value: L10n.tr("ui.2211c217ad"))
                LabeledContent(L10n.tr("ui.2c6e5a9911"), value: L10n.tr("ui.7228313845"))
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 外觀

private struct AppearanceSettingsPage: View {
    @Environment(PlayerViewModel.self) private var player

    var body: some View {
        Form {
            Section(L10n.tr("copy.menuView")) {
                Picker(
                    L10n.tr("language.label"),
                    selection: Binding(
                        get: { player.settings.appLanguage },
                        set: {
                            player.settings.appLanguage = $0
                            L10n.apply($0)
                        }
                    )
                ) {
                    ForEach(AppLanguage.allCases, id: \.self) { language in
                        Text(verbatim: language.title).tag(language)
                    }
                }
                Picker(
                    L10n.tr("ui.b83a51294c"),
                    selection: Binding(
                        get: { player.settings.lcdTintRaw },
                        set: { player.settings.lcdTintRaw = $0 }
                    )
                ) {
                    Text(L10n.tr("ui.78429eb666")).tag(DesignTokens.LCDTint.green.rawValue)
                    Text(L10n.tr("ui.e74715bce2")).tag(DesignTokens.LCDTint.amber.rawValue)
                }
            }
        }
        .formStyle(.grouped)
    }
}
