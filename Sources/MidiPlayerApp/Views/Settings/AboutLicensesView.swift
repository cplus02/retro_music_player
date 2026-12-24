// SPDX-License-Identifier: GPL-3.0-or-later
// About & Licenses: the single place that names the underlying open-source
// stack. Everywhere else in the UI the sound sources are referred to in
// plain language only (GM/GS 音源、FM 音源…).

import Foundation
import MidiAudio
import SwiftUI

/// One open-source component in the app's tech stack.
public struct LicenseComponent: Equatable, Sendable {
    public var name: String
    public var version: String?
    public var license: String
    public var note: String

    public init(name: String, version: String? = nil, license: String, note: String) {
        self.name = name
        self.version = version
        self.license = license
        self.note = note
    }
}

/// Pure loading/list logic for the About & Licenses screen (unit-tested).
public enum LicenseTextLoader {
    /// The full tech stack, mirroring THIRD_PARTY_LICENSES.md.
    public static let components: [LicenseComponent] = [
        LicenseComponent(
            name: "RMP LCD CJK", version: "16.0.04", license: "OFL-1.1",
            note: "GNU Unifont · © 1998–2025 Roman Czyborra, Paul Hardy et al."),
        LicenseComponent(
            name: "FluidSynth", version: "2.6.4", license: "LGPL-2.1-or-later",
            note: L10n.tr("ui.7d358b2ae3")),
        LicenseComponent(
            name: "SpessaSynth Core", version: "4.4.16", license: "Apache-2.0",
            note: "GS DSP · © 2026 Spessasus"),
        LicenseComponent(
            name: "SharedMixer", version: MixerSettings.libraryVersionString, license: "MIT",
            note: "C API v1 · © 2026 shared_mixer contributors"),
        LicenseComponent(
            name: "Signalsmith Basics", license: "MIT",
            note: "© 2022–2025 Signalsmith Audio / Geraint Luff"),
        LicenseComponent(
            name: "Signalsmith DSP", license: "MIT",
            note: "© 2021 Geraint Luff / Signalsmith Audio Ltd."),
        LicenseComponent(
            name: "STFX", license: "BSL-1.0",
            note: "© 2021–2022 Geraint Luff / Signalsmith Audio Ltd."),
        LicenseComponent(
            name: "libbs2b", version: "3.1.0", license: "MIT",
            note: "© 2005 Boris Mikhaylov"),
        LicenseComponent(
            name: "libebur128", version: "1.2.6", license: "MIT",
            note: "© 2011 Jan Kokemüller · offline EBU R128 measurement"),
        LicenseComponent(
            name: "ymfm", license: "BSD-3-Clause",
            note: L10n.tr("ui.4ff0202b37")),
        LicenseComponent(
            name: "ymfmidi", version: "0.6.0", license: "BSD-3-Clause",
            note:
                "32-step volume & panning algorithms · by Devin Acker · https://github.com/devinacker/ymfmidi"
        ),
        LicenseComponent(
            name: "DMXOPL3 (dmxopl.wopl)", license: "MIT",
            note: "by Sneakernets · https://github.com/sneakernets/DMXOPL"),
        LicenseComponent(
            name: "88emu (Gearmulator)", version: "2.2.30", license: "GPL-3.0",
            note: "https://github.com/dsp56300/gearmulator"),
        LicenseComponent(
            name: "S-MU2000", license: "BSD-3-Clause",
            note: "© 2026 tarboh · https://github.com/tarboh/S-MU2000"),
        LicenseComponent(
            name: "libsndfile", version: "1.2.2", license: "LGPL-2.1-or-later",
            note: L10n.tr("ui.e625b0348e")),
        LicenseComponent(
            name: "libogg / libvorbis / FLAC / Opus", license: "BSD-3-Clause",
            note: L10n.tr("ui.e625b0348e")),
        LicenseComponent(
            name: "GeneralUser GS", version: "2.0.3 rev.6",
            license: L10n.tr("ui.3066df78bd"),
            note: L10n.tr("ui.557f0c6e87")),
    ]

    /// Bundled file names (bundle-app.sh copies THIRD_PARTY_LICENSES.md
    /// and LICENSE → LICENSE.txt into the app bundle).
    public static let thirdPartyFileName = "THIRD_PARTY_LICENSES.md"
    public static let appLicenseFileName = "LICENSE.txt"

    /// Loads a license text: bundled resource first, then a repo-root
    /// fallback for `swift run` development (executable sits in .build).
    /// Returns nil when nothing is found — callers show a summary instead.
    public static func loadText(
        named fileName: String,
        bundle: Bundle = .main,
        searchDirectories: [URL] = defaultSearchDirectories
    ) -> String? {
        let name = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        if let url = bundle.url(forResource: name, withExtension: ext.isEmpty ? nil : ext),
            let text = try? String(contentsOf: url, encoding: .utf8)
        {
            return text
        }
        for directory in searchDirectories {
            let url = directory.appendingPathComponent(fileName)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                return text
            }
        }
        return nil
    }

    /// Repo-root candidates relative to the running executable
    /// (.build/debug/<exe> → ../../) and to the current directory.
    public static var defaultSearchDirectories: [URL] {
        var dirs: [URL] = []
        let exe =
            URL(fileURLWithPath: CommandLine.arguments.first ?? "")
            .deletingLastPathComponent()
        dirs.append(exe.appendingPathComponent("../.."))
        dirs.append(exe.appendingPathComponent("../../.."))
        dirs.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        return dirs
    }

    /// App version for the About header (nil in dev runs).
    public static func appVersion(bundle: Bundle = .main) -> String? {
        bundle.infoDictionary?["CFBundleShortVersionString"] as? String
    }
}

public struct AboutLicensesView: View {
    public init() {}

    /// GPL source offer shown in the About section.
    static let sourceCodeURL = URL(string: "https://github.com/cplus02/retro_music_player")!

    @State private var showingThirdParty = true

    private var thirdPartyText: String? {
        LicenseTextLoader.loadText(named: LicenseTextLoader.thirdPartyFileName)
    }

    private var appLicenseText: String? {
        LicenseTextLoader.loadText(named: LicenseTextLoader.appLicenseFileName)
            ?? LicenseTextLoader.loadText(named: "LICENSE")
    }

    public var body: some View {
        Form {
            Section {
                LabeledContent(L10n.tr("ui.f701045959"), value: "Retro Music Player")
                LabeledContent(
                    L10n.tr("ui.989d1affa0"),
                    value: LicenseTextLoader.appVersion() ?? L10n.tr("ui.ecafabf7ee"))
                LabeledContent(
                    L10n.tr("ui.40c9054615"),
                    value: "GNU General Public License v3.0 or later")
                LabeledContent(
                    L10n.tr("ui.c78de25990"), value: "© 2026 Retro Music Player contributors")
                LabeledContent(L10n.tr("ui.b2788d57f8")) {
                    Link("github.com/cplus02/retro_music_player", destination: Self.sourceCodeURL)
                }
            } header: {
                Text(L10n.tr("ui.9c67191a47"))
            }
            Section {
                ForEach(LicenseTextLoader.components, id: \.name) { component in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(component.name)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            Text(component.license)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(
                            [component.version, component.note]
                                .compactMap { $0 }
                                .joined(separator: " — ")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 1)
                }
            } header: {
                Text(L10n.tr("ui.84b88b14d5"))
            }
            Section {
                Picker(L10n.tr("ui.e048aae3ee"), selection: $showingThirdParty) {
                    Text(L10n.tr("ui.bbc1161fa0")).tag(true)
                    Text(L10n.tr("ui.91cb9b7b03")).tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                licenseText
                    .frame(maxHeight: 240)
            } header: {
                Text(L10n.tr("ui.e048aae3ee"))
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var licenseText: some View {
        let text = showingThirdParty ? thirdPartyText : appLicenseText
        let fileName =
            showingThirdParty
            ? LicenseTextLoader.thirdPartyFileName
            : LicenseTextLoader.appLicenseFileName
        if let text {
            ScrollView {
                Text(text)
                    .font(.system(size: 10.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
        } else {
            Text(L10n.tr("ui.fdea60e0d1", "\(fileName)"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
