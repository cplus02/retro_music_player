// SPDX-License-Identifier: GPL-3.0-or-later
// Marquee timing maths + score voice-lamp layout tokens.

import SwiftUI
import Testing

@testable import MidiPlayerAppKit

@Suite("MarqueeScrollModel")
struct MarqueeScrollModelTests {
    let model = MarqueeScrollModel()

    @Test func defaultsMatchSpec() {
        #expect(model.initialDelay == 2.0)
        #expect(model.speedPointsPerSecond == 36)
        #expect(model.loopGap == 36)
        #expect(DesignTokens.marqueeHoldSeconds == 2.0)
    }

    @Test func fittingTextNeverMoves() {
        for t in stride(from: 0.0, through: 30.0, by: 1.5) {
            #expect(model.offset(elapsed: t, textWidth: 200, containerWidth: 200) == 0)
            #expect(model.offset(elapsed: t, textWidth: 201, containerWidth: 200) == 0)  // 1pt tolerance
            #expect(model.offset(elapsed: t, textWidth: 100, containerWidth: 200) == 0)
        }
        #expect(!model.overflows(textWidth: 200.9, containerWidth: 200))
        #expect(model.overflows(textWidth: 202, containerWidth: 200))
        #expect(!model.overflows(textWidth: 500, containerWidth: 0))  // not measured yet
    }

    @Test func holdsStillForTwoSeconds() {
        for t in [0.0, 0.5, 1.0, 1.99, 2.0] {
            #expect(model.offset(elapsed: t, textWidth: 400, containerWidth: 200) == 0)
        }
        #expect(model.offset(elapsed: -1, textWidth: 400, containerWidth: 200) == 0)
    }

    @Test func scrollsSmoothlyAtConstantSpeedAfterDelay() {
        let a = model.offset(elapsed: 3.0, textWidth: 400, containerWidth: 200)
        let b = model.offset(elapsed: 4.0, textWidth: 400, containerWidth: 200)
        let c = model.offset(elapsed: 5.0, textWidth: 400, containerWidth: 200)
        #expect(abs(a - 36) < 0.001)
        #expect(abs(b - 72) < 0.001)
        #expect(abs(c - 108) < 0.001)
        #expect(b - a == c - b)
    }

    @Test func loopsBackToStartThenRestsAgain() {
        let textWidth: CGFloat = 400
        let traverse = model.traverse(textWidth: textWidth)  // (400 + 36) / 36
        #expect(abs(traverse - 436.0 / 36.0) < 0.0001)
        let cycle = model.cycle(textWidth: textWidth)
        #expect(abs(cycle - (2.0 + traverse)) < 0.0001)
        // End of the traverse: offset equals text + gap (the copy sits exactly at 0).
        let end = model.offset(elapsed: cycle - 0.0001, textWidth: textWidth, containerWidth: 200)
        #expect(abs(end - 436) < 0.01)
        // Next cycle starts at 0 and rests another 2 s.
        for dt in [0.0, 0.7, 1.9, 2.0] {
            #expect(
                model.offset(elapsed: cycle + dt, textWidth: textWidth, containerWidth: 200) == 0)
        }
        #expect(model.offset(elapsed: cycle + 3.0, textWidth: textWidth, containerWidth: 200) > 30)
        // Never exceeds one full distance.
        for t in stride(from: 0.0, through: 60.0, by: 0.37) {
            let x = model.offset(elapsed: t, textWidth: textWidth, containerWidth: 200)
            #expect(x >= 0 && x <= 436.0001)
        }
    }

    @Test func changingTextRestartsTheHold() {
        // The view resets `startedAt` on a text change, i.e. elapsed returns to 0.
        let before = model.offset(elapsed: 9, textWidth: 400, containerWidth: 200)
        #expect(before > 0)
        let afterReset = model.offset(elapsed: 0.3, textWidth: 520, containerWidth: 200)
        #expect(afterReset == 0)
        #expect(model.offset(elapsed: 2.5, textWidth: 520, containerWidth: 200) > 0)
    }
}

@Suite("ScoreVoiceLampTokens")
struct ScoreVoiceLampTokenTests {
    @Test func lampSlotIsFixedAndFitsTheDot() {
        typealias S = DesignTokens.Score
        #expect(S.voiceLampSize == 7)
        #expect(S.voiceLampSlotWidth == 14)
        #expect(S.voiceLampSlotWidth >= S.voiceLampSize)
        // Staff origin must stay aligned with the ScoreView canvas.
        #expect(S.nameWidth == 120)
        #expect(S.start == S.nameWidth + S.groupWidth + S.clefWidth)
    }
}
