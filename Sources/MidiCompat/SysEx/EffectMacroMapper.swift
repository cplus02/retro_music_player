// SPDX-License-Identifier: GPL-3.0-or-later
// GS/XG effect macro events + mapping into EffectParameters (§5.2 item 4).

import MidiEngineCore

/// One decoded effect parameter change (a single sub-address + value).
public enum EffectMacroEvent: Sendable, Equatable {
    case gsReverbMacro(UInt8)  // 40 01 30, 0-7: type + time preset.
    case gsReverbCharacter(UInt8)  // 40 01 31, 0-7: type only.
    case gsReverbPreLPF(UInt8)  // 40 01 32, 0-7: reverb input filter.
    case gsReverbLevel(UInt8)  // 40 01 33.
    case gsReverbTime(UInt8)  // 40 01 34.
    case gsReverbDelayFeedback(UInt8)  // 40 01 35.
    case gsChorusMacro(UInt8)  // 40 01 38, 0-7: character preset.
    case gsChorusLevel(UInt8)  // 40 01 3A.
    // GM2 Global Parameter Control (7F dev 04 05), slot 01 01 reverb / 01 02 chorus.
    case gm2ReverbType(UInt8)  // pp 00: 0-4 rooms/halls, 8 plate.
    case gm2ReverbTime(UInt8)  // pp 01.
    case gm2ChorusType(UInt8)  // pp 00: 0-5 (Chorus 1-4, FB Chorus, Flanger).
    case gm2ChorusModRate(UInt8)  // pp 01: value × 0.122 Hz.
    case gm2ChorusModDepth(UInt8)  // pp 02: (value + 1) / 3.2 ms.
}

/// Maps macro/type events onto port effect state.
///
/// Type selections set character (type/time/rate/depth); return/level events
/// set levels; explicit off (or an unsupported type) bypasses the block.
/// Curves and presets are documented TempoMap approximations: real devices expose
/// dozens of per-type parameters, while `EffectParameters` carries the
/// Phase 1 renderable subset.
public struct EffectMacroMapper: Sendable {
    public init() {}

    /// Applies one event to port effect state. The code is set only when a
    /// defined-but-unrenderable type is bypassed (`.unsupportedEffect`).
    /// Returns codes, not `Diagnostic` (CompatEngine calls this on the render loop;
    /// control side formats messages with location).
    public func apply(_ event: EffectMacroEvent, onto current: EffectParameters)
        -> (EffectParameters, DiagnosticCode?)
    {
        switch event {
        case .gsReverbMacro(let macro):
            guard macro <= 7 else { return (current, nil) }
            var next = mapGSReverbType(macro, onto: current, presetTime: true)
            next.gsPlateMacro = macro == 5
            // SC-8850 pp. 80–81, 235. Character and GM2 Type aren't GS Macro writes.
            next.gsReverbPreLPF = SIMD8<UInt8>(3, 4, 0, 4, 0, 0, 0, 0)[Int(macro)]
            return (next, nil)
        case .gsReverbCharacter(let character):
            return (mapGSReverbType(character, onto: current, presetTime: false), nil)
        case .gsReverbPreLPF(let value):
            guard value <= 7 else { return (current, nil) }
            var next = current
            next.gsReverbPreLPF = value
            return (next, nil)
        case .gsReverbLevel(let value):
            var next = current
            next.gsReverbLevel = min(value, 127)
            next.reverbLevel = next.gsReverbDelay ? Float(min(value, 127)) / 64 : Self.returnLevel(value)
            return (next, nil)
        case .gsReverbTime(let value):
            var next = current
            next.gsReverbTime = min(value, 127)
            next.reverbTime = Float(next.gsReverbTime) / 127
            if next.gsReverbDelay { Self.applyGSDelay(&next) }
            return (next, nil)
        case .gsReverbDelayFeedback(let value):
            var next = current
            next.gsReverbFeedback = min(value, 127)
            if next.gsReverbDelay {
                Self.applyGSDelay(&next)
            } else if next.reverbType == .delay {
                next.reverbDelayFeedback = Float(value) / 127
            }
            return (next, nil)
        case .gsChorusMacro(let macro):
            return (mapGSChorusMacro(macro, onto: current), nil)
        case .gsChorusLevel(let value):
            var next = current
            next.chorusLevel = Self.returnLevel(value)
            return (next, nil)
        case .gm2ReverbType(let type):
            // GM2 0-4 share the GS macro order (Room 1-3, Hall 1-2); 8 = Plate.
            switch type {
            case 0...4: return (mapGSReverbType(type, onto: current, presetTime: true), nil)
            case 8: return (mapGSReverbType(5, onto: current, presetTime: true), nil)
            default: return (current, nil)  // Undefined type: silent no-op.
            }
        case .gm2ReverbTime(let value):
            var next = current
            next.reverbTime = Float(value) / 127
            return (next, nil)
        case .gm2ChorusType(let type):
            // GM2 defines only 0-5. Short Delay and FB Delay (6/7) are GS-only.
            guard type <= 5 else { return (current, nil) }
            return (mapGSChorusMacro(type, onto: current), nil)
        case .gm2ChorusModRate(let value):
            var next = current
            next.chorusRateHz = Float(value) * 0.122
            return (next, nil)
        case .gm2ChorusModDepth(let value):
            var next = current
            next.chorusDepthMs = (Float(value) + 1) / 3.2
            return (next, nil)
        }
    }

    // MARK: - Levels

    /// Return/level bytes (0-127, unity at 64) to 0...1 gain. Values above
    /// unity (+6 dB at 127) clamp to 1.0: portable gain staging must never
    /// boost into clipping on the render path.
    private static func returnLevel(_ value: UInt8) -> Float {
        min(Float(value) / 64, 1)
    }

    // MARK: - GS reverb (SC-88Pro Owner's Manual pp. 52, 194)

    // Adapted in Swift from spessasus/spessasynth_core (Apache-2.0),
    // 4a6935c3fedc48eb47b378d462e4bd26529c7779: processor.ts setReverbMacro
    // and gs/implementation/reverb.ts. Keep the independent CC94 bus untouched.
    private static func applyGSDelay(_ next: inout EffectParameters) {
        next.reverbDelayTimeMs = (13 + 112 * Float(next.gsReverbTime)) / 32
        next.reverbDelayFeedback = -31 / 63 * (Float(min(next.gsReverbFeedback, 95)) / 64)
    }

    private func mapGSReverbType(_ macro: UInt8, onto current: EffectParameters, presetTime: Bool)
        -> EffectParameters
    {
        var next = current
        switch macro {
        case 0:  // Room 1
            next.reverbType = .room
            if presetTime { next.reverbTime = 0.35 }
        case 1:  // Room 2
            next.reverbType = .room
            if presetTime { next.reverbTime = 0.45 }
        case 2:  // Room 3
            next.reverbType = .room
            if presetTime { next.reverbTime = 0.55 }
        case 3:  // Hall 1
            next.reverbType = .hall
            if presetTime { next.reverbTime = 0.7 }
        case 4:  // Hall 2
            next.reverbType = .hall
            if presetTime { next.reverbTime = 0.85 }
        case 5:  // Plate
            next.reverbType = .plate
            if presetTime { next.reverbTime = 0.6 }
        case 6, 7:  // Delay / Panning Delay
            next.reverbType = .delay
        default:
            return current  // Invalid macro: silent no-op.
        }
        // A repeated Plate Character keeps the active macro. GM2 Type selects a new preset.
        if presetTime || macro != 5 { next.gsPlateMacro = false }
        next.gsReverbDelay = next.reverbType == .delay
        next.reverbDelayPanning = macro == 7
        if presetTime {
            // Keep the GS time byte separate from the portable room/hall decay.
            next.gsReverbTime = SIMD8<UInt8>(80, 56, 72, 72, 64, 88, 32, 64)[Int(macro)]
            next.gsReverbFeedback = macro == 6 ? 40 : (macro == 7 ? 32 : 0)
            next.gsReverbLevel = 64
        }
        if next.gsReverbDelay {
            if let level = next.gsReverbLevel { next.reverbLevel = Float(level) / 64 }
            if presetTime { next.reverbTime = Float(next.gsReverbTime) / 127 }
            Self.applyGSDelay(&next)
        } else if current.gsReverbDelay {
            next.reverbLevel = min(1, next.reverbLevel)
        }
        return next
    }

    // MARK: - GS chorus (macro table: SC-55/88)

    private func mapGSChorusMacro(_ macro: UInt8, onto current: EffectParameters)
        -> EffectParameters
    {
        var next = current
        switch macro {
        case 0:  // Chorus 1
            next.chorusRateHz = 0.9
            next.chorusDepthMs = 1.8
        case 1:  // Chorus 2
            next.chorusRateHz = 1.1
            next.chorusDepthMs = 2.2
        case 2:  // Chorus 3
            next.chorusRateHz = 0.7
            next.chorusDepthMs = 3.0
        case 3:  // Chorus 4
            next.chorusRateHz = 1.4
            next.chorusDepthMs = 1.2
        case 4:  // Feedback Chorus
            next.chorusRateHz = 1.0
            next.chorusDepthMs = 2.5
        case 5:  // Flanger
            next.chorusRateHz = 0.5
            next.chorusDepthMs = 1.0
        case 6:  // Short Delay
            next.delayTimeMs = 80
            next.delayFeedback = 0
            next.delayLevel = current.chorusLevel
            next.chorusLevel = 0
        case 7:  // FB Delay
            next.delayTimeMs = 150
            next.delayFeedback = 0.45
            next.delayLevel = current.chorusLevel
            next.chorusLevel = 0
        default:
            break  // Invalid macro: silent no-op.
        }
        return next
    }
}
