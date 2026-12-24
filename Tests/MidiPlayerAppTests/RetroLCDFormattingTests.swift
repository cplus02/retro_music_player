// SPDX-License-Identifier: GPL-3.0-or-later
// Retro LCD readout: tempo lookup (bpmAt) + pure text formatting.
import Foundation
import MidiEngineCore
import MidiEngineKit
import MidiSequencer
import Testing

@testable import MidiPlayerAppKit

@Suite struct LCDDotRunTests {
    @Test func terminalSharesGlyphsAndPreservesCase() {
        let title = LCDDotRun.terminalRows("11 Guitar EFX Menu")
        #expect(title.count == 2)
        #expect(title.allSatisfy { $0.count == 54 })
        #expect(title != LCDDotRun.terminalRows("11 GUITAR EFX MENU"))
        #expect(LCDDotRun.terminalRows("g").count == 3)
        let mixed = LCDDotRun.terminalRows("音源測試 夜の街 SC-88Pro")
        #expect(mixed.count == 4)
        #expect(mixed.allSatisfy { $0.count == 120 })
        let count = mixed.flatMap(\.unicodeScalars).reduce(0) { $0 + ($1.value - 0x2800).nonzeroBitCount }
        #expect(count == 878)
        #expect(LCDDotRun.terminalRows("🎵").isEmpty)
    }

    @Test func mixedGlyphsUseOnePhysicalGrid() throws {
        for scale: CGFloat in [1, 2] {
            let run = try #require(LCDDotRun("音源測試 夜の街 SC-88Pro", scale: scale))
            let box = run.path.boundingRect
            #expect(box.maxY <= run.height)
            #expect(box.maxX <= run.width)
            let pitch = scale == 2 ? 3 : 2
            var count = 0
            run.path.forEach { element in
                if case .move(let point) = element {
                    count += 1
                    #expect(Int(point.x * scale) % pitch == 0)
                    #expect(Int(point.y * scale) % pitch == 0)
                }
            }
            #expect(count > 500)
        }
    }

    @Test func addingCJKDoesNotChangeEnglishPixels() throws {
        for scale: CGFloat in [1, 2] {
            let english = try #require(LCDDotRun("SC-88Pro", scale: scale))
            let mixed = try #require(LCDDotRun("SC-88Pro 夜の街", scale: scale))
            #expect(english.height == mixed.height)
            func vertices(_ run: LCDDotRun) -> [CGPoint] {
                var result: [CGPoint] = []
                run.path.forEach { element in
                    switch element {
                    case .move(let p), .line(let p):
                        if p.x < english.width { result.append(p) }
                    default: break
                    }
                }
                return result
            }
            let original = vertices(english)
            #expect(!original.isEmpty)
            #expect(original == vertices(mixed))
        }
    }

    @Test func hardwareASCIIAndFallback() throws {
        let title = try #require(LCDDotRun("11 Guitar EFX Menu", scale: 2))
        #expect(title.width == 324)
        #expect(LCDDotRun("SC-88Pro", scale: 2, compact: true)?.width == 72)
        for code in 32...126 {
            #expect(LCDDotRun(String(UnicodeScalar(code)!), scale: 2) != nil)
        }
        #expect(LCDDotRun("音楽🎵", scale: 2) == nil)
        #expect(LCDDotRun(String(repeating: "x", count: 769), scale: 2) == nil)
        // Apply the byte limit before NFC, even when composition would halve the size.
        let oversized = String(repeating: "カ\u{3099}", count: 129)
        #expect(LCDDotRun(oversized, scale: 2) == nil)
        #expect(LCDDotRun.terminalRows(oversized).isEmpty)
    }

    @Test(arguments: [
        ("09 カミガミノヤマ", "09 カミカ\u{3099}ミノヤマ"),
        ("音源測試 パ SC-88Pro", "音源測試 ハ\u{309A} SC-88Pro"),
        (String(repeating: "ガ", count: 48), String(repeating: "カ\u{3099}", count: 48)),
    ])
    func canonicalKatakanaUsesIdenticalDots(composed: String, decomposed: String) throws {
        #expect(!composed.utf8.elementsEqual(decomposed.utf8))
        let rows = LCDDotRun.terminalRows(composed)
        #expect(!rows.isEmpty)
        #expect(rows == LCDDotRun.terminalRows(decomposed))
        for scale: CGFloat in [1, 2] {
            let lhs = try #require(LCDDotRun(composed, scale: scale))
            let rhs = try #require(LCDDotRun(decomposed, scale: scale))
            #expect(!lhs.path.isEmpty)
            #expect(lhs.path == rhs.path)
            #expect(lhs.width == rhs.width)
            #expect(lhs.height == rhs.height)
        }
    }
}

@Suite(TraditionalChinese()) struct BPMLookupTests {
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

@Suite(TraditionalChinese()) struct RetroLCDFormattingTests {
    private func song(_ standards: [MIDIStandard] = [.gs]) -> RetroLCDInput {
        var i = RetroLCDInput()
        i.hasSong = true
        i.songTitle = "Neon Harbor"
        i.songFileName = "BGM04.MID"
        i.standards = standards
        i.bar = 12
        i.meter = "4/4"
        i.bpm = 112
        i.voices = 14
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
        #expect(l.statusText == "待命")
        #expect(l.standard == "--")
        #expect(l.secondary == "")
        #expect(l.title == DesignTokens.Copy.lcdReady)
        let t = RetroLCDFormatting.telemetry(RetroLCDInput())
        #expect(t.standard == "--")
        #expect(t.bpm == "---")
        #expect(t.bar == "--")
        #expect(t.voices == "  0")
        #expect(t.status == "待命")
    }

    @Test func gsAutoWithoutSysEx() {
        let l = RetroLCDFormatting.lines(song())
        #expect(l.statusText == "播放中")
        #expect(l.standard == "GS")
        #expect(l.secondary == "4/4")
        #expect(l.title == "Neon Harbor")
        let t = RetroLCDFormatting.telemetry(song())
        #expect(t.standard == "GS")
        #expect(t.bpm == "112")
        #expect(t.bar == "12")
        #expect(t.voices == " 14")
        #expect(t.status == "播放中")
    }

    @Test func gsWithSysExDisplay() {
        var i = song()
        i.lcdText = "NEON HARBOR"
        i.displaySource = .sc
        let l = RetroLCDFormatting.lines(i)
        #expect(l.title == "NEON HARBOR")
        #expect(l.secondary == "4/4 · SysEx")
    }

    @Test func mt32SysExSource() {
        var i = song([.mt32])
        i.lcdText = "K2TEST"
        i.displaySource = .mt32
        #expect(RetroLCDFormatting.secondaryInfo(i) == "4/4 · SysEx")
        i.displaySource = nil
        #expect(RetroLCDFormatting.secondaryInfo(i) == "4/4")
    }

    @Test func customTimbresMarker() {
        var i = song([.mt32])
        #expect(RetroLCDFormatting.secondaryInfo(i) == "4/4")
        i.isMT32CustomTimbres = true
        #expect(RetroLCDFormatting.secondaryInfo(i) == "4/4 · 自訂音色")
        i.hasSong = false
        #expect(RetroLCDFormatting.secondaryInfo(i) == "")
    }

    @Test func mt32FallbackMappingMarker() {
        var i = song([.mt32])
        i.romReport = .active(mt32Info(.cm32l))
        #expect(RetroLCDFormatting.secondaryInfo(i) == "4/4")
        i.romReport = .fallbackMapping(requestedMachineID: nil)
        #expect(RetroLCDFormatting.secondaryInfo(i) == "4/4 · 降級映射")
        #expect(RetroLCDFormatting.lines(i).standard == "MT-32")
    }

    @Test func sourceTracksDeviceWithoutChangingSongStandard() {
        var i = song()
        for name in ["SC-88Pro", "SC-8850", "FluidSynth"] {
            i.source = name
            let lines = RetroLCDFormatting.lines(i)
            #expect(lines.standard == "GS")
            #expect(lines.source == name)
            #expect(lines.secondary == "4/4")
        }
        i.hasSong = false
        #expect(RetroLCDFormatting.lines(i).source == nil)
    }

    @Test func noEngineOrSoundFontNamesLeak() {
        // Whatever the input carries, the panel text must stay free of
        // engine names, SoundFont names and engineering readouts.
        let banned = [
            "FluidSynth", "FLUIDSYNTH", "ADLMIDI", "GeneralUser", "48kHz",
            "TYPE 1", "TYPE 0", "CH", "VOL", "OPNA", "COREMIDI", "AUDIO UNIT",
        ]
        for standards in [[MIDIStandard.gs], [.mt32], [.gm1], []] as [[MIDIStandard]] {
            var i = song(standards)
            i.romReport = .active(mt32Info(.unknown, id: "custom"))
            let l = RetroLCDFormatting.lines(i)
            let t = RetroLCDFormatting.telemetry(i)
            let all = [l.statusText, l.standard, l.secondary, l.title,
                       t.standard, t.bpm, t.bar, t.voices, t.status]
                .joined(separator: " ")
            for word in banned {
                #expect(!all.contains(word))
            }
        }
    }

    @Test func play5IsNotReportedAsGM() {
        var input = song([.gm1])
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
        #expect(RetroLCDFormatting.lines(song([])).standard == "--")
    }

    @Test func lockAndSongOverridesWin() {
        var i = song([.mt32])
        i.standardOverride = .gs
        #expect(RetroLCDFormatting.lines(i).standard == "GS")
        i.songStandard = .mt32
        let t = RetroLCDFormatting.telemetry(i)
        #expect(t.standard == "MT-32")
    }

    @Test func scaledBPM() {
        var i = song()
        i.bpm = 112
        i.tempoScale = 1.25
        #expect(RetroLCDFormatting.telemetry(i).bpm == "140")
        #expect(RetroLCDFormatting.telemetry(i).tempoScale == "1.25×")
        i.tempoScale = 0.5
        #expect(RetroLCDFormatting.telemetry(i).bpm == " 56")
        i.tempoScale = 1.001
        #expect(RetroLCDFormatting.telemetry(i).bpm == "112")
        #expect(RetroLCDFormatting.telemetry(i).tempoScale == nil)
        i.bpm = nil
        #expect(RetroLCDFormatting.telemetry(i).bpm == "---")
    }

    @Test func chineseStates() {
        var i = song()
        i.state = .playing
        #expect(RetroLCDFormatting.statusText(i) == "播放中")
        i.state = .paused
        #expect(RetroLCDFormatting.statusText(i) == "已暫停")
        i.state = .idle
        #expect(RetroLCDFormatting.statusText(i) == "待命")
        i.state = .ready
        #expect(RetroLCDFormatting.statusText(i) == "待命")
        i.state = .ended
        #expect(RetroLCDFormatting.statusText(i) == "已結束")
        i.state = .loading
        #expect(RetroLCDFormatting.statusText(i) == "載入中")
        i.state = .failed(.cancelled)
        #expect(RetroLCDFormatting.statusText(i) == "無法播放")
        i.hasSong = false
        i.state = .playing
        #expect(RetroLCDFormatting.statusText(i) == "待命")
    }

    @Test func titleFallbacks() {
        var i = song()
        i.songTitle = nil
        #expect(RetroLCDFormatting.title(i) == DesignTokens.Copy.lcdReady)
        i.songTitle = ""
        #expect(RetroLCDFormatting.title(i) == DesignTokens.Copy.lcdReady)
    }

    // MARK: Fixed-width fields (no horizontal jitter)

    @Test func voicesFixedWidth() {
        var i = song()
        for (n, text) in [(0, "  0"), (9, "  9"), (10, " 10"), (128, "128"), (5000, "999")] {
            i.voices = n
            let t = RetroLCDFormatting.telemetry(i)
            #expect(t.voices == text)
            #expect(t.voices.count == 3)
        }
        i.hasSong = false
        #expect(RetroLCDFormatting.telemetry(i).voices == "  0")
    }

    @Test func bpmFixedWidth() {
        var i = song()
        for bpm in [96.0, 112.0, 60.0, 200.0] {
            i.bpm = bpm
            #expect(RetroLCDFormatting.telemetry(i).bpm.count == 3)
        }
        i.bpm = 96
        #expect(RetroLCDFormatting.telemetry(i).bpm == " 96")
        i.bpm = 112
        #expect(RetroLCDFormatting.telemetry(i).bpm == "112")
        i.bpm = nil
        #expect(RetroLCDFormatting.telemetry(i).bpm == "---")
    }

    @Test func barReadout() {
        var i = song()
        #expect(RetroLCDFormatting.telemetry(i).bar == "12")
        i.bar = nil
        #expect(RetroLCDFormatting.telemetry(i).bar == "--")
        i.bar = 47
        #expect(RetroLCDFormatting.telemetry(i).bar == "47")
        i.hasSong = false
        #expect(RetroLCDFormatting.telemetry(i).bar == "--")
    }
}

@Suite(TraditionalChinese()) struct RetroLCDTelemetryTests {
    private func song(
        _ standards: [MIDIStandard] = [.gs], override: MIDIStandard? = nil
    ) -> RetroLCDInput {
        var i = RetroLCDInput()
        i.hasSong = true
        i.standards = standards
        i.standardOverride = override
        i.bpm = 112
        i.voices = 9
        i.state = .playing
        return i
    }

    @Test func standardVocabulary() {
        let cases: [(MIDIStandard, String)] = [
            (.gs, "GS"), (.mt32, "MT-32"), (.xg, "XG"), (.gm2, "GM2"), (.gm1, "GM"),
        ]
        for (standard, name) in cases {
            #expect(RetroLCDFormatting.telemetry(song([standard])).standard == name)
            #expect(RetroLCDFormatting.telemetry(song([.gm1], override: standard)).standard == name)
        }
        #expect(RetroLCDFormatting.telemetry(song([])).standard == "--")
        #expect(RetroLCDFormatting.telemetry(RetroLCDInput()).standard == "--")
    }

    @Test func statusNamesAreChinese() {
        var i = song()
        i.state = .playing
        #expect(RetroLCDFormatting.telemetry(i).status == "播放中")
        i.state = .paused
        #expect(RetroLCDFormatting.telemetry(i).status == "已暫停")
        i.state = .ended
        #expect(RetroLCDFormatting.telemetry(i).status == "已結束")
    }
}

@Test func lcdFlagsRequireSong() {
    var input = RetroLCDInput()
    input.state = .playing
    input.isMT32CustomTimbres = true
    let empty = RetroLCDFormatting.telemetry(input)
    #expect(empty.state == .idle)
    #expect(!empty.isMT32CustomTimbres)
    input.hasSong = true
    let active = RetroLCDFormatting.telemetry(input)
    #expect(active.state == .playing)
    #expect(active.isMT32CustomTimbres)
}
