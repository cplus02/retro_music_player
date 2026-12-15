// SPDX-License-Identifier: GPL-3.0-or-later
// SC-88 style 16-channel MIDI part meter: pure telemetry → dB mapping,
// part ballistics inside SpectrumAnalyzer, SysEx priority + expiry fallback,
// idle/standby content selection.

import Foundation
import MidiAudio
import MidiCompat
import MidiEngineKit
import MidiPlayerAppKit
import Testing

private func snap(
    _ backend: BackendID, port: UInt8 = 0, channel: UInt8, notes: UInt64 = 0,
    volume: UInt8 = 100, peakL: Float = 0, peakR: Float = 0
) -> ChannelTelemetrySnapshot {
    ChannelTelemetrySnapshot(
        key: DestinationKey(backend: backend, destPort: port, destChannel: channel),
        program: 0, bankMSB: 0, bankLSB: 0, isDrum: false,
        activeMaskLo: notes, activeMaskHi: 0, volume: volume, pan: 64,
        reverbSend: 0, chorusSend: 0, pitchBend: 8192, lastFallback: nil,
        peakL: peakL, peakR: peakR, presetName: "", sourceChannels: [])
}

private func dbOf(_ x: Float) -> Float { 20 * log10(x) }

@Suite struct ChannelPartMeterTests {
    @Test func alwaysSixteenEntriesSilentIsNegativeInfinity() {
        let out = ChannelPartMeter.targetDb(snapshots: [])
        #expect(out.count == 16)
        #expect(out.allSatisfy { $0 == -.infinity })
    }

    @Test func fluidSynthUsesIndependentPerChannelPeak() {
        let out = ChannelPartMeter.targetDb(snapshots: [
            snap(.fluidsynth, channel: 0, notes: 1, peakL: 0.5, peakR: 0.1),
            snap(.fluidsynth, channel: 3, notes: 1, peakL: 0.05, peakR: 0.1),
        ])
        #expect(abs(out[0] - dbOf(0.5)) < 0.001)
        #expect(abs(out[3] - dbOf(0.1)) < 0.001)  // max(L,R)
        #expect(out[1] == -.infinity)
        #expect(out[0] > out[3])
    }

    @Test func fluidSynthActiveButTinyPeakKeepsVisibleFloor() {
        let out = ChannelPartMeter.targetDb(snapshots: [
            snap(.fluidsynth, channel: 5, notes: 0b100, peakL: 0, peakR: 0)
        ])
        #expect(out[5] == ChannelPartMeter.activeMinimumDB)
        #expect(SpectrumDSP.cells(db: out[5], floorDB: ChannelPartMeter.floorDB) >= 2)
    }

    @Test func fluidSynthNoNotesIsSilentEvenWithPeakTail() {
        let out = ChannelPartMeter.targetDb(snapshots: [
            snap(.fluidsynth, channel: 2, notes: 0, peakL: 0.3, peakR: 0.3)
        ])
        #expect(out[2] == -.infinity)
    }

    @Test func mixedPeakBackendsAreWeightedByVolumeAndPolyphony() {
        // MT-32: peak 0.5, volume 127 (gain 1), 1 note → 0.55+0.15 = 0.70
        let loud = ChannelPartMeter.targetDb(
            for: snap(.mt32, channel: 1, notes: 1, volume: 127, peakL: 0.5))
        #expect(abs(loud - dbOf(0.5 * 1.0 * 0.70)) < 0.001)
        // low volume is clamped to 0.25 gain; 4 notes → polyphony gain caps at 1
        let quiet = ChannelPartMeter.targetDb(
            for: snap(.adlmidi, channel: 1, notes: 0b1111, volume: 10, peakR: 0.5))
        #expect(abs(quiet - dbOf(0.5 * 0.25 * 1.0)) < 0.001)
        let au = ChannelPartMeter.targetDb(
            for: snap(.audiounit, channel: 1, notes: 1, volume: 64, peakL: 0.4))
        #expect(abs(au - dbOf(0.4 * (64.0 / 127.0) * 0.70)) < 0.01)
        #expect(loud > quiet)
    }

    @Test func mixedPeakBackendsSilentWithoutNotesAndPeak() {
        for backend in [BackendID.mt32, .adlmidi, .audiounit] {
            #expect(ChannelPartMeter.targetDb(for: snap(backend, channel: 0)) == -.infinity)
        }
        // active notes but zero peak → visible floor, not silent
        #expect(
            ChannelPartMeter.targetDb(for: snap(.mt32, channel: 0, notes: 1))
                == ChannelPartMeter.activeMinimumDB)
    }

    @Test func coreMIDIMapsVolumeWhileNotesHeld() {
        let lo = ChannelPartMeter.targetDb(for: snap(.coremidi, channel: 0, notes: 1, volume: 0))
        let hi = ChannelPartMeter.targetDb(for: snap(.coremidi, channel: 0, notes: 1, volume: 127))
        let mid = ChannelPartMeter.targetDb(for: snap(.coremidi, channel: 0, notes: 1, volume: 64))
        #expect(abs(lo - -42) < 0.001)
        #expect(abs(hi - -6) < 0.001)
        #expect(mid > lo && mid < hi)
        #expect(
            ChannelPartMeter.targetDb(for: snap(.coremidi, channel: 0, volume: 127)) == -.infinity)
    }

    @Test func multiPortTakesMaxPerChannelAndIgnoresOutOfRange() {
        let out = ChannelPartMeter.targetDb(snapshots: [
            snap(.fluidsynth, port: 0, channel: 4, notes: 1, peakL: 0.1),
            snap(.fluidsynth, port: 1, channel: 4, notes: 1, peakL: 0.7),
            snap(.fluidsynth, port: 2, channel: 4, notes: 1, peakL: 0.3),
            snap(.fluidsynth, port: 0, channel: 16, notes: 1, peakL: 1),
        ])
        #expect(out.count == 16)
        #expect(abs(out[4] - dbOf(0.7)) < 0.001)
    }

    @Test func ordinaryLevelsLandInTheMiddleOfTheMatrix() {
        func cells(_ db: Float) -> Int {
            SpectrumDSP.cells(db: db, floorDB: ChannelPartMeter.floorDB)
        }
        #expect(cells(dbOf(0.5)) >= 10 && cells(dbOf(0.5)) <= 15)  // loud
        #expect(cells(dbOf(0.05)) >= 4 && cells(dbOf(0.05)) <= 8)  // soft
        #expect(cells(0) == 16)
        #expect(cells(-48) == 0)
    }
}

@Suite struct PartMeterAnalyzerTests {
    private static let all0 = [Float](repeating: 0, count: 16)
    private static let silent = [Float](repeating: -.infinity, count: 16)

    @Test @MainActor func frameDefaultsKeepOldCallersWorking() {
        let f = SpectrumFrame(cells: [Int](repeating: 3, count: 16))
        #expect(f.partCells == [Int](repeating: 0, count: 16))
        #expect(f.partPeaks == [Int](repeating: 0, count: 16))
        #expect(SpectrumFrame.baseline.partCells.allSatisfy { $0 == 0 })
    }

    @Test @MainActor func updateWithoutTimerPublishesAndReleases() {
        let analyzer = SpectrumAnalyzer()  // timer not running (CoreMIDI-like)
        var targets = Self.silent
        targets[2] = 0  // full
        targets[7] = -24  // half of -48…0
        analyzer.updatePartLevels(targetDb: targets, now: 100)
        #expect(analyzer.frame.partCells[2] == 16)
        #expect(analyzer.frame.partCells[7] == 8)
        #expect(analyzer.frame.partCells[0] == 0)
        // release 1.5 dB per step (3 dB per cell), 300 ms peak hold
        analyzer.updatePartLevels(targetDb: Self.silent, now: 100.1)
        analyzer.updatePartLevels(targetDb: Self.silent, now: 100.2)  // -3 dB → one cell
        #expect(analyzer.frame.partCells[2] == 15)
        #expect(analyzer.frame.partPeaks[2] == 16)  // still held (< 300 ms)
        for t in [100.4, 100.5, 100.6] {  // hold expired → peak dot falls
            analyzer.updatePartLevels(targetDb: Self.silent, now: t)
        }
        #expect(analyzer.frame.partPeaks[2] < 16)
        #expect(analyzer.frame.partCells[2] < analyzer.frame.partPeaks[2] + 1)
    }

    @Test @MainActor func wrongCountIsIgnored() {
        let analyzer = SpectrumAnalyzer()
        analyzer.updatePartLevels(targetDb: [0, 0, 0], now: 1)
        #expect(analyzer.frame == .baseline)
    }

    @Test @MainActor func freezeHoldsPartFrameAndBaselineClears() {
        let analyzer = SpectrumAnalyzer()
        analyzer.updatePartLevels(targetDb: Self.all0, now: 100)
        let live = analyzer.frame
        #expect(live.partCells.allSatisfy { $0 == 16 })
        analyzer.freeze()
        analyzer.updatePartLevels(targetDb: Self.silent, now: 101)  // paused: ignored
        #expect(analyzer.frame == live)
        analyzer.toBaseline()
        #expect(analyzer.frame == .baseline)
        // restart is clean: no stale targets/levels
        analyzer.updatePartLevels(targetDb: Self.silent, now: 102)
        #expect(analyzer.frame.partCells.allSatisfy { $0 == 0 })
    }

    @Test @MainActor func clearTransientDropsPartResidue() {
        let analyzer = SpectrumAnalyzer()
        analyzer.updatePartLevels(targetDb: Self.all0, now: 100)
        analyzer.clearTransient()
        analyzer.updatePartLevels(targetDb: Self.silent, now: 100.01)
        #expect(analyzer.frame.partCells.allSatisfy { $0 == 0 })
        #expect(analyzer.frame.partPeaks.allSatisfy { $0 == 0 })
    }

    @Test @MainActor func hardwareHasPriorityThenFallsBackToPartMeters() {
        let analyzer = SpectrumAnalyzer()
        let tap = RealtimePCMTap()
        analyzer.attach(tap: tap)
        analyzer.freeze()  // manual clock
        analyzer.updatePartLevels(targetDb: Self.all0, now: 999)  // stored as target (paused)
        var matrix = DotMatrix16()
        matrix.set(x: 1, y: 1)
        analyzer.showHardware(matrix, now: 1000)
        let mode = DotMatrixView.Mode.hardwareOrPartMeters(hasSong: true)
        #expect(DotMatrixView.content(for: analyzer.frame, mode: mode) == .hardware)
        analyzer.analyzeOnce(now: 1000.5)  // inside dwell
        #expect(DotMatrixView.content(for: analyzer.frame, mode: mode) == .hardware)
        #expect(analyzer.frame.partCells.contains { $0 > 0 })  // meters keep running underneath
        analyzer.analyzeOnce(now: 1000 + hardwareDotDwellSeconds + 0.01)  // expired
        #expect(analyzer.frame.hardware == nil)
        #expect(DotMatrixView.content(for: analyzer.frame, mode: mode) == .partMeters)
        #expect(analyzer.frame.partCells.contains { $0 > 0 })
    }

    @Test func contentPriorityAndStandby() {
        var matrix = DotMatrix16()
        matrix.set(x: 0, y: 0)
        let hw = SpectrumFrame(hardware: matrix)
        let plain = SpectrumFrame()
        #expect(
            DotMatrixView.content(for: hw, mode: .hardwareOrPartMeters(hasSong: false)) == .hardware
        )
        #expect(
            DotMatrixView.content(for: plain, mode: .hardwareOrPartMeters(hasSong: true))
                == .partMeters)
        #expect(
            DotMatrixView.content(for: plain, mode: .hardwareOrPartMeters(hasSong: false))
                == .emblem)
        // legacy modes unchanged
        #expect(DotMatrixView.content(for: plain, mode: .spectrumOrHardware) == .spectrum)
        #expect(DotMatrixView.content(for: plain, mode: .hardwareOrEmblem) == .emblem)
        #expect(DotMatrixView.content(for: hw, mode: .spectrumOrHardware) == .hardware)
    }

    @Test func captionText() {
        #expect(DotMatrixCaption.text(hardware: true, hasSong: true) == "SYSEX DOT")
        #expect(DotMatrixCaption.text(hardware: false, hasSong: true) == "CH 1-16")
        #expect(DotMatrixCaption.text(hardware: false, hasSong: false) == "STANDBY")
    }
}
