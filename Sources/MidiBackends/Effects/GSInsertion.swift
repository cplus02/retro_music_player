// SPDX-License-Identifier: GPL-3.0-or-later
// Routing follows SpessaSynth Core 4.4.16 (Apache-2.0); see THIRD_PARTY_LICENSES.md.

import MidiCompat

/// A single stereo processor receives the sum of all assigned parts on a port.
/// Allocate processors in configure, never when selecting a program or seeking.
protocol GSInsertionProcessor: AnyObject {
    func configure(sampleRate: Double)
    func reset()
    func setType(_ type: UInt16)
    func setParameter(_ index: Int, value: UInt8)
    func process(left: Float, right: Float) -> (left: Float, right: Float)
}

extension GSDrive: GSInsertionProcessor {}
extension GSTremoloPan: GSInsertionProcessor {}
extension GSDynamics: GSInsertionProcessor {}
extension GSInsertPitch: GSInsertionProcessor {}
extension GSInsertFilter: GSInsertionProcessor {}
extension GSInsertHumanizer: GSInsertionProcessor {}
extension GSInsertModulation: GSInsertionProcessor {}
extension GSInsertDelay: GSInsertionProcessor {}
extension GSInsertSweep: GSInsertionProcessor {}
extension GSInsertSpace: GSInsertionProcessor {}
extension GSInsertReverb: GSInsertionProcessor {}
extension GSInsertLoFi: GSInsertionProcessor {}
extension GSInsertCombo: GSInsertionProcessor {}
extension GSInsertParallel: GSInsertionProcessor {}
extension GSInsertGuitar: GSInsertionProcessor {}
extension GSInsertKeys: GSInsertionProcessor {}

final class GSInsertion {
    private let drive = GSDrive()
    private let modulation = GSTremoloPan()
    private let dynamics = GSDynamics()
    private let pitch = GSInsertPitch()
    private let filter = GSInsertFilter()
    private let humanizer = GSInsertHumanizer()
    private let chorusFX = GSInsertModulation()
    private let delays = GSInsertDelay()
    private let sweep = GSInsertSweep()
    private let space = GSInsertSpace()
    private let ambience = GSInsertReverb()
    private let loFi = GSInsertLoFi()
    private let combination = GSInsertCombo()
    private let parallel = GSInsertParallel()
    private let guitar = GSInsertGuitar()
    private let keys = GSInsertKeys()
    private var current: (any GSInsertionProcessor)?
    private var type: UInt16 = 0
    private var parameters = SIMD32<UInt8>(repeating: 0xFF)
    private var selection: UInt32 = 0
    private var offsets = SIMD2<Int8>.zero
    private(set) var parts: UInt16 = 0
    private(set) var reverb: Float = 0
    private(set) var chorus: Float = 0
    private(set) var delay: Float = 0
    var sendEQ: Bool { parameters[0x1F] != 0 }

    func configure(sampleRate: Double) {
        drive.configure(sampleRate: sampleRate)
        modulation.configure(sampleRate: sampleRate)
        dynamics.configure(sampleRate: sampleRate)
        pitch.configure(sampleRate: sampleRate)
        filter.configure(sampleRate: sampleRate)
        humanizer.configure(sampleRate: sampleRate)
        chorusFX.configure(sampleRate: sampleRate)
        delays.configure(sampleRate: sampleRate)
        sweep.configure(sampleRate: sampleRate)
        space.configure(sampleRate: sampleRate)
        ambience.configure(sampleRate: sampleRate)
        loFi.configure(sampleRate: sampleRate)
        combination.configure(sampleRate: sampleRate)
        parallel.configure(sampleRate: sampleRate)
        guitar.configure(sampleRate: sampleRate)
        keys.configure(sampleRate: sampleRate)
        reset()
    }

    func reset() {
        current?.reset()
        current = nil
        parts = 0
        type = 0
        parameters = .init(repeating: 0xFF)
        selection = 0
        offsets = .zero
        reverb = 0
        chorus = 0
        delay = 0
    }

    func update(_ params: EffectParameters, gsMode: Bool = false) {
        let values = params.insertionValues
        let changed = type != params.insertionType
        if changed {
            type = params.insertionType
            switch type {
            case 0x0100...0x0102: current = filter
            case 0x0103: current = humanizer
            case 0x0110, 0x0111: current = drive
            case 0x0120...0x0122: current = sweep
            case 0x0123, 0x0124, 0x0140...0x0143: current = chorusFX
            case 0x0150...0x0154: current = delays
            case 0x0125, 0x0126: current = modulation
            case 0x0130, 0x0131: current = dynamics
            case 0x0144, 0x0157, 0x0170, 0x0171: current = space
            case 0x0155, 0x0156: current = ambience
            case 0x0160, 0x0161: current = pitch
            case 0x0172, 0x0173: current = loFi
            case 0x0200...0x020B, 0x1100...0x1102: current = combination
            case 0x0300, 0x1103...0x1108: current = parallel
            case 0x0400...0x0405: current = guitar
            case 0x0406, 0x0500: current = keys
            default: current = nil  // Thru or unknown: preserve all original part routing.
            }
        }
        // Compare the authored bytes for reselect, not the effective values:
        // returning a controller to zero must not reset the DSP or its tails.
        let reload = changed || selection != params.insertionSelection
            || (3...22).contains { values[$0] == 0xFF && parameters[$0] != 0xFF }
        if reload { current?.setType(type) }
        var previous = reload ? SIMD32<UInt8>(repeating: 0xFF) : parameters
        var next = values
        if params.insertionOffsets != .zero || offsets != .zero {
            GSInsertionControl.apply(type, reload ? .zero : offsets, to: &previous)
            if reload && params.insertionOffsets != .zero {
                // The upstream reset settles rotors and initial 3D positions
                // with control already applied, before any explicit edits.
                var factory = SIMD32<UInt8>(repeating: 0xFF)
                GSInsertionControl.apply(type, params.insertionOffsets, to: &factory)
                applyChanges(factory, from: previous)
                switch type {
                case 0x0122, 0x0300, 0x1104, 0x1107, 0x0170, 0x0171: current?.reset()
                default: break
                }
                previous = factory
            }
            GSInsertionControl.apply(type, params.insertionOffsets, to: &next)
        }
        applyChanges(next, from: previous)
        if parts != 0 && params.insertionParts == 0 { current?.reset() }
        parts = current == nil ? 0 : params.insertionParts
        parameters = values
        selection = params.insertionSelection
        offsets = params.insertionOffsets
        // SC-88Pro 40 03 17: assigned parts use one EFX return, not their
        // individual CC91 sends. Only an unwritten byte takes the default.
        func gain(_ i: Int, initial: UInt8 = 0) -> Float {
            guard parts != 0 else { return 0 }
            return Float(values[i] == 0xFF ? initial : values[i]) / 64
        }
        reverb = gain(0x17, initial: gsMode ? 40 : 0)
        chorus = gain(0x18)
        delay = gain(0x19)
    }

    private func applyChanges(_ next: SIMD32<UInt8>, from previous: SIMD32<UInt8>) {
        for i in 3...22 where next[i] < 128 && previous[i] != next[i] {
            current?.setParameter(i - 3, value: next[i])
        }
    }

    /// Reuse the first assigned part's stereo pair for the single EFX return.
    /// Clear the remaining assigned pairs so the dry signal never doubles.
    func process(dry: [UnsafeMutablePointer<Float>], first: Int, count: Int) {
        guard let current, parts != 0 else { return }
        let output = (first + parts.trailingZeroBitCount) * 2
        for i in 0..<count {
            var mask = parts
            var l: Float = 0
            var r: Float = 0
            while mask != 0 {
                let channel = (first + mask.trailingZeroBitCount) * 2
                l += dry[channel][i]
                r += dry[channel + 1][i]
                dry[channel][i] = 0
                dry[channel + 1][i] = 0
                mask &= mask - 1
            }
            let wet = current.process(left: l, right: r)
            dry[output][i] = wet.left
            dry[output + 1][i] = wet.right
        }
    }
}
