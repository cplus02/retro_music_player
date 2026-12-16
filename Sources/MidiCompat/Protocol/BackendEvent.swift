// SPDX-License-Identifier: GPL-3.0-or-later
// E06: audio-thread event + parameter model (ENGINE_SPEC §7.1, verbatim).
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
    /// NRPN / CC71–78 轉譯結果（正規化 -1.0...+1.0）
    case voiceShaping(VoiceShapingParameter, value: Float)
    case drumKeyParameter(key: UInt8, parameter: DrumKeyParameter, value: UInt8)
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
    /// rawSysEx 後端收到原始 SysEx；mtsTuning 後端僅收到 MTS（Device ID 已改為 0x7F）
    case sysEx(SysExHandle)
}

public struct TimedBackendEvent: Sendable, Equatable {
    /// 相對本次 render 區塊起點
    public var sampleOffset: Int32
    public var port: UInt8
    public var channel: UInt8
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

/// Voice-shaping targets (§5.5 conversion table). Values arrive normalized
/// (`norm = Float(raw - 64) / 64.0`); last writer wins; only System Reset clears.
public enum VoiceShapingParameter: UInt8, Sendable, Equatable, CaseIterable {
    case filterResonance  // CC71 / NRPN 01 21
    case releaseTime  // CC72 / NRPN 01 66
    case attackTime  // CC73 / NRPN 01 63
    case filterCutoff  // CC74 / NRPN 01 20
    case decayTime  // CC75 / NRPN 01 64
    case vibratoRate  // CC76 / NRPN 01 08
    case vibratoDepth  // CC77 / NRPN 01 09
    case vibratoDelay  // CC78 / NRPN 01 0A
}

/// Per-drum-key NRPN targets (data-entry MSB raw 7-bit value passthrough).
public enum DrumKeyParameter: UInt8, Sendable, Equatable, CaseIterable {
    /// 18h: semitones, 64 center.
    case pitchCoarse
    /// 19h: cents, 64 center.
    case pitchFine
    /// 1Ah: 127 = 0 dB gain scale.
    case level
    /// 1Ch: 1...127 (64 center); 0 keeps default + diagnostic.
    case pan
    case cutoff, resonance, attack, decay
}

/// Normalized port effect state (E08 maps GS/XG macros into this; E15 renders it).
public struct EffectParameters: Sendable, Equatable {
    public enum ReverbType: UInt8, Sendable, Equatable, CaseIterable {
        case off
        case room
        case hall
        case plate
        case delay
    }

    public var xg = XGEffectState()
    public var reverbType: ReverbType
    /// 0...1 send/return level.
    public var reverbLevel: Float
    /// 0...1 normalized decay for room, hall, and plate.
    public var reverbTime: Float
    /// Preset echo time and feedback for the `.delay` reverb character;
    /// independent of the CC94 System Delay parameters.
    public var reverbDelayTimeMs: Float = 280
    public var reverbDelayFeedback: Float = 0.35
    /// 0...1 Chorus return gain; CC93 controls each channel's send separately.
    public var chorusLevel: Float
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
