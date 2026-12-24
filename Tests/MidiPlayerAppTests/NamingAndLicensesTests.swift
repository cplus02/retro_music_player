// SPDX-License-Identifier: GPL-3.0-or-later
// Plain-language naming guard: no engine/library names and no SoundFont
// file names may leak into general UI text; the full tech stack lives
// only in the About & Licenses screen.

import Foundation
import MidiEngineCore
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@Suite(TraditionalChinese()) struct BackendNamingGuardTests {
    private let banned = [
        "FluidSynth", "ADLMIDI", "mt32emu", "munt", "ymfm", "Audio Unit",
        "CoreMIDI", "OPNA", "S-MU2000", "libADLMIDI", "自製", "FLUIDSYNTH",
    ]

    @Test func descriptorNamesArePlainLanguage() {
        for id in BackendID.allCases {
            let d = id.descriptor
            let joined =
                ([d.displayName] + (d.menuTitle.map { [$0] } ?? []) + d.lcdLabelSegments)
                .joined(separator: " ")
            for word in banned {
                #expect(
                    joined.range(of: word, options: .caseInsensitive) == nil,
                    "\(id) leaked banned word \(word): \(joined)")
            }
        }
    }

    @Test func expectedPlainNames() {
        #expect(BackendID.fluidsynth.descriptor.displayName == "GM/GS 音源")
        #expect(BackendID.ymf262.descriptor.displayName == "FM 音源")
        #expect(BackendID.mt32.descriptor.displayName == "MT-32 音源")
        #expect(BackendID.mu2000.descriptor.displayName == "XG 音源（MU-2000）")
        #expect(BackendID.opna.descriptor.displayName == "PC-98 音源")
        #expect(BackendID.audiounit.descriptor.displayName == "系統內建音源")
        #expect(BackendID.audiounit.descriptor.menuTitle == "系統內建音源（備援）")
        #expect(BackendID.coremidi.descriptor.displayName == "外部 MIDI 裝置")
    }

    @Test func mismatchHintUsesPlainNames() {
        let hint = backendMismatchHint(selection: .fixed(.ymf262), standard: .mt32)
        #expect(hint?.text.contains("FM 音源") == true)
        let hint2 = backendMismatchHint(selection: .fixed(.fluidsynth), standard: .mt32)
        #expect(hint2?.text.contains("GM/GS 音源") == true)
    }
}

@Suite(TraditionalChinese()) struct EngineErrorWhiteTextTests {
    @Test func mappingIsPlainAndComplete() {
        let cases: [(EngineError, String)] = [
            (.fileReadFailed("mt32emu_open_synth: no such file"), "無法讀取檔案"),
            (.invalidMIDIFormat("FluidSynth rejected"), "檔案格式不正確或不受支援"),
            (.limitExceeded("budget"), "檔案過大或超出處理上限"),
            (.noSoundFont, "尚未載入可用音色庫，請在設定中檢查音色庫"),
            (.romUnavailable, "尚未匯入 MT-32 ROM，請在設定中匯入"),
            (.mu2000ROMUnavailable, "尚未匯入 MU-2000 ROM，請在設定中匯入"),
            (.cancelled, "操作已取消"),
            (.invalidSequenceIndex(9), "曲目段落索引無效"),
            (.invalidStateTransition(from: "mt32emu", action: "play"), "目前狀態無法執行此操作"),
            (.backendInitFailed("mt32emu_open_synth failed"), "音源初始化失敗，請稍後再試或改用其他音源"),
            (.audioDeviceUnavailable, "找不到可用的音訊輸出裝置"),
            (.exportFailed("FluidSynth write failed"), "匯出失敗，請檢查輸出位置與磁碟空間"),
        ]
        for (error, expected) in cases {
            #expect(userFacingMessage(for: error) == expected)
        }
    }

    @Test func payloadsNeverLeak() {
        let messages = [
            userFacingMessage(for: .backendInitFailed("mt32emu_open_synth")),
            userFacingMessage(for: .fileReadFailed("FluidSynth")),
            userFacingMessage(for: .exportFailed("libADLMIDI")),
        ]
        for message in messages {
            for word in ["mt32emu", "FluidSynth", "libADLMIDI", "ADLMIDI"] {
                #expect(!message.contains(word))
            }
        }
    }
}

@Suite(TraditionalChinese()) struct ExportSourceLabelTests {
    @MainActor private func coordinator(
        selection: BackendSelection
    ) throws -> ExportCoordinator {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "midi-export-label-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let coordinator = ExportCoordinator(
            engine: engine,
            settings: settings,
            toasts: ToastCenter(),
            songPreferences: try SongPreferencesStore(
                url: root.appendingPathComponent("song_prefs.sqlite")))
        var context = ExportCoordinator.Context()
        context.backendSelection = selection
        context.soundFontReport = ActiveSoundFontReport(
            perPort: [
                PortSoundFontInfo(
                    destinationPort: 0, effectiveStandard: .gs,
                    loadedPaths: ["/tmp/GeneralUser-GS.sf2"], missingPaths: [])
            ],
            embeddedDLSOnTop: false)
        coordinator.contextProvider = { context }
        return coordinator
    }

    @Test @MainActor func fixedFluidSynthLabelOmitsSoundFontName() throws {
        let coordinator = try coordinator(selection: .fixed(.fluidsynth))
        let target = ExportTarget(title: "Other", url: URL(fileURLWithPath: "/tmp/other.mid"))
        let info = coordinator.videoSongInfo(for: target)
        #expect(info.synthSource == "GM/GS 音源")
        #expect(info.synthSource?.contains("GeneralUser") != true)
        #expect(info.synthSource?.contains("FluidSynth") != true)
    }

    @Test @MainActor func fixedFMAndAutomaticLabelsArePlain() throws {
        let fm = try coordinator(selection: .fixed(.ymf262))
        let target = ExportTarget(title: "Other", url: URL(fileURLWithPath: "/tmp/other.mid"))
        #expect(fm.videoSongInfo(for: target).synthSource == "FM 音源")

        let auto = try coordinator(selection: .automatic)
        #expect(auto.videoSongInfo(for: target).synthSource == "GM/GS 音源")
    }
}

@Suite(TraditionalChinese()) struct LicenseTextLoaderTests {
    @Test func componentsCoverTheTechStack() {
        let names = LicenseTextLoader.components.map(\.name)
        for expected in [
            "FluidSynth", "ymfm", "ymfmidi", "DMXOPL3 (dmxopl.wopl)",
            "88emu (Gearmulator)", "libsndfile", "GeneralUser GS",
            "libebur128",
        ] {
            #expect(names.contains(expected))
        }
        #expect(!names.contains("libADLMIDI"))
        let byName = Dictionary(
            uniqueKeysWithValues: LicenseTextLoader.components.map { ($0.name, $0.license) })
        for component in [
            "SharedMixer", "Signalsmith Basics", "Signalsmith DSP", "libbs2b", "libebur128",
        ] {
            #expect(byName[component] == "MIT")
        }
        #expect(byName["SpessaSynth Core"] == "Apache-2.0")
        #expect(byName["STFX"] == "BSL-1.0")
        #expect(byName["ymfm"] == "BSD-3-Clause")
        #expect(byName["ymfmidi"] == "BSD-3-Clause")
        #expect(byName["DMXOPL3 (dmxopl.wopl)"] == "MIT")
        let sharedMixer = LicenseTextLoader.components.first { $0.name == "SharedMixer" }
        #expect(sharedMixer?.version == "1.2.0")
        let ebur128 = LicenseTextLoader.components.first { $0.name == "libebur128" }
        #expect(ebur128?.version == "1.2.6")
        #expect(ebur128?.note.contains("Jan Kokemüller") == true)
        #expect(
            LicenseTextLoader.components.first { $0.name == "ymfmidi" }?.note
                .contains("Devin Acker") == true)
        #expect(
            LicenseTextLoader.components.allSatisfy { !$0.note.contains("OPLPlayer") })
        #expect(
            LicenseTextLoader.components.first { $0.name == "DMXOPL3 (dmxopl.wopl)" }?.note
                .contains("Sneakernets") == true)
        #expect(!names.contains("Fat Man (fatman.wopl)"))
        #expect(!names.contains("In-house OPL3"))
        #expect(
            LicenseTextLoader.components.allSatisfy { !$0.license.isEmpty && !$0.note.isEmpty })
    }

    /// The bundled notice has to stay in sync with the component list.
    @Test func bundledNoticeDocumentsMixerAndEBUR128() throws {
        let notice =
            URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // MidiPlayerAppTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent(LicenseTextLoader.thirdPartyFileName)
        let text = try String(contentsOf: notice, encoding: .utf8)
        #expect(text.contains("## SharedMixer 1.2.0 (C API v1)"))
        #expect(text.contains("### libebur128 1.2.6 (MIT)"))
        #expect(text.contains("Copyright (c) 2011 Jan Kokemüller"))
        let copying = notice.deletingLastPathComponent()
            .appendingPathComponent("Packages/SharedMixer/Core/deps/libebur128/COPYING")
        let original = try String(contentsOf: copying, encoding: .utf8)
        #expect(text.contains(original.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    @Test func loaderNeverCrashesWhenFilesMissing() throws {
        let empty = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        // No bundle resource in the test host and an empty search dir:
        // must degrade to nil, not crash or hang.
        let text = LicenseTextLoader.loadText(
            named: "THIRD_PARTY_LICENSES.md", searchDirectories: [empty])
        #expect(text == nil || text?.isEmpty == false)
        _ = LicenseTextLoader.appVersion()
    }

    @Test func loaderReadsRepoFallbackWhenPresent() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "MIT fixture"
            .write(to: dir.appendingPathComponent("LICENSE.txt"), atomically: true, encoding: .utf8)
        let text = LicenseTextLoader.loadText(
            named: "LICENSE.txt", bundle: .main, searchDirectories: [dir])
        #expect(text == "MIT fixture")
    }
}

@Test(TraditionalChinese()) func engineMessageDisplayCopy() {
    #expect(
        EngineMessage.bankApplied("A.SYX", count: 2).displayMessage == "已套用 MT-32 音色設定：A.SYX（2 則）")
    #expect(
        EngineMessage.embeddedUnsupported(.fm).displayMessage == "目前音源（FM 音源）不支援曲目內嵌音色，已略過")
    #expect(EngineMessage.missingMU2000ROM.displayMessage == "找不到 MU-2000 ROM，已改用相容音源播放")
    #expect(
        !EngineMessage.missingMU2000ROM.displayMessage.localizedCaseInsensitiveContains(
            "FluidSynth"))
    #expect(
        !EngineMessage.missingMU2000ROM.displayMessage.localizedCaseInsensitiveContains("S-MU2000"))
    let inspectorKeys: [StaticString] = [
        "insp.mt.fallbackMapping",
        "insp.notGM", "insp.notGS", "insp.notXG", "insp.section.mu2000",
        "insp.section.opna", "insp.reason.noOPNAMidi", "insp.reason.noOPNAReadback",
        "insp.reason.noOPNAVoice",
    ]
    for key in inspectorKeys {
        let val = L10n.tr(key)
        for banned in ["FluidSynth", "libADLMIDI", "S-MU2000", "OPNA"] {
            #expect(
                !val.localizedCaseInsensitiveContains(banned), "\(key) leaked \(banned): \(val)")
        }
    }
    #expect(L10n.tr("l10n.missing") == "l10n.missing")
}
