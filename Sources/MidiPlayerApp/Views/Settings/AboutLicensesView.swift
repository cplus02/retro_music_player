// SPDX-License-Identifier: GPL-3.0-or-later
// About & Licenses: the single place that names the underlying open-source
// stack. Everywhere else in the UI the sound sources are referred to in
// plain language only (GM/GS 音源、FM 音源（OPL3）…).

import Foundation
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
            name: "FluidSynth", version: "2.6.3", license: "LGPL-2.1-or-later",
            note: "SoundFont 音色庫合成引擎"),
        LicenseComponent(
            name: "libADLMIDI", version: "1.6.2.1", license: "GPL-3.0-or-later",
            note: "OPL3 FM 合成引擎（標準模式）"),
        LicenseComponent(
            name: "In-house OPL3", license: "MIT",
            note: "OPL3 FM 合成引擎（進階調音模式）"),
        LicenseComponent(
            name: "libmt32emu (munt)", version: "2.8.6", license: "LGPL-2.1-or-later",
            note: "MT-32 / CM-32L 模擬引擎"),
        LicenseComponent(
            name: "ymfm", license: "BSD-3-Clause",
            note: "YM2203 / PC-98 晶片模擬引擎"),
        LicenseComponent(
            name: "libsoxr", version: "0.1.3", license: "LGPL-2.1-or-later",
            note: "高品質取樣率轉換"),
        LicenseComponent(
            name: "libsndfile", version: "1.2.2", license: "LGPL-2.1-or-later",
            note: "音訊與壓縮音色庫解碼"),
        LicenseComponent(
            name: "libogg / libvorbis / FLAC / Opus", license: "BSD-3-Clause",
            note: "音訊與壓縮音色庫解碼"),
        LicenseComponent(
            name: "GeneralUser GS", version: "2.0.3 rev.6",
            license: "S. Christian Collins 授權",
            note: "內建預設音色庫"),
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
                LabeledContent("應用程式", value: "MIDIPlayer")
                LabeledContent(
                    "版本",
                    value: LicenseTextLoader.appVersion() ?? "開發版")
                LabeledContent(
                    "軟體授權",
                    value: "GNU General Public License v3.0 or later")
                LabeledContent("著作權", value: "© 2026 Retro Music Player contributors")
                LabeledContent("原始碼") {
                    Link("github.com/cplus02/retro_music_player", destination: Self.sourceCodeURL)
                }
            } header: {
                Text("關於")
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
                Text("使用的開源技術與音色庫")
            }
            Section {
                Picker("授權全文", selection: $showingThirdParty) {
                    Text("第三方授權").tag(true)
                    Text("本軟體授權（GPL-3.0）").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                licenseText
                    .frame(maxHeight: 240)
            } header: {
                Text("授權全文")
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
            Text("找不到 \(fileName)（開發模式下請見專案根目錄的同名檔案）。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
