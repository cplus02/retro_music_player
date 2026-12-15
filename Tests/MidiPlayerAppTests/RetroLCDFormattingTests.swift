// SPDX-License-Identifier: GPL-3.0-or-later
// Retro LCD readout: tempo lookup (bpmAt) + pure text formatting.
import Foundation
import MidiEngineCore
import MidiEngineKit
import MidiSequencer
import Testing

@testable import MidiPlayerAppKit

@Suite struct BPMLookupTests {
    private func snapshot(_ tempos: [TempoMap.TempoSegment]) -> ScoreTimelineSnapshot {
        let timeline = ScoreTimeline(
            parts: [], notesByMeasure: [], totalMeasures: 4,
            timeSigChanges: [ScoreTimeline.SigChange(measure: 1, numerator: 4, denominator: 4)])
        return ScoreTimelineSnapshot(segments: [
            ScoreTimelineSnapshot.Segment(
                index: 0, timeline: timeline,
                measures: [MeasureBoundary(tick: 0, seconds: 0)], tempoSegments: tempos)
        ])
    }

    @Test func singleTempo() {
        let snap = snapshot([.init(startTick: 0, microsPerQuarter: 500_000, startSeconds: 0)])
        #expect(bpmAt(tick: 0, snapshot: snap, segment: 0) == 120)
        #expect(bpmAt(tick: 99_999, snapshot: snap, segment: 0) == 120)
    }

    @Test func multiTempoBoundaries() {
        let snap = snapshot([
            .init(startTick: 0, microsPerQuarter: 500_000, startSeconds: 0),  // 120
            .init(startTick: 960, microsPerQuarter: 400_000, startSeconds: 1),  // 150
            .init(startTick: 1920, microsPerQuarter: 1_000_000, startSeconds: 2),  // 60
        ])
        #expect(bpmAt(tick: 0, snapshot: snap, segment: 0) == 120)
        #expect(bpmAt(tick: 959, snapshot: snap, segment: 0) == 120)
        #expect(bpmAt(tick: 960, snapshot: snap, segment: 0) == 150)
        #expect(bpmAt(tick: 1919, snapshot: snap, segment: 0) == 150)
        #expect(bpmAt(tick: 1920, snapshot: snap, segment: 0) == 60)
        #expect(bpmAt(tick: 1_000_000, snapshot: snap, segment: 0) == 60)
        // Negative tick (pre-roll) clamps to the first tempo.
        #expect(bpmAt(tick: -5, snapshot: snap, segment: 0) == 120)
    }

    @Test func nilCases() {
        let snap = snapshot([.init(startTick: 0, microsPerQuarter: 500_000, startSeconds: 0)])
        #expect(bpmAt(tick: 0, snapshot: nil, segment: 0) == nil)
        #expect(bpmAt(tick: 0, snapshot: snap, segment: 7) == nil)
        #expect(bpmAt(tick: 0, snapshot: snapshot([]), segment: 0) == nil)
        let zero = snapshot([.init(startTick: 0, microsPerQuarter: 0, startSeconds: 0)])
        #expect(bpmAt(tick: 0, snapshot: zero, segment: 0) == nil)
    }
}

@Suite struct RetroLCDFormattingTests {
    private func song(_ standards: [MIDIStandard] = [.gs]) -> RetroLCDInput {
        var i = RetroLCDInput()
        i.hasSong = true
        i.songTitle = "Neon Harbor"
        i.songFileName = "BGM04.MID"
        i.formatDescription = "SMF Type 1"
        i.standards = standards
        i.trackCount = 11
        i.bar = 12
        i.meter = "4/4"
        i.bpm = 112
        i.voices = 14
        i.channelCount = 16
        i.backend = .fluidsynth
        i.soundFontName = "GeneralUser GS.sf2"
        i.state = .playing
        return i
    }

    private func mt32Info(_ family: MT32ROMFamily, id: String = "cm32l") -> MT32ROMSetInfo {
        MT32ROMSetInfo(
            machineID: id, family: family, controlDescription: "", pcmDescription: "",
            controlSHA1: "", pcmSHA1: "")
    }

    @Test func idle() {
        let l = RetroLCDFormatting.lines(RetroLCDInput())
        #expect(l.headerLeft == "MIDI PLAYER · STANDBY")
        #expect(l.headerRight == "48kHz · READY")
        #expect(l.title == DesignTokens.Copy.lcdReady)
        #expect(l.subtitle == "GS · MT-32 · GM · GM2 · XG · READY")
        #expect(l.statusBPM == "STD -- · --- BPM")
        #expect(l.statusVoices == "VOICES   0 ·  0CH")
        #expect(l.statusVolume == "VOL   0.0dB · READY")
    }

    @Test func gsAutoWithoutSysEx() {
        let l = RetroLCDFormatting.lines(song())
        #expect(l.headerLeft == "FLUIDSYNTH · GENERALUSER GS")
        #expect(l.headerRight == "SMF TYPE 1 · 16CH · 48kHz")
        #expect(l.title == "Neon Harbor")
        #expect(l.subtitle == "STD GS (AUTO) · 11 TRK · BAR 12 · 4/4")
        #expect(l.statusBPM == "STD GS · 112 BPM")
        #expect(l.statusVoices == "VOICES  14 · 16CH")
        #expect(l.statusVolume == "VOL   0.0dB · PLAYING")
    }

    @Test func gsWithSysExDisplay() {
        var i = song()
        i.lcdText = "NEON HARBOR"
        i.displaySource = .sc
        let l = RetroLCDFormatting.lines(i)
        #expect(l.headerRight == "SYSEX SC · 32 CHARS")
        #expect(l.title == "NEON HARBOR")
        #expect(l.subtitle == "STD GS · BGM04.MID")
    }

    @Test func mt32SysExSource() {
        var i = song([.mt32])
        i.lcdText = "K2TEST"
        i.displaySource = .mt32
        #expect(RetroLCDFormatting.lines(i).headerRight == "SYSEX MT-32 · 20 CHARS")
        i.displaySource = .mu
        #expect(RetroLCDFormatting.lines(i).headerRight == "SYSEX MU · 32 CHARS")
    }

    @Test func mt32ActiveROMAndFallback() {
        var i = song([.mt32])
        i.romReport = .active(mt32Info(.cm32l))
        #expect(RetroLCDFormatting.headerLeft(i) == "MT-32 · CM-32L")
        i.romReport = .active(mt32Info(.mt32New))
        #expect(RetroLCDFormatting.headerLeft(i) == "MT-32 · MT-32 NEW")
        i.romReport = .active(mt32Info(.unknown, id: "custom"))
        #expect(RetroLCDFormatting.headerLeft(i) == "MT-32 · CUSTOM")
        i.romReport = .fallbackMapping(requestedMachineID: nil)
        #expect(RetroLCDFormatting.headerLeft(i) == "MT-32 · FLUIDSYNTH MAP")
        #expect(RetroLCDFormatting.lines(i).statusBPM == "STD MT-32 · 112 BPM")
    }

    @Test func otherBackends() {
        var i = song()
        i.backend = .adlmidi
        #expect(RetroLCDFormatting.headerLeft(i) == "ADLMIDI · OPL3")
        i.backend = .audiounit
        #expect(RetroLCDFormatting.headerLeft(i) == "APPLE AUDIO UNIT")
        i.backend = .coremidi
        #expect(RetroLCDFormatting.headerLeft(i) == "COREMIDI")
        i.backend = .fluidsynth
        i.soundFontName = nil
        #expect(RetroLCDFormatting.headerLeft(i) == "FLUIDSYNTH")
        i.embeddedDLSOnTop = true
        #expect(RetroLCDFormatting.headerLeft(i) == "FLUIDSYNTH · EMBEDDED DLS")
    }

    @Test func play5IsNotReportedAsGM() {
        var input = song([.gm1])
        input.formatDescription = "PLAY5/Type 1"
        input.container = .play5
        #expect(RetroLCDFormatting.telemetry(input).standard == "PLAY5")
        #expect(RetroLCDFormatting.detectedStandardName(input) == "PLAY5")
    }

    @Test func standardsGM_GM2_XG() {
        #expect(RetroLCDFormatting.standardName(song([.gm1])) == "GM")
        #expect(RetroLCDFormatting.standardName(song([.gm1, .gm2])) == "GM2")
        #expect(RetroLCDFormatting.standardName(song([.gm1, .xg])) == "XG")
        #expect(RetroLCDFormatting.standardName(song([.gm2, .gs, .gm1])) == "GS")
        #expect(RetroLCDFormatting.standardName(song([.gs, .mt32])) == "MT-32")
        #expect(RetroLCDFormatting.standardName(song([])) == nil)
        #expect(RetroLCDFormatting.lines(song([])).statusBPM == "STD -- · 112 BPM")
    }

    @Test func lockOverridesAndShowsLock() {
        var i = song([.mt32])
        i.standardOverride = .gs
        let l = RetroLCDFormatting.lines(i)
        #expect(l.subtitle.hasPrefix("STD GS (LOCK)"))
        #expect(l.headerRight == "SMF TYPE 1 · 16CH · 48kHz · LOCK")
        #expect(l.statusBPM == "STD GS · 112 BPM")
    }

    @Test func songStandardShowsSongAndDetected() {
        var i = song([.gm1])
        i.standardOverride = .gs  // global lock
        i.songStandard = .mt32  // this song's own choice wins
        let l = RetroLCDFormatting.lines(i)
        let t = RetroLCDFormatting.telemetry(i)
        #expect(l.subtitle.hasPrefix("STD MT-32 (SONG) · DET GM"))
        #expect(l.headerRight == "SMF TYPE 1 · 16CH · 48kHz · SONG")
        #expect(t.standardMode == "SONG")
        #expect(t.standard == "MT-32")
        #expect(l.statusBPM.hasPrefix("STD MT-32"))
    }

    @Test func scaledBPM() {
        var i = song()
        i.bpm = 112
        i.tempoScale = 1.25
        #expect(RetroLCDFormatting.statusBPM(i) == "STD GS · 140 BPM (1.25×)")
        i.tempoScale = 0.5
        #expect(RetroLCDFormatting.statusBPM(i) == "STD GS ·  56 BPM (0.50×)")
        i.tempoScale = 1.001
        #expect(RetroLCDFormatting.statusBPM(i) == "STD GS · 112 BPM")
        i.bpm = nil
        #expect(RetroLCDFormatting.statusBPM(i) == "STD GS · --- BPM")
    }

    @Test func volumeAndStates() {
        var i = song()
        i.masterGainDB = -3.04
        #expect(RetroLCDFormatting.statusVolume(i) == "VOL  -3.0dB · PLAYING")
        i.masterGainDB = -0.01
        #expect(RetroLCDFormatting.statusVolume(i) == "VOL   0.0dB · PLAYING")
        i.state = .paused
        #expect(RetroLCDFormatting.stateName(i) == "PAUSED")
        i.state = .ended
        #expect(RetroLCDFormatting.stateName(i) == "ENDED")
        i.state = .loading
        #expect(RetroLCDFormatting.stateName(i) == "LOADING")
        i.state = .ready
        #expect(RetroLCDFormatting.stateName(i) == "READY")
    }

    @Test func titleFallbacks() {
        var i = song()
        i.songTitle = nil
        #expect(RetroLCDFormatting.title(i) == DesignTokens.Copy.lcdReady)
        i.songTitle = ""
        #expect(RetroLCDFormatting.title(i) == DesignTokens.Copy.lcdReady)
    }

    // MARK: Fixed-width status (no horizontal jitter)

    @Test func voicesFixedWidth() {
        var i = song()
        let expected = [
            0: "VOICES   0 · 16CH", 4: "VOICES   4 · 16CH", 9: "VOICES   9 · 16CH",
            10: "VOICES  10 · 16CH", 99: "VOICES  99 · 16CH", 100: "VOICES 100 · 16CH",
            128: "VOICES 128 · 16CH",
        ]
        for (voices, text) in expected {
            i.voices = voices
            #expect(RetroLCDFormatting.statusVoices(i) == text)
            #expect(RetroLCDFormatting.statusVoices(i).count == 17)
        }
        i.voices = 128
        i.channelCount = 3
        #expect(RetroLCDFormatting.statusVoices(i) == "VOICES 128 ·  3CH")
        #expect(RetroLCDFormatting.statusVoices(RetroLCDInput()) == "VOICES   0 ·  0CH")
        #expect(RetroLCDFormatting.statusVoices(RetroLCDInput()).count == 17)
    }

    @Test func bpmFixedWidth() {
        var i = song()
        for bpm in [96.0, 112.0, 60.0, 200.0] {
            i.bpm = bpm
            #expect(RetroLCDFormatting.statusBPM(i).count == "STD GS · 112 BPM".count)
        }
        i.bpm = 96
        #expect(RetroLCDFormatting.statusBPM(i) == "STD GS ·  96 BPM")
        i.bpm = 112
        #expect(RetroLCDFormatting.statusBPM(i) == "STD GS · 112 BPM")
        i.bpm = nil
        #expect(RetroLCDFormatting.statusBPM(i) == "STD GS · --- BPM")
        #expect(RetroLCDFormatting.statusBPM(i).count == "STD GS · 112 BPM".count)
    }

    @Test func volumeFixedWidth() {
        var i = song()
        let expected: [(Double, String)] = [
            (0, "VOL   0.0dB · PLAYING"), (-3, "VOL  -3.0dB · PLAYING"),
            (-12.5, "VOL -12.5dB · PLAYING"),
        ]
        for (db, text) in expected {
            i.masterGainDB = db
            #expect(RetroLCDFormatting.statusVolume(i) == text)
            #expect(RetroLCDFormatting.statusVolume(i).count == 21)
        }
    }
}

@Suite struct RetroLCDTelemetryTests {
    private func song(
        _ standards: [MIDIStandard] = [.gs], override: MIDIStandard? = nil
    ) -> RetroLCDInput {
        var i = RetroLCDInput()
        i.hasSong = true
        i.standards = standards
        i.standardOverride = override
        i.bpm = 112
        i.voices = 9
        i.channelCount = 16
        i.state = .playing
        return i
    }

    @Test func voicesAreAlwaysThreeCharacters() {
        for (n, text) in [(0, "  0"), (9, "  9"), (10, " 10"), (128, "128"), (5000, "999")] {
            var i = song()
            i.voices = n
            let t = RetroLCDFormatting.telemetry(i)
            #expect(t.voices == text)
            #expect(t.voices.count == 3)
        }
    }

    @Test func bpmIsThreeCharactersWithScaleBadge() {
        var i = song()
        i.bpm = 96
        #expect(RetroLCDFormatting.telemetry(i).bpm == " 96")
        i.bpm = 112
        #expect(RetroLCDFormatting.telemetry(i).bpm == "112")
        #expect(RetroLCDFormatting.telemetry(i).tempoScale == nil)
        i.tempoScale = 1.25
        let t = RetroLCDFormatting.telemetry(i)
        #expect(t.bpm == "140")  // real tempo × scale
        #expect(t.tempoScale == "1.25×")
        i.bpm = nil
        #expect(RetroLCDFormatting.telemetry(i).bpm == "---")
        #expect(RetroLCDFormatting.telemetry(i).bpm.count == 3)
        i.bpm = 90
        i.hasSong = false
        #expect(RetroLCDFormatting.telemetry(i).bpm == "---")
    }

    @Test func channelsAreFourCharacters() {
        var i = song()
        i.channelCount = 16
        #expect(RetroLCDFormatting.telemetry(i).channels == "16CH")
        i.channelCount = 0
        #expect(RetroLCDFormatting.telemetry(i).channels == " 0CH")
        i.channelCount = 3
        #expect(RetroLCDFormatting.telemetry(i).channels == " 3CH")
        i.hasSong = false
        i.channelCount = 16
        #expect(RetroLCDFormatting.telemetry(i).channels == " 0CH")
    }

    @Test func volumeIsFiveCharactersWithDBUnit() {
        for (db, text) in [
            (0.0, "  0.0"), (-3.0, " -3.0"), (-12.5, "-12.5"), (6.0, "  6.0"),
            (-0.04, "  0.0"),
        ] {
            var i = song()
            i.masterGainDB = db
            let t = RetroLCDFormatting.telemetry(i)
            #expect(t.volume == text)
            #expect(t.volume.count == 5)
            #expect(t.volumeUnit == "dB")
        }
    }

    @Test func standardAndAutoLock() {
        let cases: [(MIDIStandard, String)] = [
            (.gs, "GS"), (.mt32, "MT-32"), (.xg, "XG"), (.gm2, "GM2"), (.gm1, "GM"),
        ]
        for (standard, name) in cases {
            let auto = RetroLCDFormatting.telemetry(song([standard]))
            #expect(auto.standard == name)
            #expect(auto.standardMode == "AUTO")
            let lock = RetroLCDFormatting.telemetry(song([.gm1], override: standard))
            #expect(lock.standard == name)
            #expect(lock.standardMode == "LOCK")
        }
        let none = RetroLCDFormatting.telemetry(song([]))
        #expect(none.standard == "--")
        let idle = RetroLCDFormatting.telemetry(RetroLCDInput())
        #expect(idle.standard == "--")
        #expect(idle.standardMode == nil)
        #expect(idle.voices == "  0")
        #expect(idle.bpm == "---")
    }

    @Test func statusNames() {
        var i = song()
        i.state = .playing
        #expect(RetroLCDFormatting.telemetry(i).status == "PLAYING")
        i.state = .paused
        #expect(RetroLCDFormatting.telemetry(i).status == "PAUSED")
        i.state = .ended
        #expect(RetroLCDFormatting.telemetry(i).status == "ENDED")
    }
}
