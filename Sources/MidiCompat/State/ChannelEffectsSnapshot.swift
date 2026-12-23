// SPDX-License-Identifier: GPL-3.0-or-later

/// Destination routing, not an audio meter. A send is the direct part/EFX setting
/// or, for a cross-fed return only, the last routing control. Zero means inaudible.
public struct ChannelEffectsSnapshot: Sendable, Equatable {
    public enum ReverbType: UInt8, Sendable, Equatable {
        case off, room, hall, plate, delay, panning
    }

    public var reverbType: ReverbType
    public var chorusProgram: UInt8
    public var reverbSend: UInt8
    public var chorusSend: UInt8
    public var delaySend: UInt8
    public var eqEnabled: Bool
    public var insertionType: UInt16?

    public init(
        reverbType: ReverbType = .off, chorusProgram: UInt8 = 0,
        reverbSend: UInt8 = 0, chorusSend: UInt8 = 0, delaySend: UInt8 = 0,
        eqEnabled: Bool = false, insertionType: UInt16? = nil
    ) {
        self.reverbType = reverbType
        self.chorusProgram = chorusProgram
        self.reverbSend = reverbSend
        self.chorusSend = chorusSend
        self.delaySend = delaySend
        self.eqEnabled = eqEnabled
        self.insertionType = insertionType
    }
}

extension PortState {
    /// Report decoded routing, not measured DSP activity inside the firmware.
    package func channelEffects(_ channel: Int, capabilities: BackendCapabilities) -> ChannelEffectsSnapshot {
        let firmware = capabilities.contains(.firmwareSysEx)
        guard firmware || capabilities.contains(.nativeSynthParameters) else { return .init() }
        let fx = effectParams
        let system = firmware || capabilities.contains(.gsSystemEffects)
        let mask = UInt16(1) << channel
        let inserted = system && fx.insertionParts & mask != 0
            && GSInsertionProgram.isSupported(fx.insertionType)
        let eqAssigned = inserted ? fx.insertionValues[0x1F] != 0 : fx.gsEQParts & mask != 0
        let eq = system && eqAssigned && (fx.gsEQ[1] != 64 || fx.gsEQ[3] != 64)

        func setting(_ value: UInt8, fallback: UInt8 = 0) -> UInt8 {
            value == 0xFF ? fallback : value
        }
        func partSend(_ cc: Int) -> UInt8 {
            let value = cc == 91 ? channels[channel].effectiveReverbSend : channels[channel].controllers[cc]
            guard firmware else { return value }
            return setting(channels[channel].firmwarePartSends[cc - 91], fallback: value)
        }
        let gs = activeStandard == .gs
        var reverb = inserted ? setting(fx.insertionValues[0x17], fallback: gs ? 40 : 0)
            : partSend(91)
        let chorus = !firmware && !capabilities.contains(.chorus) ? 0
            : inserted ? setting(fx.insertionValues[0x18]) : partSend(93)
        var delay = inserted ? setting(fx.insertionValues[0x19])
            : system && gs ? partSend(94) : 0

        // Chorus and delay cross-sends precede their own return faders. Delay
        // macro 8 alone has a nonzero preset send (GSSystemDelayUnit).
        if system && chorus > 0 {
            if reverb == 0 { reverb = setting(fx.gsChorus[6]) }
            if delay == 0 { delay = setting(fx.gsChorus[7]) }
        }
        if delay > 0 {
            // Presets 0...3 use the center tap, 4...8 the sides, 9 all three.
            let macro = setting(fx.gsDelay[0])
            func tap(_ index: Int, presetOn: Bool) -> Bool {
                fx.gsDelay[index] == 0xFF ? presetOn : fx.gsDelay[index] > 0
            }
            let center = tap(5, presetOn: macro < 4 || macro == 9)
            let sides = tap(6, presetOn: macro >= 4) || tap(7, presetOn: macro >= 4)
            if !center && !sides {
                delay = 0
            } else if reverb == 0 {
                reverb = setting(fx.gsDelay[10], fallback: fx.gsDelay[0] == 8 ? 36 : 0)
            }
        }
        var type: ChannelEffectsSnapshot.ReverbType = .off
        if reverb > 0 && fx.reverbLevel > 0 && (firmware || capabilities.contains(.reverb)) {
            switch fx.reverbType {
            case .off: break
            case .room: type = .room
            case .hall: type = .hall
            case .plate: type = .plate
            case .delay: type = fx.reverbDelayPanning ? .panning : .delay
            }
        }
        return ChannelEffectsSnapshot(
            reverbType: type, chorusProgram: fx.chorusProgram,
            reverbSend: type == .off ? 0 : reverb,
            chorusSend: fx.chorusLevel > 0 ? chorus : 0,
            delaySend: fx.gsDelay[8] == 0 ? 0 : delay,
            eqEnabled: eq, insertionType: inserted ? fx.insertionType : nil
        )
    }
}
