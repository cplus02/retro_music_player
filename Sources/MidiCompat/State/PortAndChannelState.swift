// SPDX-License-Identifier: GPL-3.0-or-later
// E09: port + channel state (ENGINE_SPEC §5.5, §5.6). Value types, Equatable,
// fixed-size storage only: safe to mutate on the audio thread (no allocation).

import MidiEngineCore

/// RPN/NRPN selector mode (single active selector per channel, §5.5).
public enum SelectorMode: UInt8, Sendable, Equatable {
    case none
    case rpn
    case nrpn
}

/// Voice selection state: native active (bank snapshot at last PC) vs catalog
/// applied selection (replayed verbatim by Chase).
public enum VoiceSelection: Sendable, Equatable {
    case none
    case native(bankMSB: UInt8?, bankLSB: UInt8?, program: UInt8)
    case catalog(source: PresetSourceID, bank: UInt16, program: UInt8)
}

/// Stable shaping-parameter storage index (declaration order, never reorder).
public func shapingIndex(_ parameter: VoiceShapingParameter) -> Int {
    switch parameter {
    case .filterResonance: 0
    case .releaseTime: 1
    case .attackTime: 2
    case .filterCutoff: 3
    case .decayTime: 4
    case .vibratoRate: 5
    case .vibratoDepth: 6
    case .vibratoDelay: 7
    }
}

public func shapingParameter(index: Int) -> VoiceShapingParameter {
    switch index {
    case 0: .filterResonance
    case 1: .releaseTime
    case 2: .attackTime
    case 3: .filterCutoff
    case 4: .decayTime
    case 5: .vibratoRate
    case 6: .vibratoDepth
    default: .vibratoDelay
    }
}

/// Drum-table slot (key x parameter), packed `key * 8 + parameter`.
public func drumSlot(key: UInt8, parameter: DrumKeyParameter) -> Int {
    let p: Int =
        switch parameter {
        case .pitchCoarse: 0
        case .pitchFine: 1
        case .level: 2
        case .pan: 3
        case .cutoff: 4
        case .resonance: 5
        case .attack: 6
        case .decay: 7
        }
    return Int(key) * 8 + p
}

public func drumSlotKey(_ slot: Int) -> (key: UInt8, parameter: DrumKeyParameter) {
    let parameter: DrumKeyParameter =
        switch slot % 8 {
        case 0: .pitchCoarse
        case 1: .pitchFine
        case 2: .level
        case 3: .pan
        case 4: .cutoff
        case 5: .resonance
        case 6: .attack
        default: .decay
        }
    return (UInt8(slot / 8), parameter)
}

/// One destination channel's full compatibility state.
public struct ChannelState: Sendable, Equatable {
    /// Last received bank bytes (nil = never received).
    public var bankMSB: UInt8?
    public var bankLSB: UInt8?
    /// Last received program (nil = never received).
    public var program: UInt8?
    public var selection: VoiceSelection
    /// Catalog path: unresolved channels suppress Note On (§5.4 item 4).
    public var unresolved: Bool
    /// Default/SysEx part assignment, independent of the selected XG bank.
    public var isDrum: Bool
    /// XG kit MSB in effect at the last selection, not the pending Bank Select.
    public internal(set) var xgKitBank: UInt8?

    public var isPercussion: Bool { isDrum || xgKitBank != nil }
    /// GS Drum Map (0 = melodic/unknown, 1-2 = map).
    public var gsDrumMap: UInt8
    public var xgPartMode: XGPartMode
    public var channelPressure: UInt8 = 0
    public var ac1Controller: UInt8 = 16
    public var ac2Controller: UInt8 = 17
    // CC121 clears the AC sources even when a mapped CC (e.g. volume) is preserved.
    public var ac1Value: UInt8 = 0
    public var ac2Value: UInt8 = 0
    /// Last received value of every CC (concrete; reset fills §5.5 defaults).
    public var controllers: InlineArray<128, UInt8>
    /// 0...16383, center 8192.
    public var pitchBend: UInt16
    public var selectorMode: SelectorMode
    public var rpnMSB: UInt8
    public var rpnLSB: UInt8
    public var nrpnMSB: UInt8
    public var nrpnLSB: UInt8
    /// ADLMIDI XG NRPN 01 08/09/0A. Nil means the native reset default.
    public var adlVibrato: InlineArray<3, UInt8?> = [nil, nil, nil]
    /// RPN 00 00 (default ±2; MT-32 degraded ±12).
    public var bendRangeSemitones: UInt8
    public var bendRangeCents: UInt8
    /// RPN 00 01 as 14-bit value (center 8192).
    public var fineTuning14: UInt16
    /// RPN 00 02 in semitones.
    public var coarseTuning: Int8
    /// RPN 00 05（GM2 預設 50 音分＝MSB 0 半音＋LSB 64；LSB 單位為 1/128 半音）。
    public var modDepthSemitones: UInt8
    public var modDepthCents: UInt8
    /// Per-key override values by `drumSlot` (meaningful where `drumSet`).
    public var drumValues: InlineArray<1024, UInt8>
    /// Last catalog-PC fallback trace (nil = direct hit); E19 surfaces it
    /// on the UI float bar. Cleared by System Reset and native PCs.
    public var lastFallback: PresetFallbackInfo?
    /// Presence bits for `drumValues` (slot s = word s/64, bit s%64).
    public var drumSet: InlineArray<16, UInt64>
    /// GS/XG scale tuning (zeros = equal temperament).
    public var octaveTuning: OctaveTuning
    /// GS `40 1p 16` / XG `08 pp 08` Part Key Shift in semitones (−24...+24).
    /// Kept apart from RPN 00 02 so neither overwrites the other; melodic
    /// parts only (rhythm parts ignore it) — see `effectiveCoarseTuning`.
    public var partKeyShift: Int8 = 0

    /// Coarse tuning actually applied to the channel: RPN 00 02 plus the Part
    /// Key Shift (not on drum parts).
    public var effectiveCoarseTuning: Int8 {
        let shift = isPercussion ? 0 : Int(partKeyShift)
        return Int8(clamping: Int(coarseTuning) + shift)
    }

    // FluidSynth-native parameters (`nativeSynthParameters` backends; RT-safe fixed storage).
    /// RPN 00 04 value seen last (applied only by the next RPN 00 03, like upstream).
    public var tuningPendingBank: UInt8 = 0
    /// Tuning (bank, program) activated by the last RPN 00 03; (0, 0) = default.
    public var tuningBank: UInt8 = 0
    public var tuningProgram: UInt8 = 0
    /// SF2 NRPN (MSB 120) generator accumulator (CC98 adds; CC99 / applied data clear).
    public var sf2Select: UInt16 = 0
    /// Last 14-bit value per SF2 generator (< 60); `sf2Set` bit g = valid.
    public var sf2Generators: InlineArray<64, UInt16> = InlineArray(repeating: 0)
    public var sf2Set: UInt64 = 0
    /// Last 14-bit value per AWE32 effect (≤ 26); `aweSet` bit g = valid.
    public var aweData: InlineArray<32, UInt16> = InlineArray(repeating: 0)
    public var aweSet: UInt32 = 0

    /// Keys with a non-zero Polyphonic Key Pressure (bit k = key k; 0...63 in
    /// Lo, 64...127 in Hi). RP-015 CC121 zeroes exactly these keys.
    public var polyPressureMaskLo: UInt64 = 0
    public var polyPressureMaskHi: UInt64 = 0

    /// Records the latest pressure for a key (zero clears its bit).
    public mutating func notePolyPressure(key: UInt8, pressure: UInt8) {
        let bit: UInt64 = 1 << UInt64(key & 63)
        if key < 64 {
            if pressure != 0 { polyPressureMaskLo |= bit } else { polyPressureMaskLo &= ~bit }
        } else {
            if pressure != 0 { polyPressureMaskHi |= bit } else { polyPressureMaskHi &= ~bit }
        }
    }

    public init() {
        bankMSB = nil
        bankLSB = nil
        program = nil
        selection = .none
        unresolved = false
        isDrum = false
        xgKitBank = nil
        gsDrumMap = 0
        xgPartMode = .normal
        controllers = InlineArray(repeating: 0)
        pitchBend = 8192
        selectorMode = .none
        rpnMSB = 0x7F
        rpnLSB = 0x7F
        nrpnMSB = 0x7F
        nrpnLSB = 0x7F
        bendRangeSemitones = 2
        bendRangeCents = 0
        fineTuning14 = 8192
        coarseTuning = 0
        modDepthSemitones = 0
        modDepthCents = 64
        drumValues = InlineArray(repeating: 64)
        drumSet = InlineArray(repeating: 0)
        octaveTuning = OctaveTuning()
        controllers[7] = 100
        controllers[11] = 127
        controllers[10] = 64
        // CC8 Balance MSB centred (0 = hard left: FluidSynth would drop the
        // right channel of every dry voice) and Expression LSB at full scale
        // (matches fluid_channel_init_ctrl). Sound Controllers 1–10 sit at
        // their neutral 64.
        controllers[8] = 64
        controllers[43] = 127
        controllers[91] = 40
        for cc in 70...79 { controllers[cc] = 64 }
        lastFallback = nil
    }

    /// System Reset to the §5.5 initial table.
    public mutating func systemReset(pbRangeSemitones: UInt8, isDrum: Bool) {
        self = ChannelState()
        bendRangeSemitones = pbRangeSemitones
        self.isDrum = isDrum
    }

    /// RP-015 Reset All Controllers: narrow reset, broad preserve (§5.5).
    public mutating func resetControllersRP015() {
        ac1Value = 0
        ac2Value = 0
        channelPressure = 0
        controllers[1] = 0
        controllers[11] = 127
        controllers[43] = 127
        controllers[64] = 0
        controllers[66] = 0
        controllers[67] = 0
        controllers[69] = 0
        controllers[65] = 0
        pitchBend = 8192
        selectorMode = .none
        polyPressureMaskLo = 0
        polyPressureMaskHi = 0
        // Preserved: program/bank, CC7/8/10/91/93/94, CC70-79,
        // RPN values, drum assignment + drum table, octave tuning.
    }

    public func drumValue(key: UInt8, parameter: DrumKeyParameter) -> UInt8? {
        let slot = drumSlot(key: key, parameter: parameter)
        guard drumSet[slot / 64] & (1 << (slot % 64)) != 0 else { return nil }
        return drumValues[slot]
    }

    public mutating func setDrumValue(key: UInt8, parameter: DrumKeyParameter, value: UInt8) {
        let slot = drumSlot(key: key, parameter: parameter)
        drumValues[slot] = value
        drumSet[slot / 64] |= 1 << (slot % 64)
    }

    public mutating func clearDrums() {
        drumSet = InlineArray(repeating: 0)
    }

    /// Set entries for Chase restoration (control-side allocation OK).
    public var drumEntries: [(key: UInt8, parameter: DrumKeyParameter, value: UInt8)] {
        var out: [(UInt8, DrumKeyParameter, UInt8)] = []
        for word in 0..<16 {
            var bits = drumSet[word]
            while bits != 0 {
                let slot = word * 64 + bits.trailingZeroBitCount
                let (key, parameter) = drumSlotKey(slot)
                out.append((key, parameter, drumValues[slot]))
                bits &= bits - 1
            }
        }
        return out
    }

    public static func == (lhs: ChannelState, rhs: ChannelState) -> Bool {
        guard lhs.bankMSB == rhs.bankMSB, lhs.bankLSB == rhs.bankLSB,
            lhs.program == rhs.program, lhs.selection == rhs.selection,
            lhs.unresolved == rhs.unresolved, lhs.isDrum == rhs.isDrum,
            lhs.xgKitBank == rhs.xgKitBank,
            lhs.gsDrumMap == rhs.gsDrumMap, lhs.xgPartMode == rhs.xgPartMode,
            lhs.ac1Controller == rhs.ac1Controller, lhs.ac2Controller == rhs.ac2Controller,
            lhs.ac1Value == rhs.ac1Value, lhs.ac2Value == rhs.ac2Value,
            lhs.channelPressure == rhs.channelPressure,
            lhs.pitchBend == rhs.pitchBend, lhs.selectorMode == rhs.selectorMode,
            lhs.rpnMSB == rhs.rpnMSB, lhs.rpnLSB == rhs.rpnLSB,
            lhs.nrpnMSB == rhs.nrpnMSB, lhs.nrpnLSB == rhs.nrpnLSB,
            lhs.bendRangeSemitones == rhs.bendRangeSemitones,
            lhs.bendRangeCents == rhs.bendRangeCents,
            lhs.fineTuning14 == rhs.fineTuning14,
            lhs.coarseTuning == rhs.coarseTuning, lhs.partKeyShift == rhs.partKeyShift,
            lhs.polyPressureMaskLo == rhs.polyPressureMaskLo,
            lhs.polyPressureMaskHi == rhs.polyPressureMaskHi,
            lhs.tuningPendingBank == rhs.tuningPendingBank, lhs.tuningBank == rhs.tuningBank,
            lhs.tuningProgram == rhs.tuningProgram, lhs.sf2Select == rhs.sf2Select,
            lhs.sf2Set == rhs.sf2Set, lhs.aweSet == rhs.aweSet,
            lhs.modDepthSemitones == rhs.modDepthSemitones,
            lhs.modDepthCents == rhs.modDepthCents,
            lhs.octaveTuning == rhs.octaveTuning, lhs.lastFallback == rhs.lastFallback
        else { return false }
        for i in 0..<3 {
            if lhs.adlVibrato[i] != rhs.adlVibrato[i] { return false }
        }
        for i in 0..<64 where lhs.sf2Set & (1 << UInt64(i)) != 0 {
            if lhs.sf2Generators[i] != rhs.sf2Generators[i] { return false }
        }
        for i in 0..<32 where lhs.aweSet & (1 << UInt32(i)) != 0 {
            if lhs.aweData[i] != rhs.aweData[i] { return false }
        }
        for i in 0..<128 {
            if lhs.controllers[i] != rhs.controllers[i] { return false }
        }
        for i in 0..<1024 {
            if lhs.drumValues[i] != rhs.drumValues[i] { return false }
        }
        for i in 0..<16 {
            if lhs.drumSet[i] != rhs.drumSet[i] { return false }
        }
        return true
    }
}

/// One destination port's state (16 channels + port-scoped controls).
public struct PortState: Sendable, Equatable {
    public var channels: [ChannelState]
    public var activeStandard: MIDIStandard
    /// User override (E19): event-stream resets keep this profile (§9.2).
    public var lockedStandard: MIDIStandard?
    /// Setup-window protection: while non-nil (until this port's first
    /// Note On), a conflicting Reset in the file head keeps this standard
    /// instead of reverting the pre-scan verdict (controllers/programs are
    /// still reset). Not a user lock: unrelated to `lockedStandard`.
    public var setupStandard: MIDIStandard?
    public var masterVolume: Float
    public var masterFineCents: Float
    public var masterCoarseSemitones: Int8
    /// Slots 0/1 are dedicated inserts, 2 holds Variation for chase.
    public var insertions: InlineArray<5, InsertionState>
    public var effectParams: EffectParameters
    /// XG variation connection (false = insertion = Phase 1 degrade).
    public var variationSystem: Bool
    public var mt32Assignment: MT32ChannelAssignment
    /// Inverted assignment: part 0-8 per channel, -1 = unassigned.
    public var mt32PartForChannel: InlineArray<16, Int8>
    /// Song-scoped "already diagnosed" bits (reverb/chorus/variation/octave/
    /// mts/tuning/drum/insertion = bits 0-7); cleared only by backend swap, never reset.
    public var diagnosedCaps: UInt8
    var diagnosedPendingVariation = false

    public init(standard: MIDIStandard) {
        channels = (0..<16).map { _ in ChannelState() }
        activeStandard = standard
        lockedStandard = nil
        // Only a GS verdict needs protection: the pre-scan can adjudicate GS
        // over a later XG/MT-32 Reset (§5.4 B2 / MT32_INIT_ONLY) or a
        // folded port can carry a foreign head Reset.
        setupStandard = standard == .gs ? .gs : nil
        masterVolume = 1.0
        masterFineCents = 0
        masterCoarseSemitones = 0
        effectParams = EffectParameters.powerOnDefault
        insertions = [.init(), .init(), .init(variation: true), .init(), .init()]
        variationSystem = false
        mt32Assignment = MT32FallbackMapper.factoryAssignment
        mt32PartForChannel = InlineArray(repeating: -1)
        diagnosedCaps = 0
        systemReset(standard: standard)
    }

    /// System Reset (event-stream or load): state to §5.5 defaults under the
    /// effective standard. Never clears locks or song-scoped dedup bits.
    public mutating func systemReset(standard: MIDIStandard) {
        activeStandard = standard
        masterVolume = 1.0
        masterFineCents = 0
        masterCoarseSemitones = 0
        effectParams = EffectParameters.powerOnDefault
        insertions = [.init(), .init(), .init(variation: true), .init(), .init()]
        variationSystem = false
        if standard == .mt32 {
            mt32Assignment = MT32FallbackMapper.factoryAssignment
        }
        mt32PartForChannel = MT32FallbackMapper().partMap(assignment: mt32Assignment)
        let pbRange: UInt8 = standard == .mt32 ? 12 : 2
        for c in 0..<16 {
            let drum: Bool =
                if standard == .mt32 {
                    mt32PartForChannel[c] == 8
                } else {
                    c == 9
                }
            channels[c].systemReset(pbRangeSemitones: pbRange, isDrum: drum)
        }
    }

    public static func == (lhs: PortState, rhs: PortState) -> Bool {
        guard lhs.channels == rhs.channels,
            lhs.activeStandard == rhs.activeStandard,
            lhs.lockedStandard == rhs.lockedStandard,
            lhs.masterVolume == rhs.masterVolume,
            lhs.masterFineCents == rhs.masterFineCents,
            lhs.masterCoarseSemitones == rhs.masterCoarseSemitones,
            lhs.insertions[0] == rhs.insertions[0],
            lhs.insertions[1] == rhs.insertions[1],
            lhs.insertions[2] == rhs.insertions[2],
            lhs.insertions[3] == rhs.insertions[3],
            lhs.insertions[4] == rhs.insertions[4],
            lhs.effectParams == rhs.effectParams,
            lhs.variationSystem == rhs.variationSystem,
            lhs.mt32Assignment == rhs.mt32Assignment,
            lhs.diagnosedPendingVariation == rhs.diagnosedPendingVariation,
            lhs.diagnosedCaps == rhs.diagnosedCaps
        else { return false }
        for i in 0..<16 {
            if lhs.mt32PartForChannel[i] != rhs.mt32PartForChannel[i] { return false }
        }
        return true
    }
}
