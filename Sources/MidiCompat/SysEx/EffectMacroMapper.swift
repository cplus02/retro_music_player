// SPDX-License-Identifier: GPL-3.0-or-later
// E08: GS/XG effect macro events + mapping into EffectParameters (§5.2 item 4).

import MidiEngineCore

/// One decoded effect parameter change (a single sub-address + value).
public enum EffectMacroEvent: Sendable, Equatable {
    case gsReverbMacro(UInt8)  // 40 01 30, 0-7: type + time preset.
    case gsReverbCharacter(UInt8)  // 40 01 31, 0-7: type only.
    case gsReverbLevel(UInt8)  // 40 01 33.
    case gsReverbTime(UInt8)  // 40 01 34.
    case gsReverbDelayFeedback(UInt8)  // 40 01 35.
    case gsChorusMacro(UInt8)  // 40 01 38, 0-7: character preset.
    case gsChorusLevel(UInt8)  // 40 01 3A.
    case xgReverbType(msb: UInt8, lsb: UInt8?)  // 02 01 00 (+01 when paired).
    case xgReverbReturn(UInt8)  // 02 01 0C.
    case xgChorusType(msb: UInt8, lsb: UInt8?)  // 02 01 20 (+21 when paired).
    case xgChorusReturn(UInt8)  // 02 01 2C.
    case xgVariationType(msb: UInt8, lsb: UInt8?)  // 02 01 40 (+41 when paired).
    case xgVariationReturn(UInt8)  // 02 01 56.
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
/// Curves and presets are documented E08 approximations: real devices expose
/// dozens of per-type parameters, while `EffectParameters` carries the
/// Phase 1 renderable subset.
public struct EffectMacroMapper: Sendable {
    public init() {}

    /// Applies one event to port effect state. The code is set only when a
    /// defined-but-unrenderable type is bypassed (`.unsupportedEffect`).
    /// Returns codes, not `Diagnostic` (E09 calls this on the render loop;
    /// control side formats messages with location).
    public func apply(_ event: EffectMacroEvent, onto current: EffectParameters)
        -> (EffectParameters, DiagnosticCode?)
    {
        switch event {
        case .gsReverbMacro(let macro):
            return (mapGSReverbType(macro, onto: current, presetTime: true), nil)
        case .gsReverbCharacter(let character):
            return (mapGSReverbType(character, onto: current, presetTime: false), nil)
        case .gsReverbLevel(let value):
            var next = current
            next.reverbLevel = Self.returnLevel(value)
            return (next, nil)
        case .gsReverbTime(let value):
            var next = current
            next.reverbTime = Float(value) / 127
            return (next, nil)
        case .gsReverbDelayFeedback(let value):
            var next = current
            if next.reverbType == .delay {
                next.reverbDelayFeedback = Float(value) / 127
            }
            return (next, nil)
        case .gsChorusMacro(let macro):
            return (mapGSChorusMacro(macro, onto: current), nil)
        case .gsChorusLevel(let value):
            var next = current
            next.chorusLevel = Self.returnLevel(value)
            return (next, nil)
        case .xgReverbType(let msb, _):
            return (mapXGReverbType(msb, onto: current), nil)
        case .xgReverbReturn(let value):
            var next = current
            next.reverbLevel = Self.returnLevel(value)
            return (next, nil)
        case .xgChorusType(let msb, _):
            return mapXGChorusType(msb, onto: current)
        case .xgChorusReturn(let value):
            var next = current
            next.chorusLevel = Self.returnLevel(value)
            return (next, nil)
        case .xgVariationType(let msb, _):
            return mapXGVariationType(msb, onto: current)
        case .xgVariationReturn(let value):
            var next = current
            next.delayLevel = Self.returnLevel(value)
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
            // GM2 0-5 share the GS chorus macro order.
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

    // MARK: - GS reverb (macro table: SC-55/88)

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
        case 6:  // Delay
            next.reverbType = .delay
            next.reverbDelayTimeMs = 280
            next.reverbDelayFeedback = 0.35
        case 7:  // Panning Delay
            next.reverbType = .delay
            next.reverbDelayTimeMs = 350
            next.reverbDelayFeedback = 0.4
        default:
            break  // Invalid macro: silent no-op.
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

    // MARK: - XG reverb (XG effect map, MSB families)

    private func mapXGReverbType(_ msb: UInt8, onto current: EffectParameters) -> EffectParameters {
        var next = current
        switch msb {
        case 0:
            next.reverbType = .off
        case 1:  // Hall 1/2
            next.reverbType = .hall
            next.reverbTime = 0.8
        case 2:  // Room 1/2/3
            next.reverbType = .room
            next.reverbTime = 0.45
        case 3:  // Stage 1/2
            next.reverbType = .hall
            next.reverbTime = 0.6
        case 4:  // Plate
            next.reverbType = .plate
            next.reverbTime = 0.55
        case 16:  // White Room
            next.reverbType = .room
            next.reverbTime = 0.4
        case 17:  // Tunnel
            next.reverbType = .hall
            next.reverbTime = 0.9
        case 18:  // Canyon
            next.reverbType = .hall
            next.reverbTime = 1.0
        case 19:  // Basement
            next.reverbType = .room
            next.reverbTime = 0.3
        default:
            // Spec NO EFFECT range: defined off, no diagnostic.
            next.reverbType = .off
        }
        return next
    }

    // MARK: - XG chorus (XG effect map: 65 Chorus, 66 Celeste, 67 Flanger, 68 Symphonic, 72 Phaser)

    private func mapXGChorusType(_ msb: UInt8, onto current: EffectParameters)
        -> (EffectParameters, DiagnosticCode?)
    {
        var next = current
        switch msb {
        case 65:  // Chorus 1-4
            next.chorusRateHz = 0.9
            next.chorusDepthMs = 1.8
        case 66:  // Celeste 1-4
            next.chorusRateHz = 1.2
            next.chorusDepthMs = 2.6
        case 67:  // Flanger 1-3: chorus approximation.
            next.chorusRateHz = 0.6
            next.chorusDepthMs = 1.0
        case 68:  // Symphonic: multi-voice chorus approximation.
            next.chorusRateHz = 0.7
            next.chorusDepthMs = 3.2
        case 72:  // Phaser: not chorus-like, bypass + diagnose.
            next.chorusLevel = 0
            return (next, .unsupportedEffect)
        case 0:
            next.chorusLevel = 0
        default:
            // Spec NO EFFECT range (1-64, 69-71, 73-127): defined off.
            next.chorusLevel = 0
        }
        return (next, nil)
    }

    // MARK: - XG variation (Phase 1: System Delay only)

    /// Delay-family variation MSBs: 5-8 (Delay L,C,R / L,R / Echo / Cross
    /// Delay) plus 17 (post-v1.26 Tempo Delay extension).
    private static let delayFamily: Set<UInt8> = [5, 6, 7, 8, 17]

    /// Spec NO EFFECT / THRU MSBs: silent bypass.
    private static func isThru(_ msb: UInt8) -> Bool {
        msb == 0 || msb == 64 || msb == 79 || (12...16).contains(msb)
            || (18...63).contains(msb)
    }

    private func mapXGVariationType(_ msb: UInt8, onto current: EffectParameters)
        -> (EffectParameters, DiagnosticCode?)
    {
        var next = current
        if Self.delayFamily.contains(msb) {
            switch msb {
            case 5: next.delayTimeMs = 300  // Delay L,C,R
            case 6: next.delayTimeMs = 280  // Delay L,R
            case 7: next.delayTimeMs = 350  // Echo
            case 8: next.delayTimeMs = 320  // Cross Delay
            case 17: next.delayTimeMs = 375  // Tempo Delay/Echo
            default: next.delayTimeMs = 300
            }
            next.delayFeedback = 0.35
            return (next, nil)
        }
        next.delayLevel = 0
        if Self.isThru(msb) {
            return (next, nil)
        }
        return (next, .unsupportedEffect)
    }
}
