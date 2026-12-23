// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiCompat
import Testing

@testable import MidiBackends

@Suite struct Emu88BackendTests {
    @Test func modelKeysAndSelection() {
        for key in RolandROMs.models { #expect(Emu88Synth.modelName(key) != nil) }
        let keys = ["sc55mkii", "sc8850", "sc88pro"]
        #expect(RolandROMs.resolve(keys, preferred: "", gm2: false) == "sc88pro")
        #expect(RolandROMs.resolve(keys, preferred: "", gm2: true) == "sc8850")
        #expect(RolandROMs.resolve(keys, preferred: "sc55mkii", gm2: false) == "sc55mkii")
        #expect(RolandROMs.resolve(keys, preferred: "sc55mkii", gm2: true) == nil)
        #expect(RolandROMs.resolve(keys, preferred: "sc88", gm2: false) == nil)
        #expect(RolandROMs.resolve(["mt322x"], preferred: "", gm2: false) == nil)
    }

    @Test func firmwareNeverAdvertisesProFX() {
        let gs = Emu88Backend()
        #expect(gs.capabilities.contains(.firmwareSysEx))
        for backend in [gs, MT32Backend(), OPNABackend(), YMF262Backend(), YMF262Backend(original: true)]
            as [any AudioSynthBackend] {
            #expect(!backend.capabilities.contains(.xgSystemEffects))
            #expect(!backend.capabilities.contains(.nativeSynthParameters))
            #expect(!backend.capabilities.contains(.gsSystemEffects))
            #expect(!backend.capabilities.contains(.supplementalReverb))
            #expect(!backend.supportsSongReverbScale)
        }
    }
}
