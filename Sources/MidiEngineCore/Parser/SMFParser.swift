// SPDX-License-Identifier: GPL-3.0-or-later
// defensive SMF Type 0/1/2 parser (ENGINE_SPEC §4.1 items 1-6).
//
// Charging policy: every stored event reserves 16 bytes, every arena
// payload its exact size, every diagnostic 128 bytes — all BEFORE the
// allocation lands (reserve-then-commit). Input bytes are charged by the
// loader, not here. Array-growth slack (≤3x transient per track during
// doubling) is accepted imprecision: the budget guards steady-state
// exhaustion, and transients stay proportional to real input.
// Malformations become diagnostics; only incoherent headers, count
// overruns, and budget exhaustion throw.
//
// Recovery model: event ticks are tentative until the event is fully
// consumed (garbage deltas never shift the timeline). Unparseable bodies
// first try MTrk resync (event-start rewind), then either bounded-skip
// (bare data bytes: alignment likely fine) or abort-and-truncate
// (overruns: alignment untrustworthy).

import Foundation

public struct SMFParser: Sendable {
    public var limits: ParserLimits
    public var lenientRunningStatus: Bool

    public init(
        limits: ParserLimits = ParserLimits(), lenientRunningStatus: Bool = true
    ) {
        self.limits = limits
        self.lenientRunningStatus = lenientRunningStatus
    }

    /// Parse SMF bytes into raw tracks. See file header for the
    /// throw-vs-diagnose contract.
    public func parse(
        _ data: Data, budget: inout MemoryBudget
    ) throws -> (file: ParsedMIDIFile, diagnostics: [Diagnostic]) {
        var outBudget = budget
        defer { budget = outBudget }
        return try data.withUnsafeBytes { raw in
            let worker = Worker(
                bytes: raw, limits: limits,
                lenient: lenientRunningStatus, budget: outBudget
            )
            defer { outBudget = worker.budget }
            let file = try worker.parseFile()
            return (file, worker.diagnostics)
        }
    }
}

// MARK: - worker (borrows the input buffer; single-threaded, never escapes)

private final class Worker {
    let bytes: UnsafeRawBufferPointer
    let limits: ParserLimits
    let lenient: Bool
    var budget: MemoryBudget
    var diagnostics: [Diagnostic] = []
    var arena = PayloadArena()
    var totalEvents = 0
    var smpteOffset: SMPTEOffset?

    struct TrackState {
        var events: [RawMIDIEvent] = []
        var tick: UInt32 = 0
        var lastStatus: UInt8?
        var preMetaStatus: UInt8?
        var justAfterMeta = false
        var port: UInt8 = 0
        var prefix: UInt8 = 0
        var pending: [(start: Int, length: Int)]?
        var sawEOT = false
        var skippedStreak = 0
    }
    var track = TrackState()

    init(
        bytes: UnsafeRawBufferPointer, limits: ParserLimits, lenient: Bool,
        budget: MemoryBudget
    ) {
        self.bytes = bytes
        self.limits = limits
        self.lenient = lenient
        self.budget = budget
    }

    var fileSize: Int { bytes.count }

    @inline(__always) func byte(at i: Int) -> UInt8 { bytes[i] }

    func be16(at i: Int) -> UInt16 {
        UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
    }

    func be32(at i: Int) -> UInt32 {
        UInt32(bytes[i]) << 24 | UInt32(bytes[i + 1]) << 16 | UInt32(bytes[i + 2]) << 8
            | UInt32(bytes[i + 3])
    }

    func isMTrk(at i: Int) -> Bool {
        i + 4 <= fileSize && bytes[i] == 0x4D && bytes[i + 1] == 0x54
            && bytes[i + 2] == 0x72 && bytes[i + 3] == 0x6B
    }

    // MARK: helpers

    func addDiagnostic(
        _ code: DiagnosticCode, track: Int?, byteOffset: Int?, message: String
    ) throws {
        try budget.reserve(128, context: "diagnostic")
        diagnostics.append(
            Diagnostic(
                severity: .warning, code: code,
                location: DiagnosticLocation(track: track, byteOffset: byteOffset),
                message: message
            )
        )
    }

    func appendArena<S: Collection>(_ newBytes: S, context: String) throws -> PayloadSlice
    where S.Element == UInt8 {
        try budget.reserve(newBytes.count, context: context)
        return arena.append(newBytes)
    }

    func storeEvent(
        kind: RawMIDIEvent.Kind, channel: UInt8, data1: UInt8, data2: UInt8,
        payload: EventPayload, tick: UInt32
    ) throws {
        totalEvents += 1
        guard totalEvents <= limits.maxTotalEvents else {
            throw EngineError.limitExceeded("event count exceeds \(limits.maxTotalEvents)")
        }
        try budget.reserve(16, context: "track event")
        track.events.append(
            RawMIDIEvent(
                tick: tick, kind: kind, channel: channel, port: track.port,
                data1: data1, data2: data2, payload: payload
            )
        )
        track.skippedStreak = 0
    }

    /// VLQ reader: value (0 when malformed), next position, malformed flag.
    /// Consumes 1-4 bytes; never traps; malformed windows still advance.
    func readVLQ(at pos: Int, end: Int) -> (value: UInt32, next: Int, malformed: Bool) {
        var value: UInt32 = 0
        var p = pos
        var count = 0
        while p < end && count < 4 {
            let b = bytes[p]
            p += 1
            count += 1
            value = (value << 7) | UInt32(b & 0x7F)
            if b & 0x80 == 0 {
                return (value, p, false)
            }
        }
        return (0, p, true)
    }

    func voiceDataLength(_ status: UInt8) -> Int {
        (status & 0xF0 == 0xC0 || status & 0xF0 == 0xD0) ? 1 : 2
    }

    func storeVoice(status: UInt8, d1: UInt8, d2: UInt8, tick: UInt32) throws {
        let channel = status & 0x0F
        let kind: RawMIDIEvent.Kind
        let v1: UInt8
        let v2: UInt8
        switch status & 0xF0 {
        case 0x80: (kind, v1, v2) = (.noteOff, d1, d2)
        case 0x90: (kind, v1, v2) = d2 == 0 ? (.noteOff, d1, 0) : (.noteOn, d1, d2)
        case 0xA0: (kind, v1, v2) = (.polyPressure, d1, d2)
        case 0xB0: (kind, v1, v2) = (.controlChange, d1, d2)
        case 0xC0: (kind, v1, v2) = (.programChange, d1, 0)
        case 0xD0: (kind, v1, v2) = (.channelPressure, d1, 0)
        default: (kind, v1, v2) = (.pitchBend, d1, d2)
        }
        try storeEvent(
            kind: kind, channel: channel, data1: v1, data2: v2,
            payload: .inlineValue(value: 0, length: 0), tick: tick
        )
        track.lastStatus = status
        track.tick = tick
    }

    /// Sane resync target at `i`: literal MTrk + length inside the file.
    func resyncTarget(at i: Int) -> Int? {
        guard isMTrk(at: i), i + 8 <= fileSize else { return nil }
        let declared = be32(at: i + 4)
        guard i + 8 + Int(declared) <= fileSize else { return nil }
        return i
    }

    /// Dispatch `pending` terminated with F0 (no-op when empty).
    func terminatePending(at tick: UInt32, index: Int, byteOffset: Int?) throws {
        guard let parts = track.pending else { return }
        track.pending = nil
        var message: [UInt8] = [0xF0]
        for (start, length) in parts {
            message.append(contentsOf: bytes[start..<(start + length)])
        }
        message.append(0xF7)
        let slice = try appendArena(message, context: "unterminated sysex")
        try storeEvent(
            kind: .sysEx, channel: track.prefix, data1: 0, data2: 0,
            payload: .arena(slice), tick: tick
        )
        try addDiagnostic(
            .unterminatedSysEx, track: index, byteOffset: byteOffset,
            message: "F0 terminated at boundary"
        )
    }

    // MARK: file level

    func parseFile() throws -> ParsedMIDIFile {
        let n = fileSize
        var headerAt: Int?
        var i = 0
        while i + 4 <= n && i < limits.maxHeaderSearchBytes {
            if bytes[i] == 0x4D && bytes[i + 1] == 0x54 && bytes[i + 2] == 0x68
                && bytes[i + 3] == 0x64
            {
                headerAt = i
                break
            }
            i += 1
        }
        guard let h = headerAt else {
            throw EngineError.invalidMIDIFormat("MThd not found")
        }
        guard h + 14 <= n else {
            throw EngineError.invalidMIDIFormat("truncated MThd")
        }
        let headerLength = be32(at: h + 4)
        guard headerLength >= 6 else {
            throw EngineError.invalidMIDIFormat("MThd length \(headerLength) < 6")
        }
        let formatRaw = be16(at: h + 8)
        guard let format = MIDIFileFormat(rawValue: formatRaw) else {
            throw EngineError.invalidMIDIFormat("bad format \(formatRaw)")
        }
        let trackCount = Int(be16(at: h + 10))
        guard trackCount <= limits.maxTrackCount else {
            throw EngineError.limitExceeded(
                "track count \(trackCount) > \(limits.maxTrackCount)"
            )
        }
        let divisionRaw = be16(at: h + 12)
        let division: TimeDivision
        if divisionRaw & 0x8000 == 0 {
            guard divisionRaw != 0 else {
                throw EngineError.invalidMIDIFormat("ppq division 0")
            }
            division = .ppq(divisionRaw)
        } else {
            let fps = Int(Int8(bitPattern: UInt8(divisionRaw >> 8)))
            let rate: SMPTEFrameRate
            switch fps {
            case -24: rate = .fps24
            case -25: rate = .fps25
            case -29: rate = .fps29
            case -30: rate = .fps30
            default:
                throw EngineError.invalidMIDIFormat("bad SMPTE fps \(fps)")
            }
            let ticksPerFrame = UInt8(divisionRaw & 0xFF)
            guard ticksPerFrame != 0 else {
                throw EngineError.invalidMIDIFormat("SMPTE ticks per frame 0")
            }
            division = .smpte(fps: rate, ticksPerFrame: ticksPerFrame)
        }
        var pos = min(h + 8 + Int(headerLength), n)
        let (listBytes, listOverflow) = trackCount.multipliedReportingOverflow(by: 16)
        guard !listOverflow else {
            throw EngineError.limitExceeded("track list too large")
        }
        try budget.reserve(listBytes, context: "track list")
        var tracks: [ParsedMIDIFile.Track] = []
        tracks.reserveCapacity(trackCount)
        while tracks.count < trackCount {
            guard pos + 8 <= n else {
                if tracks.isEmpty {
                    throw EngineError.invalidMIDIFormat("no tracks found")
                }
                try addDiagnostic(
                    .truncatedTrack, track: tracks.count, byteOffset: pos,
                    message: "expected \(trackCount) tracks, found \(tracks.count)"
                )
                break
            }
            if isMTrk(at: pos) {
                let declared = be32(at: pos + 4)
                let bodyStart = pos + 8
                let bodyEnd = min(bodyStart + Int(declared), n)
                let (track, resync) = try parseTrack(
                    start: bodyStart, end: bodyEnd, index: tracks.count
                )
                tracks.append(track)
                pos = resync ?? bodyEnd
            } else {
                let declared = be32(at: pos + 4)
                pos = min(pos + 8 + Int(declared), n)
            }
        }
        if pos < n {
            try addDiagnostic(
                .trailingGarbage, track: nil, byteOffset: pos,
                message: "\(n - pos) trailing bytes ignored"
            )
        }
        return ParsedMIDIFile(
            format: format, timeDivision: division, smpteOffset: smpteOffset,
            tracks: tracks, arena: arena
        )
    }

    // MARK: track level

    enum Step {
        case next(Int)
        case stopTrack(endTick: UInt32)
        case resync(Int)
        case abort
    }

    func parseTrack(start: Int, end: Int, index: Int) throws -> (ParsedMIDIFile.Track, Int?) {
        track = TrackState()
        var pos = start
        var endTick: UInt32 = 0
        var resyncAt: Int?
        var stoppedEarly = false
        trackLoop: while pos < end {
            let eventStart = pos
            let afterMeta = track.justAfterMeta
            track.justAfterMeta = false
            let (delta, p1, malformed) = readVLQ(at: pos, end: end)
            if malformed {
                try addDiagnostic(
                    .malformedVLQ, track: index, byteOffset: eventStart,
                    message: "bad delta VLQ"
                )
            }
            let tentative64 = UInt64(track.tick) + UInt64(delta)
            guard tentative64 <= UInt64(UInt32.max) else {
                throw EngineError.limitExceeded("tick overflow in track \(index)")
            }
            let tentative = UInt32(tentative64)
            pos = p1
            guard pos < end else {
                break trackLoop  // Dangling delta: dropped (missingEOT below).
            }
            let status = bytes[pos]
            let outcome = try stepEvent(
                status: status, afterMeta: afterMeta, tentative: tentative,
                pos: pos + 1, end: end, eventStart: eventStart, index: index
            )
            switch outcome {
            case .next(let p):
                pos = p
            case .stopTrack(let t):
                endTick = t
                stoppedEarly = true
                break trackLoop
            case .resync(let r):
                endTick = track.tick
                resyncAt = r
                stoppedEarly = true
                break trackLoop
            case .abort:
                endTick = track.tick
                stoppedEarly = true
                break trackLoop
            }
        }
        if !stoppedEarly {
            endTick = track.tick
        }
        // Every exit path funnels here: terminate dangling SysEx (no-op
        // unless pending) and flag a missing EOT (no-op when sawEOT).
        try terminatePending(at: track.tick, index: index, byteOffset: end)
        if !track.sawEOT {
            try addDiagnostic(
                .missingEndOfTrack, track: index, byteOffset: end,
                message: "missing FF 2F 00"
            )
        }
        return (ParsedMIDIFile.Track(events: track.events, endTick: endTick), resyncAt)
    }

    /// Bare data bytes with no usable status, or zero-length fields:
    /// resync if sane, else bounded-skip (alignment likely fine).
    func failAmbiguous(eventStart: Int, index: Int) throws -> Step {
        if let r = resyncTarget(at: eventStart) {
            try addDiagnostic(
                .truncatedTrack, track: index, byteOffset: eventStart,
                message: "resync at byte \(r)"
            )
            return .resync(r)
        }
        track.skippedStreak += 1
        if track.skippedStreak > limits.maxConsecutiveSkippedBytes {
            try addDiagnostic(
                .truncatedTrack, track: index, byteOffset: eventStart,
                message: "unrecoverable bytes, rest of chunk ignored"
            )
            return .abort
        }
        return .next(eventStart + 1)
    }

    /// Event needs bytes past the chunk end: resync if sane, else stop.
    func failOverrun(eventStart: Int, index: Int) throws -> Step {
        if let r = resyncTarget(at: eventStart) {
            try addDiagnostic(
                .truncatedTrack, track: index, byteOffset: eventStart,
                message: "resync at byte \(r)"
            )
            return .resync(r)
        }
        try addDiagnostic(
            .truncatedTrack, track: index, byteOffset: eventStart,
            message: "event overruns chunk end"
        )
        return .abort
    }

    // pos = first byte AFTER status.
    func stepEvent(
        status: UInt8, afterMeta: Bool, tentative: UInt32, pos: Int, end: Int,
        eventStart: Int, index: Int
    ) throws -> Step {
        switch status {
        case 0xFF:
            return try stepMeta(
                tentative: tentative, pos: pos, end: end, eventStart: eventStart,
                index: index
            )
        case 0xF0:
            return try stepSysExStart(
                tentative: tentative, pos: pos, end: end, eventStart: eventStart,
                index: index
            )
        case 0xF7:
            return try stepSysExContinue(
                tentative: tentative, pos: pos, end: end, eventStart: eventStart,
                index: index
            )
        case 0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6,
            0xF8, 0xF9, 0xFA, 0xFB, 0xFC, 0xFD, 0xFE:
            let skip: Int
            switch status {
            case 0xF1, 0xF3: skip = 1
            case 0xF2: skip = 2
            default: skip = 0
            }
            guard pos + skip <= end else {
                return try failOverrun(eventStart: eventStart, index: index)
            }
            track.lastStatus = nil
            track.tick = tentative
            track.skippedStreak = 0
            return .next(pos + skip)
        case 0x80...0xEF:
            let need = voiceDataLength(status)
            guard pos + need <= end else {
                return try failOverrun(eventStart: eventStart, index: index)
            }
            let d1 = bytes[pos]
            let d2 = need == 2 ? bytes[pos + 1] : 0
            guard d1 < 0x80 && (need == 1 || d2 < 0x80) else {
                return try failAmbiguous(eventStart: eventStart, index: index)
            }
            try storeVoice(status: status, d1: d1, d2: d2, tick: tentative)
            return .next(pos + need)
        default:  // 0x00-0x7F: bare data byte.
            let recovered: UInt8?
            if afterMeta && lenient {
                recovered = track.preMetaStatus
            } else {
                recovered = track.lastStatus
            }
            guard let running = recovered else {
                return try failAmbiguous(eventStart: eventStart, index: index)
            }
            let need = voiceDataLength(running)
            guard pos + (need - 1) <= end else {
                return try failOverrun(eventStart: eventStart, index: index)
            }
            let d2 = need == 2 ? bytes[pos] : 0
            guard need == 1 || d2 < 0x80 else {
                return try failAmbiguous(eventStart: eventStart, index: index)
            }
            if afterMeta && lenient {
                try addDiagnostic(
                    .runningStatusRecovered, track: index, byteOffset: eventStart,
                    message: "recovered status after meta"
                )
            }
            try storeVoice(status: running, d1: status, d2: d2, tick: tentative)
            return .next(pos + (need - 1))
        }
    }

    func stepMeta(
        tentative: UInt32, pos: Int, end: Int, eventStart: Int, index: Int
    ) throws -> Step {
        guard pos < end else {
            return try failAmbiguous(eventStart: eventStart, index: index)
        }
        let type = bytes[pos]
        // Length field needs at least one byte; missing entirely means fail
        // (no fabricated empty event), present-but-malformed means empty.
        guard pos + 1 < end else {
            return try failAmbiguous(eventStart: eventStart, index: index)
        }
        let (length, p2, malformed) = readVLQ(at: pos + 1, end: end)
        if malformed {
            try addDiagnostic(
                .malformedVLQ, track: index, byteOffset: pos + 1,
                message: "bad meta length VLQ"
            )
        }
        let len = Int(length)
        guard p2 + len <= end else {
            return try failOverrun(eventStart: eventStart, index: index)
        }
        let afterMetaEpilogue = type != 0x2F
        switch type {
        case 0x2F:  // End of track (any declared length accepted).
            try terminatePending(at: tentative, index: index, byteOffset: eventStart)
            track.sawEOT = true
            return .stopTrack(endTick: tentative)
        case 0x51:  // Tempo: exactly 3 bytes inline, else skip.
            if len == 3 {
                let value =
                    UInt32(bytes[p2]) << 16 | UInt32(bytes[p2 + 1]) << 8
                    | UInt32(bytes[p2 + 2])
                try storeEvent(
                    kind: .meta, channel: track.prefix, data1: type, data2: 0,
                    payload: .inlineValue(value: value, length: 3), tick: tentative
                )
            }
        case 0x58:  // Time signature: exactly 4 bytes inline, else skip.
            if len == 4 {
                try storeEvent(
                    kind: .meta, channel: track.prefix, data1: type, data2: 0,
                    payload: .inlineValue(value: be32(at: p2), length: 4), tick: tentative
                )
            }
        case 0x59:  // Key signature: exactly 2 bytes inline, else skip.
            if len == 2 {
                try storeEvent(
                    kind: .meta, channel: track.prefix, data1: type, data2: 0,
                    payload: .inlineValue(value: UInt32(be16(at: p2)), length: 2),
                    tick: tentative
                )
            }
        case 0x21:  // Port prefix: consumed into track state.
            if len == 1 && bytes[p2] < 128 {
                track.port = bytes[p2]
            }
        case 0x20:  // Channel prefix: consumed into track state.
            if len == 1 && bytes[p2] < 16 {
                track.prefix = bytes[p2]
            }
        case 0x54:  // SMPTE offset: file metadata only (first wins).
            if len == 5 && smpteOffset == nil {
                smpteOffset = SMPTEOffset(
                    hour: bytes[p2], minute: bytes[p2 + 1], second: bytes[p2 + 2],
                    frame: bytes[p2 + 3], subFrame: bytes[p2 + 4]
                )
            }
        default:  // Verbatim: text family, sequencer-specific, unknown.
            let slice = try appendArena(bytes[p2..<(p2 + len)], context: "meta payload")
            try storeEvent(
                kind: .meta, channel: track.prefix, data1: type, data2: 0,
                payload: .arena(slice), tick: tentative
            )
        }
        track.preMetaStatus = track.lastStatus
        track.lastStatus = nil
        if afterMetaEpilogue {
            track.justAfterMeta = true
        }
        track.tick = tentative
        return .next(p2 + len)
    }

    func stepSysExStart(
        tentative: UInt32, pos: Int, end: Int, eventStart: Int, index: Int
    ) throws -> Step {
        guard pos < end else {
            return try failOverrun(eventStart: eventStart, index: index)
        }
        let (length, p2, malformed) = readVLQ(at: pos, end: end)
        if malformed {
            try addDiagnostic(
                .malformedVLQ, track: index, byteOffset: pos,
                message: "bad sysex length VLQ"
            )
        }
        let len = Int(length)
        guard p2 + len <= end else {
            return try failOverrun(eventStart: eventStart, index: index)
        }
        if track.pending != nil {
            try terminatePending(at: tentative, index: index, byteOffset: eventStart)
        }
        if len > 0 && bytes[p2 + len - 1] == 0xF7 {
            var message: [UInt8] = [0xF0]
            message.append(contentsOf: bytes[p2..<(p2 + len)])
            let slice = try appendArena(message, context: "sysex message")
            try storeEvent(
                kind: .sysEx, channel: track.prefix, data1: 0, data2: 0,
                payload: .arena(slice), tick: tentative
            )
        } else {
            track.pending = [(p2, len)]
        }
        track.lastStatus = nil
        track.tick = tentative
        return .next(p2 + len)
    }

    func stepSysExContinue(
        tentative: UInt32, pos: Int, end: Int, eventStart: Int, index: Int
    ) throws -> Step {
        guard pos < end else {
            return try failOverrun(eventStart: eventStart, index: index)
        }
        let (length, p2, malformed) = readVLQ(at: pos, end: end)
        if malformed {
            try addDiagnostic(
                .malformedVLQ, track: index, byteOffset: pos,
                message: "bad sysex length VLQ"
            )
        }
        let len = Int(length)
        guard p2 + len <= end else {
            return try failOverrun(eventStart: eventStart, index: index)
        }
        if track.pending != nil {
            track.pending!.append((p2, len))
            if len > 0 && bytes[p2 + len - 1] == 0xF7 {
                let parts = track.pending!
                track.pending = nil
                var message: [UInt8] = [0xF0]
                for (start, length) in parts {
                    message.append(contentsOf: bytes[start..<(start + length)])
                }
                let slice = try appendArena(message, context: "sysex message")
                try storeEvent(
                    kind: .sysEx, channel: track.prefix, data1: 0, data2: 0,
                    payload: .arena(slice), tick: tentative
                )
            }
        } else {
            let slice = try appendArena(bytes[p2..<(p2 + len)], context: "escape payload")
            try storeEvent(
                kind: .escape, channel: track.prefix, data1: 0, data2: 0,
                payload: .arena(slice), tick: tentative
            )
            try addDiagnostic(
                .unsupportedEscape, track: index, byteOffset: eventStart,
                message: "standalone F7 escape (kept for inspect, skipped at playback)"
            )
        }
        track.lastStatus = nil
        track.tick = tentative
        return .next(p2 + len)
    }
}
