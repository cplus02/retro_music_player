// SPDX-License-Identifier: GPL-3.0-or-later
// audio-thread event + parameter model (ENGINE_SPEC §7.1, verbatim).
// Equatable is required (not just Sendable): RecordingBackend assertions
// compare whole event sequences.

import MidiEngineCore

/// 音訊執行緒上傳遞的事件（值型別、無配置；SysEx payload 指向預先配置的共用緩衝區）
public enum BackendEvent: Sendable, Equatable {
    case noteOn(note: UInt8, velocity: UInt8)
    case noteOff(note: UInt8, velocity: UInt8)
    case controlChange(controller: UInt8, value: UInt8)
    /// 0...16383, center 8192
    case pitchBend(value: UInt16)
    case channelPressure(UInt8)
    case polyPressure(note: UInt8, pressure: UInt8)
    /// PresetResolver 結果，取代原始 CC0/CC32 + Program Change
    case selectPreset(source: PresetSourceID, bank: UInt16, program: UInt8)
    /// 原生後端，不帶 PresetSourceID
    case programChange(UInt8)
    case setDrumChannel(Bool)
    /// RPN 00 00（Catalog 後端高階事件）
    case pitchBendRange(semitones: UInt8, cents: UInt8)
    /// RPN 00 01（Catalog 後端高階事件）
    case channelFineTuning(cents: Float)
    /// RPN 00 02（Catalog 後端高階事件）
    case channelCoarseTuning(semitones: Int8)
    /// RPN 00 05（Catalog 後端高階事件）
    case modDepthRange(semitones: UInt8, cents: UInt8)
    case drumKeyParameter(key: UInt8, parameter: DrumKeyParameter, value: UInt8)
    /// Forget this channel's overrides when leaving or changing a drum kit/map.
    case clearChannelDrumKeyParameters
    /// RPN 00 03/00 04 (MIDI tuning program/bank): activate that tuning on the
    /// channel (`nativeSynthParameters` backends only).
    case tuningSelect(bank: UInt8, program: UInt8)
    /// SF2 NRPN (MSB 120): generator `gen` (< 60) with the 14-bit data value
    /// (`nativeSynthParameters` backends only).
    case sf2Generator(gen: UInt8, data: UInt16)
    /// AWE32 NRPN (MSB 127): effect `gen` (≤ 26), 14-bit data (MSB<<7 | LSB)
    /// (`nativeSynthParameters` backends only).
    case awe32Parameter(gen: UInt8, data: UInt16)
    /// Chase: forget every SF2/AWE32 NRPN effect the backend still holds on the
    /// channel; the Chase then re-applies its target's own values.
    case nativeParametersClear
    /// 原始 SysEx：rawSysEx 後端收到轉譯後事件+MTS 透傳；ymfmidi driver 收到未解碼封包（midiSysEx 入口）；mtsTuning 後端僅收到 MTS（Device ID 已改為 0x7F）
    case sysEx(SysExHandle)
}

public struct TimedBackendEvent: Sendable, Equatable {
    /// 相對本次 render 區塊起點
    public var sampleOffset: Int32
    public var port: UInt8
    public var channel: UInt8
    /// Original NRPN key for a remapped drum Note On; nil uses the sounding key.
    package var sourceDrumKey: UInt8? = nil
    public var event: BackendEvent

    public init(sampleOffset: Int32, port: UInt8, channel: UInt8, event: BackendEvent) {
        self.sampleOffset = sampleOffset
        self.port = port
        self.channel = channel
        self.event = event
    }
}

/// Opaque SoundFont-source identity (session-scoped; the backend maps it to
/// `sfont_id`). Unique per loaded file across profiles.
public struct PresetSourceID: Sendable, Equatable, Hashable {
    public var rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }
}

/// Per-drum-key NRPN targets (data-entry MSB raw 7-bit value passthrough).
public enum DrumKeyParameter: UInt8, Sendable, Equatable, CaseIterable {
    /// 18h: semitones, 64 center.
    case pitchCoarse
    /// 19h: cents, 64 center.
    case pitchFine
    /// 1Ah: 127 = 0 dB gain scale.
    case level
    /// 1Ch: 1...127 (64 center); 0 = random.
    case pan
    case cutoff, resonance, attack, decay
    /// 1Dh/1Eh/1Fh: per-key multiplier of the corresponding part send (0...127).
    case reverbSend, chorusSend, delaySend
}

/// Normalized port effect state (TempoMap maps GS/XG macros into this; PresetResolver renders it).
public struct EffectParameters: Sendable, Equatable {
    public enum ReverbType: UInt8, Sendable, Equatable, CaseIterable {
        case off
        case room
        case hall
        case plate
        case delay
    }

    public var reverbType: ReverbType
    /// 0...1 return level, or up to 127/64 for GS delay characters.
    public var reverbLevel: Float
    /// 0...1 normalized decay for room, hall, and plate.
    public var reverbTime: Float
    /// Preset echo time and feedback for the `.delay` reverb character;
    /// independent of the CC94 System Delay parameters.
    public var reverbDelayTimeMs: Float = 280
    public var reverbDelayFeedback: Float = 0.35
    /// GS character 7 uses a shorter left tap; 6 stays centered.
    public var reverbDelayPanning: Bool = false
    /// Only GS 6/7 use the hardware timing and inverted feedback. A manually
    /// configured `.delay` keeps the independent, damped delay algorithm.
    public var gsReverbDelay = false
    /// GS Macro 5 uses a calibrated return; GM2 Plate and manual Plate do not.
    public var gsPlateMacro = false
    /// Keep GS registers across Character changes, even outside a delay.
    public var gsReverbPreLPF: UInt8 = 0  // 0 bypass, 1...7 progressively darker input
    public var gsReverbLevel: UInt8?
    public var gsReverbTime: UInt8 = 64
    public var gsReverbFeedback: UInt8 = 0
    /// 0...1 Chorus return gain; CC93 controls each channel's send separately.
    public var chorusLevel: Float
    /// 0...3: native; GS 4...7 and GM2 4...5 use the CC93 replacement.
    public var chorusProgram: UInt8 = 0
    /// GS chorus offsets 39, 3B...40. 0xFF keeps a macro's original settings.
    public var gsChorus = SIMD8<UInt8>(repeating: 0xFF)
    /// One EFX processor per port. Parameters 1...20 start at address 03;
    /// the rest of the DT1 block includes routing. Never infer sends from defaults.
    public var insertionType: UInt16 = 0
    public var insertionParts: UInt16 = 0
    public var insertionValues = SIMD32<UInt8>(repeating: 0xFF)
    /// Last matching MIDI input and the offsets actually heard. Keep both for
    /// chase: writing a new depth doesn't immediately reapply the input.
    package var insertionControlValues = SIMD2<Int8>.zero
    package var insertionOffsets = SIMD2<Int8>.zero
    package var insertionSelection: UInt32 = 0
    /// GS 40 01 50...5A. 0xFF means use the selected macro's preset value.
    public var gsDelay = SIMD16<UInt8>(repeating: 0xFF)
    /// Low frequency/gain, high frequency/gain (GS 40 02 00...03).
    public var gsEQ = SIMD4<UInt8>(0, 64, 0, 64)
    public var gsEQParts: UInt16 = .max
    public var xg = XGEffectParameters()
    /// Chase can cross a reset without replaying it. Restore the rack before CC sends.
    package var chaseStandard: MIDIStandard?
    public var chorusRateHz: Float
    public var chorusDepthMs: Float
    /// 0...1 System Delay send level.
    public var delayLevel: Float
    public var delayTimeMs: Float
    /// 0...1 feedback.
    public var delayFeedback: Float

    public init(
        reverbType: ReverbType, reverbLevel: Float, reverbTime: Float,
        chorusLevel: Float, chorusRateHz: Float, chorusDepthMs: Float,
        delayLevel: Float, delayTimeMs: Float, delayFeedback: Float
    ) {
        self.reverbType = reverbType
        self.reverbLevel = reverbLevel
        self.reverbTime = reverbTime
        self.chorusLevel = chorusLevel
        self.chorusRateHz = chorusRateHz
        self.chorusDepthMs = chorusDepthMs
        self.delayLevel = delayLevel
        self.delayTimeMs = delayTimeMs
        self.delayFeedback = delayFeedback
    }
}

extension EffectParameters {
    /// Type changes restore the patch and sends but retain both controllers,
    /// including their last values. A system reset replaces the whole snapshot.
    mutating func selectInsertion(_ type: UInt16) {
        insertionType = type
        let old = insertionValues
        insertionValues = .init(repeating: 0xFF)
        for i in 0x1B...0x1E { insertionValues[i] = old[i] }
        // A repeated selection settles a modulated rotary at its selected speed.
        // Retain the old reload policy for songs without EFX controllers.
        if old[0x1B] != 0xFF || old[0x1D] != 0xFF { insertionSelection &+= 1 }
        refreshInsertionOffsets()
    }

    /// SpessaSynth DefaultGSInsertion: depth zero aliases one. Truncate
    /// toward zero, then wrap to a signed byte (notably +128 becomes -128).
    mutating func refreshInsertionOffsets() {
        for slot in 0..<2 {
            let depth = insertionValues[0x1C + slot * 2]
            let amount = depth == 0xFF ? 0 : max(1, Int(depth)) - 64
            insertionOffsets[slot] = Int8(truncatingIfNeeded: amount * Int(insertionControlValues[slot]) / 63)
        }
    }

    /// FluidSynth 2.6.4 native defaults (fluid_synth.h); levels are relative to native returns.
    public static var fluidSynthDefault: EffectParameters {
        EffectParameters(
            reverbType: .hall, reverbLevel: 1, reverbTime: 0.5,
            chorusLevel: 1, chorusRateHz: 0.2, chorusDepthMs: 4.25,
            delayLevel: 0, delayTimeMs: 0, delayFeedback: 0)
    }

    /// Hall reverb and Chorus use unity return; System Delay return is off.
    /// Channels still need a nonzero send to feed each effect.
    public static var powerOnDefault: EffectParameters {
        EffectParameters(
            reverbType: .hall, reverbLevel: 1.0, reverbTime: 0.7,
            chorusLevel: 1.0, chorusRateHz: 0.9, chorusDepthMs: 1.8,
            delayLevel: 0, delayTimeMs: 300, delayFeedback: 0.35
        )
    }
}

/// 12 pitch-class cents offsets (GS/XG scale tuning). Fixed-size value type:
/// zero heap allocation, safe to copy on the audio thread.
public struct OctaveTuning: Sendable, Equatable {
    public var cents: InlineArray<12, Float>

    /// All zeros (equal temperament).
    public init() {
        cents = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    }

    /// Exactly 12 pitch-class offsets (C..B).
    public init(_ values: [Float]) {
        precondition(values.count == 12, "octave tuning needs exactly 12 values")
        cents = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        for i in 0..<12 {
            cents[i] = values[i]
        }
    }

    public subscript(pitchClass: Int) -> Float {
        get { cents[pitchClass] }
        set { cents[pitchClass] = newValue }
    }

    public static func == (lhs: OctaveTuning, rhs: OctaveTuning) -> Bool {
        // InlineArray has no Equatable conformance (Swift 6.4); compare directly.
        for i in 0..<12 {
            if lhs.cents[i] != rhs.cents[i] {
                return false
            }
        }
        return true
    }
}
