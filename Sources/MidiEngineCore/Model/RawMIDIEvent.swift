// SPDX-License-Identifier: GPL-3.0-or-later
// E01: compact immutable MIDI event (≤ 16 bytes, layout frozen).
//
// Layout (16 bytes, alignment 4):
//   tick: UInt32             ticks since segment start (see note below)
//   data1, data2: UInt8      voice params (key/vel, controller/value, ...)
//   kindChannel: UInt8       kind in high nibble, channel (0-15) in low nibble
//   portFlags: UInt8         bit7 = inline-payload flag, bits 0-6 = port
//   payload0, payload1: UInt32
//     arena mode   (flag 0): arena byte offset + length
//     inline mode  (flag 1): big-endian value + length (see convention)
// Payload convention (producer contract, set by the parser):
//   - channel voice events: no payload — `.inlineValue(0, 0)`.
//   - meta 0x51/0x58/0x59 (tempo, time/key signature): always inline;
//     value is the big-endian number, length its byte count (3/4/2).
//   - every other stored meta, SysEx, and escape: always arena.
//   - FF 21/20/54 are consumed by the parser (track state / file metadata)
//     and never stored as events.
// `payload` / `payloadSlice` read either mode; inline values unpack as
// big-endian per `length`.
//
// Tick range: one segment's ticks must fit UInt32 (≈ 4.4M quarter-notes at
// 960 PPQ — centuries of music). Beyond that the parser reports
// `limitExceeded` instead of wrapping.
//
// MIDI 2.0 expansion strategy (reserved, not implemented): this layout
// NEVER grows. Wider data (32-bit velocity, UMP groups) rides in
// `PayloadArena` under new `Kind` raw values 10-15; one UMP packet may fan
// out to several events sharing a tick. Precision scale-up is a load-time
// mapping, never a layout change.

/// Compact immutable MIDI event. See file header for the byte layout.
public struct RawMIDIEvent: Sendable, Equatable {
    /// Event kind (raw 10-15 reserved for MIDI 2.0 expansion).
    public enum Kind: UInt8, Sendable {
        case noteOff
        case noteOn
        case polyPressure
        case controlChange
        case programChange
        case channelPressure
        case pitchBend
        case sysEx
        case escape
        case meta
    }

    public var tick: UInt32
    public var data1: UInt8
    public var data2: UInt8
    private var kindChannel: UInt8
    private var portFlags: UInt8
    private var payload0: UInt32
    private var payload1: UInt32

    public init(
        tick: UInt32,
        kind: Kind,
        channel: UInt8,
        port: UInt8,
        data1: UInt8,
        data2: UInt8,
        payload: EventPayload
    ) {
        precondition(channel < 16, "channel must be 0-15 (meta ignores it: pass 0)")
        precondition(port < 128, "port must be 0-127 (FF 21 range)")
        self.tick = tick
        self.data1 = data1
        self.data2 = data2
        self.kindChannel = (kind.rawValue << 4) | (channel & 0x0F)
        switch payload {
        case .arena(let slice):
            self.portFlags = port & 0x7F
            self.payload0 = slice.offset
            self.payload1 = slice.length
        case .inlineValue(let value, let length):
            self.portFlags = port | 0x80
            self.payload0 = value
            self.payload1 = length
        }
    }

    public var kind: Kind {
        // Invariant: kindChannel is written only by init with a valid Kind.
        Kind(rawValue: kindChannel >> 4)!
    }

    public var channel: UInt8 {
        kindChannel & 0x0F
    }

    public var port: UInt8 {
        portFlags & 0x7F
    }

    public var isInlinePayload: Bool {
        portFlags & 0x80 != 0
    }

    public var payload: EventPayload {
        if isInlinePayload {
            .inlineValue(value: payload0, length: payload1)
        } else {
            .arena(PayloadSlice(offset: payload0, length: payload1))
        }
    }

    /// Arena slice, or nil when the payload is inlined.
    public var payloadSlice: PayloadSlice? {
        isInlinePayload ? nil : PayloadSlice(offset: payload0, length: payload1)
    }
}

/// Typed event payload: arena reference or ≤4 inline bytes + length.
public enum EventPayload: Sendable, Equatable {
    case arena(PayloadSlice)
    case inlineValue(value: UInt32, length: UInt32)
}
