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
    case xgEQ(address: UInt8, value: UInt8)
    case xgWrite(address: UInt8, value: UInt8)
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
        case .xgEQ(let a, let v):
            var next = current
            next.xg.writeEQ(a, v)
            return (next, nil)
        case .xgWrite(let a, let v):
            var next = current
            switch a {
            case 1: return apply(.xgReverbType(msb: UInt8(current.xg.reverb.type >> 8), lsb: v), onto: current)
            case 0x21: return apply(.xgChorusType(msb: UInt8(current.xg.chorus.type >> 8), lsb: v), onto: current)
            case 0x41: return apply(.xgVariationType(msb: UInt8(current.xg.variation.type >> 8), lsb: v), onto: current)
            case 0x2E: next.xg.chorusToReverb = v
            case 0x57: next.xg.variation.pan = max(1, v)
            case 0x58: next.xg.variationToReverb = v
            case 0x59: next.xg.variationToChorus = v
            case 0x00...0x15: next.xg.reverb.set(Int(a), v)
            case 0x20...0x35: next.xg.chorus.set(Int(a) - 32, v)
            default: return (current, nil)
            }
            if a < 64 || next.xg.system { next.xg.active = true }
            return (next, nil)
        case .xgReverbType(let msb, let lsb):
            var next = mapXGReverbType(msb, onto: current)
            next.xg.active = true
            next.xg.reverb.select(UInt16(msb) << 8 | UInt16(lsb ?? 0), block: 1)
            return (next, nil)
        case .xgReverbReturn(let value):
            var next = current
            next.xg.active = true
            next.xg.reverb.level = value
            next.reverbLevel = Self.returnLevel(value)
            return (next, nil)
        case .xgChorusType(let msb, let lsb):
            var next = current
            next.xg.active = true
            // Keep the legacy summary available to clients inspecting the macro.
            switch msb {
            case 65: (next.chorusRateHz, next.chorusDepthMs) = (0.9, 1.8)
            case 66: (next.chorusRateHz, next.chorusDepthMs) = (1.2, 2.6)
            case 67: (next.chorusRateHz, next.chorusDepthMs) = (0.6, 1)
            case 68: (next.chorusRateHz, next.chorusDepthMs) = (0.7, 3.2)
            case 0: next.chorusLevel = 0
            default: break
            }
            next.xg.chorus.select(UInt16(msb) << 8 | UInt16(lsb ?? 0), block: 2)
            return (next, nil)
        case .xgChorusReturn(let value):
            var next = current
            next.xg.active = true
            next.xg.chorus.level = value
            next.chorusLevel = Self.returnLevel(value)
            return (next, nil)
        case .xgVariationType(let msb, let lsb):
            var next = current
            let id = UInt16(msb) << 8 | UInt16(lsb ?? 0)
            next.xg.variation.select(id, block: 4)
            if (5...8).contains(msb), id & 255 == 0 {
                next.delayTimeMs = msb == 6 ? 280 : msb == 7 ? 350 : msb == 8 ? 320 : 300
                next.delayFeedback = 0.35
                return (next, nil)
            }
            next.delayLevel = 0
            let pending = XGEffectTable.model(id) != nil && !XGEffectTable.hasVariationDSP(id)
            return (next, pending ? .xgVariationNotImplemented : nil)
        case .xgVariationReturn(let value):
            var next = current
            next.xg.variation.level = value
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

}

extension XGEffectTable {
    public static func hasVariationDSP(_ id: UInt16) -> Bool {
        switch id {
        case 0, 0x4000,
             0x4100, 0x4101, 0x4102, 0x4108, 0x4200, 0x4201, 0x4202, 0x4208, 0x4300, 0x4301, 0x4308, 0x4400, 0x4800, 0x4808, 0x5700, 0x4600, 0x4700,
             0x0100, 0x0101, 0x0200, 0x0201, 0x0202, 0x0300, 0x0301, 0x0400,
             0x1000, 0x1100, 0x1200, 0x1300, 0x0900, 0x0901, 0x0A00, 0x0B00,
             0x0500, 0x0600, 0x0700, 0x0800, 0x1400, 0x1401, 0x1402,
             0x4900, 0x4901, 0x4A00, 0x4B00,
             0x4C00, 0x4D00, 0x4E00, 0x5200, 0x5208, 0x5300, 0x5400, 0x5100,
             0x4E01, 0x4E02, 0x5201, 0x5202, 0x5F00, 0x5F01, 0x6000, 0x6001, 0x6100, 0x6101:
            return true
        default: return false
        }
    }
}
