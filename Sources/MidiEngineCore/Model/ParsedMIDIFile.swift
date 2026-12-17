// SPDX-License-Identifier: GPL-3.0-or-later
// parser output model (raw tracks + shared payload arena).
// Segments (Type 2), tempo maps, and score indices are derived downstream
//; this type stays a faithful record of the file.

/// SMF format (validated by the parser; the model only holds legal values).
public enum MIDIFileFormat: UInt16, Sendable, Equatable, CaseIterable {
    case type0 = 0
    case type1 = 1
    case type2 = 2
}

/// Time division from MThd.
public enum TimeDivision: Sendable, Equatable {
    /// Pulses per quarter note (0 is illegal and rejected by the parser).
    case ppq(UInt16)
    /// SMPTE frames/second + ticks per frame.
    case smpte(fps: SMPTEFrameRate, ticksPerFrame: UInt8)
}

/// Legal SMPTE frame rates. `-29` is exactly 30000/1001 fps (see MIDI core model/ActiveNoteTracker).
public enum SMPTEFrameRate: Int, Sendable, Equatable, CaseIterable {
    case fps24 = 24
    case fps25 = 25
    case fps29 = 29
    case fps30 = 30
}

/// FF 54 metadata (stored only; never shifts the start point).
public struct SMPTEOffset: Sendable, Equatable {
    public var hour: UInt8
    public var minute: UInt8
    public var second: UInt8
    public var frame: UInt8
    public var subFrame: UInt8

    public init(hour: UInt8, minute: UInt8, second: UInt8, frame: UInt8, subFrame: UInt8) {
        self.hour = hour
        self.minute = minute
        self.second = second
        self.frame = frame
        self.subFrame = subFrame
    }
}

/// Raw parse result: per-track events plus the shared payload arena.
/// Logical end-of-track ticks live per track (`endTick`); EOT itself is
/// not an event.
public struct ParsedMIDIFile: Sendable, Equatable {
    /// One raw track: events in file order plus its logical end tick
    /// (EOT position, or the last event when EOT is missing).
    public struct Track: Sendable, Equatable {
        public var events: [RawMIDIEvent]
        public var endTick: UInt32

        public init(events: [RawMIDIEvent] = [], endTick: UInt32 = 0) {
            self.events = events
            self.endTick = endTick
        }
    }

    public var format: MIDIFileFormat
    public var timeDivision: TimeDivision
    public var smpteOffset: SMPTEOffset?
    public var tracks: [Track]
    public var arena: PayloadArena

    public init(
        format: MIDIFileFormat,
        timeDivision: TimeDivision,
        smpteOffset: SMPTEOffset? = nil,
        tracks: [Track] = [],
        arena: PayloadArena = PayloadArena()
    ) {
        self.format = format
        self.timeDivision = timeDivision
        self.smpteOffset = smpteOffset
        self.tracks = tracks
        self.arena = arena
    }
}
