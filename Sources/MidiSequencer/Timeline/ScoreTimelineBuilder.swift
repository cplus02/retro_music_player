// SPDX-License-Identifier: GPL-3.0-or-later
// E11: score timeline for ScoreView (contract A3: design package p.5).

import MidiCompat
import MidiEngineCore

/// GM family staff group (design p.5 presentation order).
public enum GMFamily: UInt8, Sendable, Equatable, CaseIterable {
    case woodwind
    case brass
    case percussion
    case keyboard
    case guitarBass
    case synth
    case strings
    case other

    /// Staff top-to-bottom order (design p.5: 木管、銅管、打擊、鍵盤、
    /// 吉他／貝斯、合成、弦樂、其他）.
    public var sortOrder: Int {
        switch self {
        case .woodwind: 0
        case .brass: 1
        case .percussion: 2
        case .keyboard: 3
        case .guitarBass: 4
        case .synth: 5
        case .strings: 6
        case .other: 7
        }
    }

    public static func of(program: UInt8) -> GMFamily {
        switch program {
        case 0...7: .keyboard
        case 8...15: .percussion
        case 16...23: .keyboard
        case 24...31: .guitarBass
        case 32...39: .guitarBass
        case 40...46: .strings
        case 47: .percussion  // Timpani
        case 48, 49: .strings
        case 50, 51: .synth  // SynthStrings
        case 52, 53: .other  // Choir/Voice
        case 54: .synth
        case 55: .other  // Orchestra Hit
        case 56...61: .brass
        case 62, 63: .synth  // SynthBrass
        case 64...79: .woodwind
        case 80...103: .synth
        case 104...111: .other  // Ethnic
        case 112...119: .percussion
        default: .other  // Sound Effects
        }
    }
}

public enum ScoreClef: String, Sendable, Equatable {
    case treble
    case bass
    case percussion
}

/// One paired note (original pitch; transposition stays a live concern).
public struct ScoreNoteSpan: Sendable, Equatable {
    public var backend: UInt8
    public var destPort: UInt8
    public var destChannel: UInt8
    public var pitch: UInt8
    public var isDrum: Bool
    public var startTick: UInt32
    public var endTick: UInt32
    public var startSeconds: Double
    public var endSeconds: Double

    public init(
        backend: UInt8, destPort: UInt8, destChannel: UInt8, pitch: UInt8, isDrum: Bool,
        startTick: UInt32, endTick: UInt32, startSeconds: Double, endSeconds: Double
    ) {
        self.backend = backend
        self.destPort = destPort
        self.destChannel = destChannel
        self.pitch = pitch
        self.isDrum = isDrum
        self.startTick = startTick
        self.endTick = endTick
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

/// One staff row: identity, instrument, range stats, clef.
public struct ScorePart: Sendable, Equatable {
    public var backend: UInt8
    public var destPort: UInt8
    public var destChannel: UInt8
    /// Drum-ness at the part's first note (clef + percussion grouping).
    public var isDrum: Bool
    /// Most-frequent (bank, program); ties resolve to the first.
    public var program: UInt8
    public var bankMSB: UInt8?
    public var bankLSB: UInt8?
    /// Standard-table preset name (SF2-name override is E19/UI business).
    public var presetName: String
    /// MT-32 only: song-aware name per program this part selected (the
    /// song's own patch/timbre-memory SysEx applied); empty for other
    /// standards. The live label uses it instead of the ROM-default name.
    public var programNames: [UInt8: String]
    public var family: GMFamily
    public var clef: ScoreClef
    public var lowPitch: UInt8
    public var highPitch: UInt8
    public var noteCount: Int

    public init(
        backend: UInt8, destPort: UInt8, destChannel: UInt8, isDrum: Bool,
        program: UInt8, bankMSB: UInt8?, bankLSB: UInt8?, presetName: String,
        family: GMFamily, clef: ScoreClef, lowPitch: UInt8, highPitch: UInt8, noteCount: Int,
        programNames: [UInt8: String] = [:]
    ) {
        self.programNames = programNames
        self.backend = backend
        self.destPort = destPort
        self.destChannel = destChannel
        self.isDrum = isDrum
        self.program = program
        self.bankMSB = bankMSB
        self.bankLSB = bankLSB
        self.presetName = presetName
        self.family = family
        self.clef = clef
        self.lowPitch = lowPitch
        self.highPitch = highPitch
        self.noteCount = noteCount
    }
}

public struct ScoreTimeline: Sendable, Equatable {
    /// Staff rows sorted by (family order, backend, port, channel).
    public var parts: [ScorePart]
    /// Spans bucketed by 0-based start measure (UI draws the visible window).
    public var notesByMeasure: [[ScoreNoteSpan]]
    public var totalMeasures: Int
    public struct SigChange: Sendable, Equatable {
        public var measure: Int
        public var numerator: Int
        public var denominator: Int

        public init(measure: Int, numerator: Int, denominator: Int) {
            self.measure = measure
            self.numerator = numerator
            self.denominator = denominator
        }
    }
    /// Time signatures by measure (initial included; staves always show one).
    public var timeSigChanges: [SigChange]

    public init(
        parts: [ScorePart], notesByMeasure: [[ScoreNoteSpan]], totalMeasures: Int,
        timeSigChanges: [SigChange]
    ) {
        self.parts = parts
        self.notesByMeasure = notesByMeasure
        self.totalMeasures = totalMeasures
        self.timeSigChanges = timeSigChanges
    }
}

/// Builds the score index from merged events. Drum-ness is simulated with
/// E09 parity (resets + rhythm/part-mode flips + MT-32 assignment gated on
/// the port standard); pairing ignores sustain (notation shows written
/// durations) and pairs unclosed notes at the last event tick (§6.2.1).
public enum ScoreTimelineBuilder {
    private struct PartKey: Hashable {
        var backend: UInt8
        var port: UInt8
        var channel: UInt8
    }

    public static func build(
        events: [MergedEvent],
        tempoMap: TempoMap,
        routing: PortRouting,
        standards: [MIDIStandard],
        arena: PayloadArena,
        endTick: UInt32
    ) -> ScoreTimeline {
        let decoder = SysExDecoder()
        let mt32Mapper = MT32FallbackMapper()
        var isDrum: [UInt16: Bool] = [:]
        func drum(_ destPort: UInt8, _ destChannel: UInt8) -> Bool {
            isDrum[UInt16(destPort) << 8 | UInt16(destChannel)] ?? (destChannel == 9)
        }
        func setDrum(_ destPort: UInt8, _ destChannel: UInt8, _ value: Bool) {
            isDrum[UInt16(destPort) << 8 | UInt16(destChannel)] = value
        }
        func destPorts(ofSource sourcePort: UInt8) -> [UInt8] {
            var seen = Set<UInt8>()
            var out: [UInt8] = []
            for channel in 0..<16 {
                if let dest = routing[sourcePort, UInt8(channel)], !seen.contains(dest.port) {
                    seen.insert(dest.port)
                    out.append(dest.port)
                }
            }
            return out
        }
        var openNotes: [PartKey: [UInt8: [(tick: UInt32, drum: Bool)]]] = [:]
        var bankMSB: [PartKey: UInt8] = [:]
        var bankLSB: [PartKey: UInt8] = [:]
        var votes: [PartKey: [VoteKey: Int]] = [:]
        var firstVote: [PartKey: VoteKey] = [:]
        // Song-aware MT-32 naming: replay the song's DT1 writes per source port.
        var mt32Naming: [UInt8: MT32PatchNaming] = [:]
        var voteNames: [PartKey: [VoteKey: String]] = [:]
        var programNames: [PartKey: [UInt8: String]] = [:]
        var spans: [ScoreNoteSpan] = []
        let lastEventTick = events.last?.event.tick ?? 0
        for merged in events {
            let event = merged.event
            switch event.kind {
            case .noteOn:
                guard let dest = routing[event.port, event.channel] else { continue }
                let key = PartKey(backend: dest.backend, port: dest.port, channel: dest.channel)
                openNotes[key, default: [:]][event.data1, default: []].append(
                    (
                        tick: event.tick, drum: drum(dest.port, dest.channel)
                    ))
            case .noteOff:
                guard let dest = routing[event.port, event.channel] else { continue }
                let key = PartKey(backend: dest.backend, port: dest.port, channel: dest.channel)
                if openNotes[key]?[event.data1]?.isEmpty == false {
                    let start = openNotes[key]![event.data1]!.removeFirst()
                    spans.append(
                        ScoreNoteSpan(
                            backend: dest.backend, destPort: dest.port, destChannel: dest.channel,
                            pitch: event.data1, isDrum: start.drum,
                            startTick: start.tick, endTick: event.tick,
                            startSeconds: tempoMap.tickToSongSeconds(start.tick),
                            endSeconds: tempoMap.tickToSongSeconds(event.tick)
                        ))
                }
            // Orphan Offs have no span.
            case .controlChange where event.data1 == 0:
                if let dest = routing[event.port, event.channel] {
                    bankMSB[
                        PartKey(backend: dest.backend, port: dest.port, channel: dest.channel)] =
                        event.data2
                }
            case .controlChange where event.data1 == 32:
                if let dest = routing[event.port, event.channel] {
                    bankLSB[
                        PartKey(backend: dest.backend, port: dest.port, channel: dest.channel)] =
                        event.data2
                }
            case .programChange:
                guard let dest = routing[event.port, event.channel] else { continue }
                let key = PartKey(backend: dest.backend, port: dest.port, channel: dest.channel)
                let vote = VoteKey(msb: bankMSB[key], lsb: bankLSB[key], program: event.data1)
                votes[key, default: [:]][vote, default: 0] += 1
                if firstVote[key] == nil { firstVote[key] = vote }
                if Int(event.port) < standards.count, standards[Int(event.port)] == .mt32 {
                    let name = (mt32Naming[event.port] ?? MT32PatchNaming()).name(program: event.data1)
                    if voteNames[key]?[vote] == nil { voteNames[key, default: [:]][vote] = name }
                    if programNames[key]?[event.data1] == nil {
                        programNames[key, default: [:]][event.data1] = name
                    }
                }
            case .sysEx:
                guard let slice = event.payloadSlice else { continue }
                if Int(event.port) < standards.count, standards[Int(event.port)] == .mt32 {
                    let bytes = arena[slice]
                    if bytes.count >= 11, bytes[bytes.startIndex] == 0xF0,
                        bytes[bytes.startIndex + 1] == 0x41, bytes[bytes.startIndex + 3] == 0x16,
                        bytes[bytes.startIndex + 4] == 0x12
                    {
                        let b = Array(bytes)
                        let address = UInt32(b[5]) << 16 | UInt32(b[6]) << 8 | UInt32(b[7])
                        mt32Naming[event.port, default: MT32PatchNaming()].apply(
                            address: address, data: Array(b[8..<(b.count - 2)]))
                    }
                }
                let decoded = decoder.decode(arena[slice]).events
                for item in decoded {
                    switch item {
                    case .reset:
                        for destPort in destPorts(ofSource: event.port) {
                            for channel in 0..<16 {
                                setDrum(destPort, UInt8(channel), channel == 9)
                            }
                        }
                    case .gsRhythmPart(let channel, let drum, _):
                        if let dest = routing[event.port, channel] {
                            setDrum(dest.port, dest.channel, drum)
                        }
                    case .xgPartMode(let channel, let mode):
                        if let dest = routing[event.port, channel] {
                            setDrum(dest.port, dest.channel, mode.isDrum)
                        }
                    case .mt32ChannelAssignment(let assignment):
                        guard Int(event.port) < standards.count,
                            standards[Int(event.port)] == .mt32
                        else { continue }
                        for destPort in destPorts(ofSource: event.port) {
                            let map = mt32Mapper.partMap(assignment: assignment)
                            for channel in 0..<16 {
                                setDrum(destPort, UInt8(channel), map[channel] == 8)
                            }
                        }
                    default:
                        break
                    }
                }
            default:
                break
            }
        }
        // Unclosed notes end at the last event tick (§6.2.1).
        for (key, byPitch) in openNotes {
            for (pitch, starts) in byPitch {
                for start in starts {
                    spans.append(
                        ScoreNoteSpan(
                            backend: key.backend, destPort: key.port, destChannel: key.channel,
                            pitch: pitch, isDrum: start.drum,
                            startTick: start.tick, endTick: lastEventTick,
                            startSeconds: tempoMap.tickToSongSeconds(start.tick),
                            endSeconds: tempoMap.tickToSongSeconds(lastEventTick)
                        ))
                }
            }
        }
        spans.sort {
            ($0.startTick, $0.destPort, $0.destChannel, $0.pitch)
                < ($1.startTick, $1.destPort, $1.destChannel, $1.pitch)
        }
        // Parts: channels with >= 1 span.
        var byPart: [PartKey: [ScoreNoteSpan]] = [:]
        for span in spans {
            byPart[
                PartKey(backend: span.backend, port: span.destPort, channel: span.destChannel),
                default: [],
            ].append(span)
        }
        var parts: [ScorePart] = []
        for (key, partSpans) in byPart {
            let vote = mostFrequent(votes[key] ?? [:], first: firstVote[key])
            let drum = partSpans[0].isDrum
            let pitches = partSpans.map { Int($0.pitch) }
            let average = pitches.reduce(0, +) / max(1, pitches.count)
            let family: GMFamily = drum ? .percussion : .of(program: vote.program)
            let clef: ScoreClef = drum ? .percussion : (average < 60 ? .bass : .treble)
            let standard =
                routing.initialStandards.first {
                    $0.backend == key.backend && $0.port == key.port
                }?.standard ?? .gm1
            parts.append(
                ScorePart(
                    backend: key.backend, destPort: key.port, destChannel: key.channel,
                    isDrum: drum, program: vote.program, bankMSB: vote.msb, bankLSB: vote.lsb,
                    presetName: (!drum
                        ? voteNames[key]?[VoteKey(msb: vote.msb, lsb: vote.lsb, program: vote.program)]
                        : nil)
                        ?? presetName(
                            standard: standard, isDrum: drum, bankMSB: vote.msb, program: vote.program
                        ),
                    family: family, clef: clef,
                    lowPitch: UInt8(pitches.min() ?? 0), highPitch: UInt8(pitches.max() ?? 0),
                    noteCount: partSpans.count,
                    programNames: programNames[key] ?? [:]
                ))
        }
        parts.sort {
            ($0.family.sortOrder, $0.backend, $0.destPort, $0.destChannel)
                < ($1.family.sortOrder, $1.backend, $1.destPort, $1.destChannel)
        }
        // Measure buckets.
        let totalMeasures = tempoMap.measureAndBeat(atTick: endTick).measure + 1
        var notesByMeasure = [[ScoreNoteSpan]](
            repeating: [], count: max(1, totalMeasures)
        )
        for span in spans {
            let measure = tempoMap.measureAndBeat(atTick: span.startTick).measure
            if measure < notesByMeasure.count {
                notesByMeasure[measure].append(span)
            }
        }
        let timeSigChanges = tempoMap.sigSegments.map {
            ScoreTimeline.SigChange(
                measure: $0.startMeasure, numerator: $0.numerator, denominator: $0.denominator
            )
        }
        return ScoreTimeline(
            parts: parts, notesByMeasure: notesByMeasure,
            totalMeasures: notesByMeasure.count, timeSigChanges: timeSigChanges
        )
    }

    private struct ProgramVote {
        var msb: UInt8?
        var lsb: UInt8?
        var program: UInt8
    }

    private static func mostFrequent(
        _ counts: [VoteKey: Int], first: VoteKey?
    ) -> ProgramVote {
        var best = first
        var bestCount = -1
        for (vote, count) in counts {
            if count > bestCount {
                bestCount = count
                best = vote
            }
        }
        let selected = best ?? VoteKey(msb: nil, lsb: nil, program: 0)
        return ProgramVote(msb: selected.msb, lsb: selected.lsb, program: selected.program)
    }

    private struct VoteKey: Hashable {
        var msb: UInt8?
        var lsb: UInt8?
        var program: UInt8
    }

    private static func presetName(
        standard: MIDIStandard, isDrum: Bool, bankMSB: UInt8?, program: UInt8
    ) -> String {
        if isDrum {
            switch standard {
            case .gs:
                return PresetTables.gsKitName(program: program) ?? "Drums"
            case .xg:
                return PresetTables.xgKitName(msb: 127, lsb: 0, program: program)
                    ?? PresetTables.xgKitName(msb: 126, lsb: 0, program: program) ?? "Drums"
            default:
                return "Drums"
            }
        }
        if standard == .xg, bankMSB == 64 {
            return PresetTables.xgSFXName(program: program) ?? PresetTables.gmName(program: program)
        }
        if standard == .mt32 {
            return PresetTables.mt32Name(program: program)
        }
        return PresetTables.gmName(program: program)
    }
}
