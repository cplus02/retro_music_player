// Seat offsets must reach the right bank gain: ER offset → erGain, late offset → lateGain.

import Foundation
import MidiAudio
import Testing

struct SoundStageSeatGainTests {
    private func db(_ linear: Float) -> Double { 20 * log10(Double(linear)) }

    @Test("every preset × seat: erGain = erLevelDB + seat.erDB, lateGain = lateLevelDB + seat.lateDB")
    func seatOffsetsApplyToMatchingGain() {
        for preset in SpacePreset.allCases where preset != .off {
            let space = SoundStageTuning.space(preset)!
            for seat in ListeningSeat.allCases {
                let s = SoundStageTuning.seat(seat)
                let cfg = SoundStageTuning.bankConfig(preset: preset, seat: seat)!
                let er = db(cfg.erGain)
                let late = db(cfg.lateGain)
                print(
                    "[seatgain] \(preset)/\(seat) erGain \(er) dB lateGain \(late) dB")
                #expect(
                    abs(er - (space.erLevelDB + s.erDB)) < 0.01,
                    "\(preset)/\(seat) erGain \(er)")
                #expect(
                    abs(late - (space.lateLevelDB + s.lateDB)) < 0.01,
                    "\(preset)/\(seat) lateGain \(late) expected \(space.lateLevelDB + s.lateDB)")
            }
        }
    }
}
