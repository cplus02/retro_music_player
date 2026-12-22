// SPDX-License-Identifier: GPL-3.0-or-later
// P2-06c: 「音色與音場」 settings — value rules, persistence, restart restore.

import AppKit
import MidiAudio
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

private func ephemeralDefaults() throws -> (UserDefaults, String) {
    let name = "midi-player-stage-\(UUID().uuidString)"
    return (try #require(UserDefaults(suiteName: name)), name)
}

@Suite("P2-06c SoundStageUIModel")
struct SoundStageUIModelTests {
    @Test("switching space changes only the space: EQ, seat, width, bypass, reverb choice stay")
    func spaceKeepsEQ() {
        var s = SoundStageSettings(enabled: true, space: .preset(.studio), spaceAmount: 0.4)
        s.setSimpleEQ(low: 3, mid: -1, high: 4.5)
        s.seat = .back
        s.stereoWidth = 1.3
        s.setSongReverbMode(.auto)
        let eq = s.eq
        for row in SpaceChoice.allCases {
            s.selectSpace(row)
            #expect(s.eq == eq)
            #expect(s.seat == .back && s.stereoWidth == 1.3 && s.enabled)
            #expect(s.songReverbMode == .auto)
            #expect(s.currentSpace == row)
            if row != .off { #expect(s.spaceAmount == 0.4) }  // intensity kept
        }
    }

    @Test("choosing a space from an intensity of 0 would be silent: restarts at 70 %")
    func zeroAmountRestarts() {
        var s = SoundStageSettings(enabled: true, space: .off, spaceAmount: 0)
        s.selectSpace(.cathedral)
        #expect(s.spaceAmount == SoundStageSettings.defaultSpaceAmount)
        var off = SoundStageSettings(spaceAmount: 0)
        off.selectSpace(.off)
        #expect(off.spaceAmount == 0)
    }

    @Test(
        "custom space: created once, then its numbers survive picking other rows only until replaced"
    )
    func customSpace() {
        var s = SoundStageSettings(enabled: true)
        s.selectSpace(.custom)
        #expect(s.currentSpace == .custom)
        s.customSpace.rt60 = 3.5
        s.selectSpace(.custom)  // re-selecting keeps the numbers
        #expect(s.customSpace.rt60 == 3.5)
        // Editing while a preset is active is ignored (rows are disabled in the UI).
        var p = SoundStageSettings(enabled: true, space: .preset(.studio))
        p.customSpace.rt60 = 7
        #expect(p.currentSpace == .studio)
        // Out-of-range edits are clamped by sanitising.
        s.customSpace.preDelayMs = 9_999
        #expect(s.customSpace.preDelayMs <= 80)
    }

    @Test("three knobs interpolate on log2 frequency, ends held, 0.5 dB steps, EQ becomes 自訂")
    func simpleEQ() {
        var s = SoundStageSettings()
        s.setSimpleEQ(low: 4, mid: 0, high: -3)
        let g = s.eq.validatedGains
        #expect(g[2] == 4 && g[5] == 0 && g[8] == -3)  // 125 Hz / 1 kHz / 8 kHz
        #expect(g[0] == 4 && g[1] == 4)  // below the low knob: held
        #expect(g[9] == -3)  // above the high knob: held
        #expect(g[3] > 0 && g[3] < 4 && g[4] > 0 && g[4] < g[3])  // 250 / 500 Hz in between
        #expect(g.allSatisfy { ($0 * 2).rounded() == $0 * 2 })  // 0.5 dB grid
        #expect(s.eq.preset == .custom)
        // Turning one knob keeps the other two.
        s.setSimpleEQ(mid: 2)
        #expect(s.simpleEQ.low == 4 && s.simpleEQ.mid == 2 && s.simpleEQ.high == -3)
    }

    @Test(
        "ten-band edit is kept as given (quantised, ±12); 自訂 preset keeps values, others load theirs"
    )
    func tenBandAndPresets() {
        var s = SoundStageSettings()
        s.setBand(4, gainDB: 3.3)
        s.setBand(9, gainDB: 99)
        s.setBand(0, gainDB: .nan)
        s.setBand(42, gainDB: 5)  // ignored
        let g = s.eq.validatedGains
        #expect(g[4] == 3.5 && g[9] == 12 && g[0] == 0)
        #expect(s.eq.preset == .custom)

        let custom = s.eq.gainsDB
        s.selectEQPreset(.jazz)
        #expect(s.eq.gainsDB == EQPreset.jazz.gainsDB && s.eq.preset == .jazz)
        s.eq.gainsDB = custom
        s.selectEQPreset(.custom)
        #expect(s.eq.gainsDB == custom && s.eq.preset == .custom)
    }

    @Test("in-song reverb: manual overrides auto; untouched is 100 %; percent is clamped to 0–150")
    func songReverb() {
        var s = SoundStageSettings(enabled: true, space: .preset(.cathedral), spaceAmount: 1)
        #expect(s.songReverbMode == .untouched)
        #expect(s.resolved(sampleRate: 48_000).songReverbScale == 1)
        s.setSongReverbMode(.auto)
        let auto = s.resolved(sampleRate: 48_000).songReverbScale
        #expect(auto < 1 && auto >= 0.4)
        s.setSongReverbMode(.manual)
        s.setSongReverbPercent(60)
        #expect(s.songReverbMode == .manual)
        #expect(s.resolved(sampleRate: 48_000).songReverbScale == 0.6)
        s.setSongReverbPercent(500)
        #expect(s.songReverbScale == 1.5)
        s.setSongReverbPercent(-5)
        #expect(s.songReverbScale == 0)
        s.setSongReverbMode(.auto)
        #expect(s.songReverbScale == nil && s.autoAttenuateSongReverb)
        s.setSongReverbMode(.untouched)
        #expect(s.songReverbScale == nil && !s.autoAttenuateSongReverb)
    }

    @Test("every picker row has a name; vocabulary tables match the engine")
    func vocabulary() {
        #expect(SoundStageVocab.bandTitles.count == EQ10Layout.bandCount)
        #expect(Set(SpaceChoice.allCases.map(\.title)).count == SpaceChoice.allCases.count)
        #expect(
            Set(EQPreset.allCases.map { SoundStageVocab.name(of: $0) }).count
                == EQPreset.allCases.count)
        #expect(SpaceChoice.allCases.count == SpacePreset.allCases.count + 1)  // + 自訂
    }
}

@Suite("Shared mixer persistence")
struct MixerPersistenceTests {
    @MainActor @Test("Sanitize on read and write; ignore damaged or unknown versions")
    func tolerantLoad() throws {
        let (defaults, name) = try ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let store = SettingsStore(defaults: defaults)
        let key = "mixerSettingsV1"
        defaults.set(Data("not json".utf8), forKey: key)
        #expect(store.mixerSettings == MixerSettings())

        var value = MixerSettings()
        value.width = 3
        value.reverbMix = -1
        value.eqDB = [15, -20]
        defaults.set(try JSONEncoder().encode(value), forKey: key)
        #expect(store.mixerSettings == value.sanitized())
        #expect(store.mixerSettings.eqDB.count == MixerSettings.bandTitles.count)
        defaults.set(
            Data(#"{"version":99,"width":2,"eqDB":[],"reverbMix":1,"crossfeed":true}"#.utf8),
            forKey: key)
        #expect(store.mixerSettings == MixerSettings())

        value.width = .nan
        store.mixerSettings = value
        let stored = try #require(defaults.data(forKey: key))
        let decoded = try JSONDecoder().decode(MixerSettings.self, from: stored)
        #expect(decoded == value.sanitized())
    }

    @MainActor @Test("Restore only the shared mixer; never migrate or overwrite legacy settings")
    func restartRestoresIntoEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, name) = try ephemeralDefaults()
        defer { defaults.removePersistentDomain(forName: name) }

        func makePlayer() -> (PlayerViewModel, MIDIPlayerEngine) {
            let settings = SettingsStore(defaults: defaults)
            let engine = MIDIPlayerEngine(
                soundFontProfile: settings.soundFontProfile(), startAudio: false)
            let player = PlayerViewModel(
                engine: engine, settings: settings,
                playlistStore: PlaylistStore(
                    baseDirectory: root.appendingPathComponent("playlists")),
                romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
            return (player, engine)
        }

        let legacy = try JSONEncoder().encode(
            SoundStageSettings(enabled: true, space: .preset(.cathedral), spaceAmount: 0.9))
        defaults.set(legacy, forKey: "soundStageSettingsV1")
        defaults.set(-9.0, forKey: "masterGainDB")
        let (first, firstEngine) = makePlayer()
        #expect(!first.mixerEffectsActive)
        #expect(first.mixerSettings.reverbMix == 0)
        #expect(first.mixerSettings == MixerSettings())
        #expect(await firstEngine.mixerSettings == MixerSettings())
        first.updateMixerSettings { _ in }
        #expect(defaults.data(forKey: "mixerSettingsV1") == nil)

        first.updateMixerSettings {
            $0.eqDB[0] = -12
            $0.eqDB[9] = 12
            $0.reverbMix = 0.45
        }
        first.updateMixerSettings { $0.width = 2 }
        first.updateMixerSettings { $0.crossfeed = true }
        let expected = first.mixerSettings
        #expect(first.mixerEffectsActive)
        #expect(SettingsStore(defaults: defaults).mixerSettings == expected)
        await first.mixerSettingsTask?.value
        #expect(await firstEngine.mixerSettings == expected)

        let (second, secondEngine) = makePlayer()
        #expect(second.mixerSettings == expected)
        await second.mixerSettingsTask?.value
        #expect(await secondEngine.mixerSettings == expected)

        second.updateMixerSettings { $0 = MixerSettings() }
        #expect(!second.mixerEffectsActive)
        #expect(SettingsStore(defaults: defaults).mixerSettings == MixerSettings())
        await second.mixerSettingsTask?.value
        #expect(await secondEngine.mixerSettings == MixerSettings())
        #expect(defaults.data(forKey: "soundStageSettingsV1") == legacy)
        #expect(second.settings.masterGainDB == -9)

        second.updateMixerSettings { $0.reverbMix = 0.3 }
        let (wet, wetEngine) = makePlayer()
        await wet.mixerSettingsTask?.value
        #expect(wet.mixerEffectsActive)
        #expect(await wetEngine.mixerSettings.reverbMix == 0.3)
    }
}

@Test @MainActor func localizedSoundStageControlsFit() throws {
    let resources = try #require(Bundle.module.resourceURL)
    for language in ["zh-Hant", "en", "ja"] {
        let bundle = try #require(
            Bundle(url: resources.appendingPathComponent(language + ".lproj")))
        L10n.$bundle.withValue(bundle) {
            let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            let titles = [L10n.tr("insp.row.reverbLevel"), L10n.tr("ui.ebde8c3a05")]
            for label in titles + MixerSettings.bandTitles {
                let width = (label as NSString).size(withAttributes: [.font: font]).width
                #expect(width <= StageLayout.title, "\(language) \(label)")
            }
        }
    }
}

@Test @MainActor func crossfeedTextIsTranslatedAndPlain() throws {
    let resources = try #require(Bundle.module.resourceURL)
    var titles = Set<String>()
    for language in ["zh-Hant", "en", "ja"] {
        let bundle = try #require(
            Bundle(url: resources.appendingPathComponent(language + ".lproj")))
        L10n.$bundle.withValue(bundle) {
            let title = L10n.tr("ui.efc43fb86b")
            let note = L10n.tr("ui.b7dea87a97")
            #expect(!title.hasPrefix("ui.") && !note.hasPrefix("ui."), "\(language)")
            titles.insert(title)
            // 介面不出現演算法或引擎名稱。
            for banned in ["BS2B", "Bauer", "Linkwitz", "Meier", "Chu Moy", "FluidSynth"] {
                #expect(!title.contains(banned) && !note.contains(banned), "\(language)")
            }
        }
    }
    #expect(titles.count == 3)  // three different texts, not one fallback
}
