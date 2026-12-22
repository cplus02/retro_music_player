// SPDX-License-Identifier: GPL-3.0-or-later
// Pure tests for the batched score paths (ScorePass layering + ScoreProjection).
import Foundation
import MidiEngineKit
import MidiSequencer
import SwiftUI
import Testing

@testable import MidiPlayerAppKit

@Suite @MainActor struct ScoreProjectionTests {
    private typealias S = DesignTokens.Score
    private let size = CGSize(width: 600, height: 400)

    /// Two parts (Ch 1 melodic / Ch 10 drums) on port 1 with one-second
    /// measures, matching the `ScoreAndListeningTests` fixture style.
    private func segment(
        bars: Int = 12, notes: [(start: Double, end: Double, pitch: UInt8, channel: UInt8)]
    ) -> ScoreTimelineSnapshot.Segment {
        let parts = [UInt8(0), 9].map { ch -> ScorePart in
            let drum = ch == 9
            return ScorePart(
                backend: 0, destPort: 0, destChannel: ch, isDrum: drum, program: drum ? 40 : 70,
                bankMSB: nil, bankLSB: nil, presetName: "Test",
                family: drum ? .percussion : .woodwind, clef: drum ? .percussion : .treble,
                lowPitch: 63, highPitch: 63, noteCount: 1)
        }
        var buckets: [[MidiSequencer.ScoreNoteSpan]] = Array(repeating: [], count: bars)
        for n in notes {
            buckets[min(bars - 1, max(0, Int(n.start)))].append(
                ScoreNoteSpan(
                    backend: 0, destPort: 0, destChannel: n.channel, pitch: n.pitch,
                    isDrum: n.channel == 9, startTick: UInt32(n.start * 480),
                    endTick: UInt32(n.end * 480), startSeconds: n.start, endSeconds: n.end))
        }
        return .init(
            index: 0,
            timeline: .init(
                parts: parts, notesByMeasure: buckets, totalMeasures: bars, timeSigChanges: []),
            measures: (0...bars).map { .init(tick: UInt32($0 * 480), seconds: Double($0)) })
    }

    private func paths(
        _ segment: ScoreTimelineSnapshot.Segment, now: Double, center: Double,
        pass: ScorePass = .all, zoom: CGFloat = 1, playing: Bool = true,
        muted: Set<UInt16> = [], clip: CGRect = .null
    ) -> ScoreNotePaths {
        let layout = ScoreLayoutModel(segment: segment)
        let states = layout.rows.map {
            StaffState($0, playing: playing, mutedSources: muted, soloedSources: [], sources: [])
        }
        return ScoreProjection(
            layout: layout, states: states, clip: clip, zoom: zoom, transpose: 0
        ).paths(size: size, now: now, center: center, pass: pass)
    }

    @Test func motionMatchesTheDisplayTargetAndStopsAtSongEnd() throws {
        let motion = ScoreMotion(now: 1, target: 100, zoom: 2, rate: 0.5, duration: 1.1)
        let animation = try #require(motion.animation(at: 99.99))
        let from = try #require(animation.fromValue as? Double)
        let to = try #require(animation.toValue as? Double)
        #expect(abs(from - 0.92) < 0.0001)
        #expect(abs(to + 18.4) < 0.0001)
        #expect(abs(animation.duration - 0.21) < 0.0001)
        #expect(animation.fillMode == .both)
        #expect(motion.animation(at: 100.3) == nil)
        #expect(motion.displacement(from: 0.5) == -92)
    }

    @Test func fastScrollCannotPassThePredrawnNotes() throws {
        let motion = ScoreMotion(now: 2.4, target: 10, zoom: 2, rate: 4, duration: 60)
        let animation = try #require(motion.animation(at: 10))
        let end = try #require(animation.toValue as? Double)
        #expect(abs(end) <= ScoreMotion.lead * motion.density)
        let preferred = try #require(animation.preferredFrameRateRange.preferred)
        #expect(preferred >= 60)
        // At 2x this note is in a measure beyond the current right edge.
        let seg = segment(notes: [(3.6, 3.8, 63, 0)])
        let cached = paths(seg, now: 2.0, center: 2.0, pass: .stable(2), zoom: 2)
        #expect(!cached.future.isEmpty)
        #expect(paths(seg, now: 2.0, center: 2.0, zoom: 2).future.isEmpty)
    }

    @Test func sharedMotionKeepsRulerAndNotesAlignedAfterSeek() throws {
        let view = ScoreLayerView(frame: CGRect(origin: .zero, size: size))
        for time in [8.0, 8.033, 1.0, 45.0] {
            let motion = ScoreMotion(
                now: time, target: CACurrentMediaTime(), zoom: 1, rate: 1, duration: 60)
            view.update(size: size, width: 228, motion: motion) {}
            let a = try #require(
                view.scrolling.animation(forKey: "scoreScroll") as? CABasicAnimation)
            #expect(a.keyPath == "transform.translation.x")
            #expect(view.scrolling.animationKeys()?.count == 1)
            #expect(view.viewport.masksToBounds)
            #expect(view.hitTest(.zero) == nil)
            #expect(view.scrolling.frame.minX == -S.start)
            #expect(abs((a.toValue as? Double ?? 0) + 0.55 * S.pointsPerSecond) < 0.001)
        }
        let stopped = ScoreMotion(
            now: 45, target: CACurrentMediaTime(), zoom: 1, rate: 0, duration: 60)
        view.update(size: size, width: 228, motion: stopped) {}
        #expect(view.scrolling.animationKeys()?.isEmpty != false)
    }

    @Test func matchingRulerAndStaffReuseLayersAndInvalidateOnChanges() throws {
        let layout = ScoreLayoutModel(
            segment: segment(notes: [(2.0, 2.5, 63, 0), (3.0, 3.5, 63, 0)]))
        let states = layout.rows.map {
            StaffState($0, playing: true, mutedSources: [], soloedSources: [], sources: [])
        }
        let staff = ScoreNotationSurface.Surface(frame: CGRect(origin: .zero, size: size))
        let rulerSize = CGSize(width: size.width - S.controls, height: 26)
        let ruler = ScoreRulerSurface.Surface(frame: CGRect(origin: .zero, size: rulerSize))
        var env = EnvironmentValues()
        env.displayScale = 2
        func render(_ now: Double, version: Int = 1, zoom: CGFloat = 1) {
            let motion = ScoreMotion(
                now: now, target: CACurrentMediaTime(), zoom: zoom, rate: 1, duration: 12)
            let p = ScoreProjection(
                layout: layout, states: states, clip: .null, zoom: zoom, transpose: 0)
            ScoreNotationSurface(projection: p, version: version, motion: motion, size: size)
                .render(in: staff, environment: env)
            ScoreRulerSurface(
                layout: layout, version: version, motion: motion, size: rulerSize, loops: [1...4]
            )
            .render(in: ruler, environment: env)
        }
        render(2.2)
        let count = staff.scrolling.sublayers?.count
        let ink = try #require(staff.changing.first { $0.path?.isEmpty == false })
        #expect(ink.contentsScale == 2)
        // On macOS the flipped host positions the sublayers, not the ink.
        // Shape content must match the top-down Canvas, text stays upright.
        for layer in staff.stable + staff.changing + staff.bars {
            #expect(layer.affineTransform().d == -1)
            #expect(layer.frame.minY == 0 && layer.frame.height == size.height)
        }
        let ticks = try #require(ruler.scrolling.sublayers?.last as? CAShapeLayer)
        #expect(ticks.affineTransform().d == -1)
        let text = try #require(ruler.scrolling.sublayers?.compactMap { $0 as? CATextLayer }.first)
        #expect(text.affineTransform().isIdentity)
        #expect(staff.stable.contains { $0.path?.isEmpty == false })
        #expect(staff.scrolling.animation(forKey: "scoreScroll") != nil)
        #expect(ruler.scrolling.animation(forKey: "scoreScroll") != nil)
        #expect(staff.viewport.frame.width == ruler.viewport.frame.width)
        render(2.23)
        #expect(staff.anchor == 2.2 && ruler.anchor == 2.2)
        let shift = staff.stable[0].frame.minX
        #expect(abs(shift + 0.03 * S.pointsPerSecond) < 0.001)
        #expect(abs(shift - ruler.scrolling.frame.minX - S.start) < 0.001)
        render(2.24, version: 2)
        #expect(staff.anchor == 2.24 && ruler.anchor == 2.24)
        env.displayScale = 1
        env.colorScheme = .dark
        render(2.25, version: 2, zoom: 2)
        #expect(ink.contentsScale == 1 && staff.anchor == 2.25)
        let longLoop = ScoreMotion(now: 8, target: CACurrentMediaTime(), zoom: 2, rate: 1, duration: 3600)
        ScoreRulerSurface(layout: layout, version: 3, motion: longLoop, size: rulerSize, loops: [0...3600])
            .render(in: ruler, environment: env)
        let strip = try #require(ruler.scrolling.sublayers?.first)
        #expect(strip.bounds.width <= ruler.viewport.bounds.width + 4 * longLoop.density)
        render(8.0)
        #expect(staff.changing.allSatisfy { $0.path == nil })
        #expect(staff.stable.allSatisfy { $0.path == nil })
        #expect(staff.scrolling.sublayers?.count == count)
        let cursor = staff.pointer.frame.midX
        let expected = staff.viewport.bounds.width * S.cursor
        #expect(abs(cursor - expected) < 0.0001, "cursor \(cursor), expected \(expected)")
    }

    @Test func passPartitionAtWindowEdges() {
        let b = 4.0
        let stable = ScorePass.stable(b)
        let changing = ScorePass.changing(b)
        // Half-open window [b, b+1): touching either edge stays outside.
        #expect(stable.includes(start: 3.5, end: b))
        #expect(stable.includes(start: b + 1, end: b + 1.5))
        #expect(!stable.includes(start: b, end: b + 0.4))
        #expect(!stable.includes(start: 3.9, end: b + 0.01))
        #expect(changing.includes(start: 3.9, end: b + 0.01))
        #expect(!changing.includes(start: 3.5, end: b))
        // Exactly one layer holds any given note.
        for (start, end) in [(2.0, 3.0), (3.9, 4.1), (4.0, 5.0), (4.9, 5.2), (5.0, 6.0)] {
            let inStable = stable.includes(start: start, end: end)
            #expect(inStable != changing.includes(start: start, end: end))
        }
        // Overscan: only the stable layer pre-draws a fringe.
        #expect(ScorePass.all.overscan == 0)
        #expect(stable.overscan == 1)
        #expect(changing.overscan == 0)
        #expect(ScorePass.all.includes(start: 0, end: 1000))
    }

    @Test func pastFutureAndActiveNote() {
        // Real fixture note: D#4 on Ch 1, 2.0 s .. 2.5 s.
        let seg = segment(notes: [(2.0, 2.5, 63, 0)])
        let before = paths(seg, now: 1.0, center: 2.0)
        #expect(!before.future.isEmpty && before.past.isEmpty && before.lit.isEmpty)
        let live = paths(seg, now: 2.2, center: 2.2)
        #expect(!live.lit.isEmpty && live.future.isEmpty && live.past.isEmpty)
        // Lit up to the playhead, dim for the rest of the sounded tail.
        #expect(!live.tailLit.isEmpty && !live.tailDim.isEmpty && live.tailQuiet.isEmpty)
        let after = paths(seg, now: 3.0, center: 2.5)
        #expect(!after.past.isEmpty && after.future.isEmpty && after.lit.isEmpty)
        #expect(!after.tailDim.isEmpty && after.tailLit.isEmpty)
    }

    @Test func pausedSeekAndMuteStayDim() {
        let seg = segment(notes: [(2.0, 2.5, 63, 0)])
        // Seeking onto the note while stopped: nothing lights up.
        let paused = paths(seg, now: 2.2, center: 2.2, playing: false)
        #expect(paused.lit.isEmpty && !paused.future.isEmpty && paused.tailLit.isEmpty)
        // Muted staff: dim ink and quiet tails, never the amber layer.
        let dimPast = paths(seg, now: 3.0, center: 2.5, muted: [0])
        #expect(!dimPast.dimPast.isEmpty && dimPast.past.isEmpty)
        #expect(!dimPast.tailQuiet.isEmpty && dimPast.tailDim.isEmpty)
        let dimFuture = paths(seg, now: 1.0, center: 2.0, muted: [0])
        #expect(!dimFuture.dimFuture.isEmpty && dimFuture.future.isEmpty)
        #expect(paths(seg, now: 2.2, center: 2.2, muted: [0]).lit.isEmpty)
    }

    @Test func clipExcludesRowsOutsideTheViewport() {
        let seg = segment(notes: [(2.0, 2.5, 63, 0)])
        let band = CGRect(x: 0, y: 0, width: 600, height: 120)
        #expect(!paths(seg, now: 3.0, center: 2.5, clip: band).past.isEmpty)
        // Both fixture rows sit at y = 24 / 72, below this band.
        let outside = paths(
            seg, now: 3.0, center: 2.5, clip: CGRect(x: 0, y: 260, width: 600, height: 100))
        #expect(outside.past.isEmpty && outside.lit.isEmpty && outside.tailDim.isEmpty)
    }

    @Test func zoomScalesSpacingAndHidesSharps() {
        let seg = segment(notes: [(2.0, 2.5, 63, 0), (2.4, 2.6, 63, 0)])
        let one = paths(seg, now: 1.0, center: 2.0)
        let two = paths(seg, now: 1.0, center: 2.0, zoom: 2.0)
        let half = paths(seg, now: 1.0, center: 2.0, zoom: 0.5)
        let quarter = paths(seg, now: 1.0, center: 2.0, zoom: 0.25)
        // The 0.4 s gap between the two heads doubles at 2x.
        let doubled = two.future.boundingRect.width - one.future.boundingRect.width
        #expect(abs(doubled - 0.4 * S.pointsPerSecond) < 0.5)
        // Zoom clamps at 0.5, so 25% and 50% render identically.
        #expect(abs(half.future.boundingRect.width - quarter.future.boundingRect.width) < 0.5)
        // At 50% zoom the sharp becomes a white dot inside the head instead.
        let sharp = paths(seg, now: 3.0, center: 2.2)
        #expect(!sharp.accDim.isEmpty && sharp.whiteDot.isEmpty)
        let dotted = paths(seg, now: 3.0, center: 2.2, zoom: 0.5)
        #expect(dotted.accDim.isEmpty && !dotted.whiteDot.isEmpty)
    }

    @Test func longTailSurvivesTheHeadScrollingOff() {
        // Starts left of the viewport (px < S.start) but still runs on screen.
        let seg = segment(notes: [(2.05, 6.0, 63, 0)])
        let out = paths(seg, now: 1.0, center: 3.2)
        #expect(!out.tailDim.isEmpty)
        #expect(out.past.isEmpty && out.future.isEmpty && out.lit.isEmpty)
        #expect(out.tailDim.boundingRect.minX >= S.start - 0.5)
        #expect(out.tailDim.boundingRect.width > 100)
        // The stable layer's one-second overscan pre-draws the head.
        let stable = paths(seg, now: 1.0, center: 3.2, pass: .stable(0.0))
        #expect(!stable.future.isEmpty)
    }

    @Test func heldAcrossMultipleOffscreenMeasures() {
        let seg = segment(notes: [(0.2, 7.0, 63, 0), (1.0, 1.5, 63, 0)])
        let layout = ScoreLayoutModel(segment: seg)
        #expect(Array(layout.noteMeasures(in: 4..<6)) == [0, 4, 5])
        #expect(Array(layout.noteMeasures(in: 7..<9)) == [7, 8])
        let live = paths(seg, now: 5.2, center: 5.2, pass: .changing(5))
        #expect(live.lit.isEmpty && !live.tailLit.isEmpty && !live.tailDim.isEmpty)
        let stable = paths(seg, now: 5.2, center: 5.2, pass: .stable(5))
        #expect(stable.tailLit.isEmpty && stable.tailDim.isEmpty)
    }

    @Test func passLayersSplitAtTheWindowEdge() {
        let b = 4.0
        // A note ending exactly on b stays in the stable layer.
        let ending = segment(notes: [(3.5, b, 63, 0)])
        #expect(!paths(ending, now: 6.0, center: 4.0, pass: .stable(b)).past.isEmpty)
        let changingEnding = paths(ending, now: 6.0, center: 4.0, pass: .changing(b))
        #expect(changingEnding.past.isEmpty && changingEnding.tailDim.isEmpty)
        // A note starting exactly on b+1 stays in the stable layer too.
        let starting = segment(notes: [(b + 1, 5.4, 63, 0)])
        #expect(!paths(starting, now: 6.0, center: 4.0, pass: .stable(b)).past.isEmpty)
        #expect(paths(starting, now: 6.0, center: 4.0, pass: .changing(b)).past.isEmpty)
        // A note overlapping [b, b+1) belongs to the changing layer only.
        let straddling = segment(notes: [(4.1, 4.5, 63, 0)])
        #expect(!paths(straddling, now: 6.0, center: 4.0, pass: .changing(b)).past.isEmpty)
        let stableStraddling = paths(straddling, now: 6.0, center: 4.0, pass: .stable(b))
        #expect(stableStraddling.past.isEmpty && stableStraddling.tailDim.isEmpty)
        // .all ignores the window entirely.
        #expect(!paths(straddling, now: 6.0, center: 4.0).past.isEmpty)
    }
}
