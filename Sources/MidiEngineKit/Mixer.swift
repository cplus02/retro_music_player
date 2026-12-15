// SPDX-License-Identifier: GPL-3.0-or-later
// Mixer value state + pure command shaping, extracted from the engine
// facade. `Mixer` is a plain value stored on the actor: every mutation
// still happens synchronously inside the actor's setter (paired with its
// runCommand publication), so no suspension point is introduced. Saved
// transport values (tempo/transpose/loop), master-gain pending state and
// the SoundStage snapshots stay on the actor itself — load/commit read
// them inside their atomic windows.

import Foundation
import MidiAudio
import MidiSequencer

/// One channel's mute/solo identity (source → routed destination).
struct MuteKey: Hashable, Sendable {
    var sourcePort: UInt8
    var sourceChannel: UInt8
    var destBackend: Int
    var destPort: UInt8
    var destChannel: UInt8
}

/// Channel mute/solo state for the live song (cleared on unload/commit).
struct Mixer: Sendable {
    private(set) var mutedKeys: Set<MuteKey> = []
    private(set) var soloKeys: Set<MuteKey> = []

    mutating func setMuted(_ muted: Bool, key: MuteKey) {
        if muted {
            mutedKeys.insert(key)
        } else {
            mutedKeys.remove(key)
        }
    }

    mutating func setSoloed(_ soloed: Bool, key: MuteKey) {
        if soloed {
            soloKeys.insert(key)
        } else {
            soloKeys.remove(key)
        }
    }

    mutating func clear() {
        mutedKeys = []
        soloKeys = []
    }

    static func clampedTempoScale(_ scale: Double) -> Double {
        min(4, max(0.25, scale))
    }

    static func clampedTranspose(_ semitones: Int8) -> Int8 {
        min(12, max(-12, semitones))
    }

    static func clampedOplSmart(_ amount: Float) -> Float {
        min(1, max(0, amount.isFinite ? amount : 0))
    }

    static func channelMute(from key: MuteKey, enabled: Bool) -> ChannelMute {
        ChannelMute(
            sourcePort: key.sourcePort, sourceChannel: key.sourceChannel,
            destBackend: key.destBackend, destPort: key.destPort,
            destChannel: key.destChannel, enabled: enabled)
    }

    /// Routing lookup shared by mute/solo setters: nil for a dropped
    /// channel (the setters treat that as a no-op success).
    static func muteTarget(
        routing: PortRouting, sourcePort: UInt8, sourceChannel: UInt8, enabled: Bool
    ) -> (key: MuteKey, command: ChannelMute)? {
        guard let dest = routing[sourcePort, sourceChannel] else { return nil }
        let key = MuteKey(
            sourcePort: sourcePort, sourceChannel: sourceChannel,
            destBackend: Int(dest.backend), destPort: dest.port, destChannel: dest.channel)
        return (key: key, command: channelMute(from: key, enabled: enabled))
    }
}
