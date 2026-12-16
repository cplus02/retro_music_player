// SPDX-License-Identifier: GPL-3.0-or-later
// 16x16 retro LCD dot-matrix animations: frame geometry, beat mapping,
// bass pulse mapping, content priority, click-cycle order.

import Foundation
import MidiAudio
import MidiCompat
import MidiEngineKit
import MidiPlayerAppKit
import Testing

@Suite(TraditionalChinese()) struct DotMatrixAnimationsTests {
    @Test func everyFrameIsExactlySixteenBySixteenAndNotEmpty() {
        for style in DotMatrixAnimationStyle.allCases {
            #expect(!style.frames.isEmpty)
            for (index, rows) in style.frames.enumerated() {
                #expect(rows.count == 16, "\(style) frame \(index) rows")
                for row in rows { #expect(row.count == 16, "\(style) frame \(index) row width") }
                let lit = rows.joined().filter { $0 == "#" }.count
                #expect(lit > 0, "\(style) frame \(index) is empty")
                #expect(rows.joined().allSatisfy { $0 == "#" || $0 == "." })
            }
        }
    }

    @Test func frameCountsMatchSpec() {
        #expect(DotMatrixAnimationStyle.bouncingNote.frameCount == 6)
        #expect(DotMatrixAnimationStyle.cassette.frameCount == 4)
        #expect(DotMatrixAnimationStyle.pulseSpeaker.frameCount == 4)
        #expect(DotMatrixAnimationStyle.miniPiano.frameCount == 6)
        #expect(DotMatrixAnimationStyle.retroWave.frameCount == 6)
    }

    @Test func consecutiveFramesDiffer() {
        for style in DotMatrixAnimationStyle.allCases {
            let frames = style.frames
            for i in 0..<frames.count {
                #expect(frames[i] != frames[(i + 1) % frames.count], "\(style) frame \(i)")
            }
        }
    }

    @Test func beatIndexAdvancesOneFramePerHalfBeatAndWraps() {
        let style = DotMatrixAnimationStyle.bouncingNote
        #expect(style.frameIndex(atBeat: 0) == 0)
        #expect(style.frameIndex(atBeat: 0.49) == 0)
        #expect(style.frameIndex(atBeat: 0.5) == 1)
        #expect(style.frameIndex(atBeat: 1.0) == 2)
        #expect(style.frameIndex(atBeat: 3.0) == 0)  // 6 frames wrap after 3 beats
        #expect(style.frameIndex(atBeat: -2) == 0)  // negative clamps
        #expect(DotMatrixAnimationStyle.cassette.frameIndex(atBeat: 2.0) == 0)  // 4 frames
    }

    @Test func tempoMapsToEffectiveBPM() {
        #expect(DotMatrixAnimationClock.effectiveBPM(bpm: 96, tempoScale: 1) == 96)
        #expect(DotMatrixAnimationClock.effectiveBPM(bpm: 100, tempoScale: 1.25) == 125)
        #expect(DotMatrixAnimationClock.effectiveBPM(bpm: nil, tempoScale: 1) == 120)
        #expect(DotMatrixAnimationClock.effectiveBPM(bpm: 0, tempoScale: 1) == 120)
    }

    @Test func autoCycleSwitchesEverySixteenBeatsAndWraps() {
        let styles = DotMatrixAnimationStyle.allCases
        for (i, style) in styles.enumerated() {
            #expect(DotMatrixAnimationClock.autoStyle(atBeat: Double(i) * 16) == style)
            #expect(DotMatrixAnimationClock.autoStyle(atBeat: Double(i) * 16 + 15.9) == style)
        }
        #expect(DotMatrixAnimationClock.autoStyle(atBeat: Double(styles.count) * 16) == styles[0])
    }

    @Test func bassLevelFromLowestFourBands() {
        func level(_ v: Int) -> Int {
            DotMatrixAnimationClock.bassLevel(
                cells: [v, v, v, v] + [Int](repeating: 16, count: 12))
        }
        #expect(level(0) == 0)
        #expect(level(1) == 1)
        #expect(level(3) == 1)
        #expect(level(4) == 2)
        #expect(level(7) == 2)
        #expect(level(8) == 3)
        #expect(level(16) == 3)
        // Only the first four bands count.
        #expect(DotMatrixAnimationClock.bassLevel(cells: [0, 0, 0, 0] + [16, 16, 16, 16]) == 0)
        #expect(DotMatrixAnimationClock.bassLevel(cells: []) == 0)
    }

    @Test func speakerFramesFollowBassLevelAndClamp() {
        let s = DotMatrixAnimationStyle.pulseSpeaker
        #expect(s.speakerRows(bassLevel: 0) == s.frames[0])
        #expect(s.speakerRows(bassLevel: 3) == s.frames[3])
        #expect(s.speakerRows(bassLevel: -1) == s.frames[0])
        #expect(s.speakerRows(bassLevel: 9) == s.frames[3])
        let quiet = DotMatrixAnimationSelection(
            activity: .playing, beats: 0, mode: .fixed(.pulseSpeaker))
        let low = [Int](repeating: 0, count: 16)
        let loud = [Int](repeating: 16, count: 16)
        #expect(quiet.rows(cells: low) == s.frames[0])
        #expect(quiet.rows(cells: loud) == s.frames[3])
    }

    @Test func activityMapping() {
        #expect(DotMatrixAnimationActivity.from(hasSong: false, state: .playing) == .stopped)
        #expect(DotMatrixAnimationActivity.from(hasSong: true, state: .playing) == .playing)
        #expect(DotMatrixAnimationActivity.from(hasSong: true, state: .paused) == .paused)
        #expect(DotMatrixAnimationActivity.from(hasSong: true, state: .ready) == .stopped)
        #expect(DotMatrixAnimationActivity.from(hasSong: true, state: .idle) == .stopped)
        #expect(DotMatrixAnimationActivity.from(hasSong: true, state: .ended) == .stopped)
    }

    @Test func selectionRowsStoppedPausedPlayingReduceMotion() {
        let cells = [Int](repeating: 0, count: 16)
        let stopped = DotMatrixAnimationSelection(activity: .stopped, beats: 5)
        #expect(stopped.rows(cells: cells) == nil)
        // Playing: frame follows the beat; local beat restarts every style.
        let playing = DotMatrixAnimationSelection(activity: .playing, beats: 1.0)
        #expect(playing.rows(cells: cells) == DotMatrixAnimationStyle.bouncingNote.frames[2])
        let second = DotMatrixAnimationSelection(activity: .playing, beats: 16.0)
        #expect(second.style == .cassette)
        #expect(second.rows(cells: cells) == DotMatrixAnimationStyle.cassette.frames[0])
        // Paused with the same beats → identical (frozen) rows.
        let paused = DotMatrixAnimationSelection(activity: .paused, beats: 1.0)
        #expect(paused.rows(cells: cells) == playing.rows(cells: cells))
        // Reduce motion → one fixed representative frame regardless of beat.
        let a = DotMatrixAnimationSelection(activity: .playing, beats: 0.0, reduceMotion: true)
        let b = DotMatrixAnimationSelection(activity: .playing, beats: 0.5, reduceMotion: true)
        #expect(a.rows(cells: cells) == b.rows(cells: cells))
        #expect(a.rows(cells: cells) == DotMatrixAnimationStyle.bouncingNote.representativeRows)
    }

    @Test func contentPriorityHardwareThenStandbyThenAnimation() {
        var matrix = DotMatrix16()
        matrix.set(x: 0, y: 0)
        let hw = SpectrumFrame(hardware: matrix)
        let plain = SpectrumFrame()
        let playing = DotMatrixView.Mode.hardwareOrAnimation(
            DotMatrixAnimationSelection(activity: .playing, beats: 0))
        let paused = DotMatrixView.Mode.hardwareOrAnimation(
            DotMatrixAnimationSelection(activity: .paused, beats: 0))
        let stopped = DotMatrixView.Mode.hardwareOrAnimation(
            DotMatrixAnimationSelection(activity: .stopped, beats: 0))
        #expect(DotMatrixView.content(for: hw, mode: playing) == .hardware)
        #expect(DotMatrixView.content(for: hw, mode: stopped) == .hardware)
        #expect(DotMatrixView.content(for: plain, mode: playing) == .animation)
        #expect(DotMatrixView.content(for: plain, mode: paused) == .animation)
        #expect(DotMatrixView.content(for: plain, mode: stopped) == .emblem)
    }

    @Test func clickCycleOrderAndTitles() {
        var mode = DotMatrixAnimationMode.autoCycle
        var titles = [mode.title]
        for _ in 0..<6 {
            mode = mode.next
            titles.append(mode.title)
        }
        #expect(
            titles == ["自動輪播", "跳動音符", "復古卡帶", "脈衝揚聲器", "像素琴鍵", "星海波浪", "自動輪播"])
        #expect(mode == .autoCycle)
        #expect(DotMatrixAnimationMode.fixed(.cassette).helpText.contains("復古卡帶"))
    }

    @Test @MainActor func phaseAccumulatesOnlyWhilePlayingAndIgnoresLongGaps() {
        let phase = DotMatrixPhase()
        let t0 = Date(timeIntervalSince1970: 1000)
        phase.advance(to: t0, bpm: 120, playing: true)
        phase.advance(to: t0.addingTimeInterval(0.25), bpm: 120, playing: true)
        #expect(abs(phase.beats - 0.5) < 1e-9)  // 0.25 s at 120 bpm = 0.5 beat
        phase.advance(to: t0.addingTimeInterval(0.4), bpm: 120, playing: false)  // paused
        let frozen = phase.beats
        phase.advance(to: t0.addingTimeInterval(0.6), bpm: 120, playing: false)
        #expect(phase.beats == frozen)
        phase.advance(to: t0.addingTimeInterval(5), bpm: 120, playing: true)  // resume: no jump
        #expect(phase.beats == frozen)
        phase.advance(to: t0.addingTimeInterval(5.25), bpm: 240, playing: true)
        #expect(abs(phase.beats - (frozen + 1.0)) < 1e-9)
        phase.reset()
        #expect(phase.beats == 0)
    }
}
