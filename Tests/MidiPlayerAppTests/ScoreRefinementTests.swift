// SPDX-License-Identifier: GPL-3.0-or-later
// Wave B refinement pure-function tests (drums / octave / zoom / sharps).
import AppKit
import Foundation
import SwiftUI
import MidiEngineKit
import MidiSequencer
import Testing

@testable import MidiPlayerAppKit

@Suite struct ScoreRefinementTests {
    @MainActor @Test func scoreBadgesFit() {
        typealias S = DesignTokens.Score
        let available = S.nameWidth - S.voiceLampSlotWidth - DesignTokens.space4 - 6
        for custom in [false, true] {
            for effects in [false, true] {
                let view = NSHostingView(rootView: StaffChannelBadges(
                    id: StaffID(port: 15, channel: 15), custom: custom, effects: effects))
                #expect(view.fittingSize.width <= available)
            }
        }
    }

    private func segment(_ count: Int, bars: Int = 12) -> ScoreTimelineSnapshot.Segment {
        let parts = (0..<count).map { i -> ScorePart in
            let drum = i % 16 == 9
            let pitch: UInt8 = i == 0 ? 43 : 70
            return ScorePart(
                backend: 0, destPort: UInt8(i / 16), destChannel: UInt8(i % 16), isDrum: drum,
                program: i == 0 ? 40 : 70, bankMSB: nil, bankLSB: nil, presetName: "Test",
                family: i == 0 ? .strings : .woodwind, clef: pitch < 60 ? .bass : .treble,
                lowPitch: pitch,
                highPitch: pitch, noteCount: 1)
        }
        let buckets = (0..<bars).map { i in
            parts.map { p in
                ScoreNoteSpan(
                    backend: 0, destPort: p.destPort, destChannel: p.destChannel, pitch: p.lowPitch,
                    isDrum: p.isDrum, startTick: UInt32(i * 480), endTick: UInt32(i * 480 + 120),
                    startSeconds: Double(i), endSeconds: Double(i) + 0.25)
            }
        }
        return .init(
            index: 0,
            timeline: .init(
                parts: parts, notesByMeasure: buckets, totalMeasures: bars, timeSigChanges: []),
            measures: (0...bars).map { .init(tick: UInt32($0 * 480), seconds: Double($0)) })
    }

    @Test func drumNotationTable() {
        let drum = ScoreLayoutModel.drumNotation
        #expect(drum(35).position == -3 && drum(35).head == .filled)
        #expect(drum(36).position == -3 && drum(36).head == .filled)
        #expect(drum(38).position == 1 && drum(38).head == .filled)
        #expect(drum(40).position == 1 && drum(40).head == .filled)
        #expect(drum(37).position == 1 && drum(37).head == .x)
        #expect(drum(41).position == -1 && drum(41).head == .filled)
        #expect(drum(43).position == -1 && drum(43).head == .filled)
        #expect(drum(45).position == 2 && drum(45).head == .filled)
        #expect(drum(47).position == 2 && drum(47).head == .filled)
        #expect(drum(48).position == 3 && drum(48).head == .filled)
        #expect(drum(50).position == 3 && drum(50).head == .filled)
        #expect(drum(42).position == 5 && drum(42).head == .x)
        #expect(drum(46).position == 5 && drum(46).head == .xCircle)
        #expect(drum(44).position == -5 && drum(44).head == .x)
        #expect(drum(51).position == 4 && drum(51).head == .x)
        #expect(drum(59).position == 4 && drum(59).head == .x)
        #expect(drum(53).position == 4 && drum(53).head == .diamond)
        for p in [49, 52, 55, 57] as [UInt8] {
            #expect(drum(p).position == 6 && drum(p).head == .x)
        }
        #expect(drum(56).position == 3 && drum(56).head == .triangle)
        #expect(drum(54).position == 5 && drum(54).head == .triangle)
        #expect(drum(60).position == 0 && drum(60).head == .dot)
        #expect(drum(0).position == 0 && drum(0).head == .dot)
        #expect(drum(127).position == 0 && drum(127).head == .dot)
    }

    @Test func octaveMarks() {
        #expect(
            ScoreLayoutModel.octaveShift(
                lowPitch: 70, highPitch: 70, clef: .treble, isDrum: false) == 0)
        #expect(
            ScoreLayoutModel.octaveMark(
                lowPitch: 70, highPitch: 70, clef: .treble, isDrum: false) == nil)
        #expect(
            ScoreLayoutModel.octaveShift(
                lowPitch: 84, highPitch: 84, clef: .treble, isDrum: false) == 0)
        #expect(
            ScoreLayoutModel.octaveShift(
                lowPitch: 85, highPitch: 85, clef: .treble, isDrum: false) == -1)
        #expect(
            ScoreLayoutModel.octaveMark(
                lowPitch: 80, highPitch: 90, clef: .treble, isDrum: false) == "8va")
        #expect(
            ScoreLayoutModel.octaveShift(
                lowPitch: 96, highPitch: 96, clef: .treble, isDrum: false) == -1)
        #expect(
            ScoreLayoutModel.octaveShift(
                lowPitch: 97, highPitch: 97, clef: .treble, isDrum: false) == -2)
        #expect(
            ScoreLayoutModel.octaveMark(
                lowPitch: 97, highPitch: 99, clef: .treble, isDrum: false) == "15ma")
        #expect(
            ScoreLayoutModel.octaveShift(
                lowPitch: 40, highPitch: 40, clef: .bass, isDrum: false) == 0)
        #expect(
            ScoreLayoutModel.octaveShift(
                lowPitch: 36, highPitch: 36, clef: .bass, isDrum: false) == 0)
        #expect(
            ScoreLayoutModel.octaveShift(
                lowPitch: 30, highPitch: 30, clef: .bass, isDrum: false) == 1)
        #expect(
            ScoreLayoutModel.octaveMark(
                lowPitch: 24, highPitch: 32, clef: .bass, isDrum: false) == "8vb")
        // Drums and percussion clefs never transpose.
        #expect(
            ScoreLayoutModel.octaveShift(
                lowPitch: 100, highPitch: 100, clef: .treble, isDrum: true) == 0)
        #expect(
            ScoreLayoutModel.octaveMark(
                lowPitch: 100, highPitch: 100, clef: .treble, isDrum: true) == nil)
        #expect(
            ScoreLayoutModel.octaveShift(
                lowPitch: 100, highPitch: 100, clef: .percussion, isDrum: false) == 0)
    }

    @Test func zoomedVisibleRanges() {
        let layout = ScoreLayoutModel(segment: segment(1))
        // Default parameter keeps the legacy call working.
        #expect(
            layout.visible(center: 5, width: 460)
                == layout.visible(
                    center: 5, width: 460, zoom: 1.0))
        #expect(layout.visible(center: 5, width: 460) == 3..<9)
        let half = layout.visible(center: 5, width: 460, zoom: 0.5)
        let full = layout.visible(center: 5, width: 460, zoom: 1.0)
        let double = layout.visible(center: 5, width: 460, zoom: 2.0)
        #expect(half.count >= full.count && full.count >= double.count)
        #expect(half.lowerBound <= full.lowerBound && half.upperBound >= full.upperBound)
        #expect(double.lowerBound >= full.lowerBound && double.upperBound <= full.upperBound)
    }

    @Test @MainActor func scoreZoomPersistsSnapped() {
        let name = "midi-player-test-zoom-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let defaults = UserDefaults(suiteName: name)!
        let store = SettingsStore(defaults: defaults)
        #expect(store.scoreZoom == 1.0)
        store.scoreZoom = 0.5
        #expect(store.scoreZoom == 0.5)
        store.scoreZoom = 2.0
        #expect(SettingsStore(defaults: defaults).scoreZoom == 2.0)
        store.scoreZoom = 0.7  // snaps to nearest step
        #expect(store.scoreZoom == 0.5)
        store.scoreZoom = 1.8
        #expect(store.scoreZoom == 2.0)
        #expect(ScoreNavigation.snapped(0.4) == 0.5)
        #expect(ScoreNavigation.snapped(1.2) == 1.0)
        #expect(ScoreNavigation.snapped(10) == 2.0)
    }

    @Test func transposedSharpFollowsSoundingPitch() {
        // C (60) transposed +1 sounds as C# and must carry a sharp, matching
        // the already-transposed head position in Notation.draw.
        let sounding = 60 + 1
        #expect(ScoreLayoutModel.needsSharp(pitch: UInt8(sounding), isDrum: false))
        #expect(
            ScoreLayoutModel.showsSharp(
                pitch: UInt8(sounding), isDrum: false, compact: false, zoom: 1.0))
        #expect(!ScoreLayoutModel.needsSharp(pitch: 60, isDrum: false))
    }

    @Test func sharpRules() {
        // needsSharp: black keys only, drums excluded.
        for p in [61, 63, 66, 68, 70] as [UInt8] {
            #expect(ScoreLayoutModel.needsSharp(pitch: p, isDrum: false))
            #expect(!ScoreLayoutModel.needsSharp(pitch: p, isDrum: true))
        }
        for p in [60, 62, 64, 65, 67, 69, 71] as [UInt8] {
            #expect(!ScoreLayoutModel.needsSharp(pitch: p, isDrum: false))
        }
        // showsSharp: hidden in compact mode or at/below 50% zoom.
        #expect(ScoreLayoutModel.showsSharp(pitch: 61, isDrum: false, compact: false, zoom: 1.0))
        #expect(ScoreLayoutModel.showsSharp(pitch: 61, isDrum: false, compact: false, zoom: 2.0))
        #expect(!ScoreLayoutModel.showsSharp(pitch: 61, isDrum: false, compact: true, zoom: 1.0))
        #expect(!ScoreLayoutModel.showsSharp(pitch: 61, isDrum: false, compact: false, zoom: 0.5))
        #expect(!ScoreLayoutModel.showsSharp(pitch: 61, isDrum: false, compact: true, zoom: 0.5))
        #expect(!ScoreLayoutModel.showsSharp(pitch: 60, isDrum: false, compact: false, zoom: 1.0))
        #expect(!ScoreLayoutModel.showsSharp(pitch: 61, isDrum: true, compact: false, zoom: 1.0))
    }
}
