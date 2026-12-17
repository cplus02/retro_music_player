// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiCompat
import MidiSequencer
import Testing

@testable import MidiEngineKit
@testable import MidiPlayerAppKit

@Suite(TraditionalChinese()) struct ScoreAndListeningTests {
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

    @Test func familiesAndClefs() {
        let layout = ScoreLayoutModel(segment: segment(10))
        #expect(
            layout.rows.map(\.family) == Array(repeating: .woodwind, count: 8) + [
                .percussion, .strings,
            ])
        #expect(layout.rows.first?.clef == .treble)
        #expect(layout.rows.last?.clef == .bass)
        #expect(layout.rows[8].clef == .percussion)
        #expect(layout.rows[8].id.label == "Ch 10 · P1")
    }

    @Test func emptyAndPortHeaders() {
        let seg = segment(17)
        #expect(ScoreLayoutModel(segment: seg).rows.count == 17)
        let layout = ScoreLayoutModel(segment: seg, showEmpty: true)
        #expect(layout.rows.count == 32)
        #expect(layout.rows.filter(\.portHeading).map(\.id.port) == [0, 1])
        #expect(ScoreLayoutModel().visible(center: 0, width: 100).isEmpty)
    }

    @Test func density() {
        #expect(ScoreLayoutModel(segment: segment(24)).rowHeight == 48)
        #expect(ScoreLayoutModel(segment: segment(25)).rowHeight == 36)
        #expect(ScoreLayoutModel(segment: segment(40)).drawMeasure(1, around: 4))
        let dense = ScoreLayoutModel(segment: segment(41))
        #expect((0..<10).filter { dense.drawMeasure($0, around: 4) } == [2, 3, 4, 5, 6])
    }

    @Test func slice() {
        let layout = ScoreLayoutModel(segment: segment(1))
        #expect(layout.visible(center: 5, width: 460) == 3..<9)
        #expect(layout.visible(center: 0, width: 460) == 0..<4)
        #expect(layout.visible(center: 12, width: 460) == 10..<12)
        #expect(layout.measure(at: 11.9) == 11)
    }

    @Test func dryPeakScale() {
        #expect(StaffState.meter(0) == 0)
        #expect(StaffState.meter(1) == 1)
        #expect(abs(StaffState.meter(0.01) - 1.0 / 3.0) < 0.0001)
    }

    @Test func voiceLabels() {
        #expect(
            StaffState.voice(4, "弦樂合奏", muted: false, solo: false, quiet: false, sounding: true)
                == "頻道 5，弦樂合奏，演奏中")
        #expect(
            StaffState.voice(4, "鼓", muted: true, solo: false, quiet: true, sounding: true)
                .hasSuffix(
                    "靜音"))
        #expect(
            StaffState.voice(4, "鼓", muted: false, solo: true, quiet: false, sounding: false)
                .hasSuffix(
                    "獨奏，休止"))
    }

    @MainActor @Test func foldAndFallback() {
        let id = StaffID(port: 0, channel: 4)
        #expect(InstrumentInspectorView.routes([(0, 4)], to: id) == nil)
        #expect(InstrumentInspectorView.routes([(0, 4), (1, 6)], to: id) == "來源 P1 Ch 5、P2 Ch 7")
        #expect(InstrumentInspectorView.fallback(nil) == nil)
        let f = PresetFallbackInfo(
            kind: .variationToCapital, requestedCC0: 8, requestedCC32: 1, requestedProgram: 40,
            appliedBank: 0, appliedProgram: 40)
        #expect(InstrumentInspectorView.fallback(f) == "原 Bank 8/1 → 實際 Bank 0")
    }

    @Test func routedSourcePairs() {
        let sources = TelemetryPublisher.decodeSources([0, 4, 1, 4, 127, 15])
        #expect(sources.map(\.port) == [0, 1, 127])
        #expect(sources.map(\.channel) == [4, 4, 15])
        #expect(TelemetryPublisher.decodeSources([]).isEmpty)
    }

    @Test func telemetryCadence() {
        #expect(TelemetryPublisher.cadence(displayActive: true, isPlaying: true) == 30)
        #expect(TelemetryPublisher.cadence(displayActive: false, isPlaying: true) == 5)
        #expect(TelemetryPublisher.cadence(displayActive: true, isPlaying: false) == 5)
        #expect(TelemetryPublisher.cadence(displayActive: false, isPlaying: false) == 5)
    }

    @Test func fullScoreFrameBudget() {
        let seg = segment(64, bars: 1024)
        var checksum = 0
        let elapsed = ContinuousClock().measure {
            for frame in 0..<120 {
                let model = ScoreLayoutModel(segment: seg)
                let visible = model.visible(center: Double(frame + 10), width: 920)
                for bar in visible where model.drawMeasure(bar, around: frame + 10) {
                    for n in seg.timeline.notesByMeasure[bar] {
                        if model.lookup[StaffID(port: n.destPort, channel: n.destChannel)] != nil {
                            checksum += 1
                        }
                    }
                }
            }
        }
        #expect(checksum == 120 * 5 * 64)
        print("64 staffs layout + slice per frame: \(elapsed / 120)")
        #expect(elapsed / 120 < .milliseconds(8))
    }
}
