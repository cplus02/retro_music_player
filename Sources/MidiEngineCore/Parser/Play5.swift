import Foundation

// SPDX-License-Identifier: GPL-3.0-or-later
// PLAY5 (elf PC-98: PLAY3/4/5.COM, MUSIC.COM) `.M` sequence → raw MIDI.
//
// A `.M` file is the byte stream the driver's int F2h handler consumes: three
// u16 offsets (FM voice table, always at 6; SSG voice table; sequence table),
// 32-byte FM voices, 8-byte SSG voices, then at the sequence table
// [tempo, beats, unit, 5 unused, 6 × u16 track offsets]. A track is one
// command per byte:
//   < 0x80     note or rest: high nibble octave, low nibble pitch code (0x0E rest)
//   0x80-0x94  duration code          0xA0-0xAF  volume 0-15
//   0xB0-0xBF  voice index            0xC0-0xCF  gate 0-15
//   0xD0-0xDF  envelope delay 0-15    0xE0       slur (tie into the next token)
//   0xF0       stop, no loop          0xF1       loop back to the track start
// State (duration, volume, voice, gate, delay) persists across tokens.
//
// What comes out is MIDI-shaped so the existing sequencer (seek, chase,
// meters, loop) works unchanged, but it is not General MIDI: the OPNA
// backend rebuilds the driver's YM2203 register writes from these events.
// One MIDI channel per .M track (0-2 FM, 3-5 SSG):
//   program change  voice index; the voice registers load right then
//   note on         key on, velocity = volume code × 8 + 4
//   note off        key off, when it names the sounding key
//   CC 16 = 1       next note on uses F-number 805 (pitch code 5)
//   CC 17 = 1       next note on continues a slur (no key on)
//   CC 19 = 0 / 1   software envelopes held / running (the envelope delay)
//   CC 20 = v       rewrite frequency and level of the sounding note
// Timing is the driver's: one Timer B interrupt processes several ticks at
// once, so events sit on sub-tick positions just ahead of their interrupt's
// end boundary, every tick distinct (PPQ 1536 = 16 sub-ticks per driver tick
// always fits the interrupt's span). The backend runs the envelope pass at
// the boundary, after every event of the interrupt.
// The voice tables and tempo byte ride a sequencer-specific meta (0x7F) in
// the arena, where the backend finds them at song open, before any event.

public enum Play5 {
    /// Driver ticks per quarter note.
    static let driverPPQ = 96
    public static let subTicksPerTick: UInt16 = 16
    public static let ppq: UInt16 = 96 * 16
    public static let masterClock = 3_993_600  // PC-98 86 board
    /// Timer B at 0xA7: 16 × (256 − N) × 12 operators × prescale 6 clocks.
    public static let irqClocks = 16 * (256 - 0xA7) * 12 * 6

    // Driver tables (PLAY5.COM ver1.00).
    public static let lenTicks: [UInt16] = [
        384, 576, 256, 192, 288, 128, 96, 144, 64, 48, 72,
        32, 24, 36, 16, 12, 18, 8, 6, 9, 4,
    ]
    public static let volumeLevel: [UInt8] = [
        1, 2, 4, 8, 11, 16, 20, 24, 32, 40, 43, 48, 52, 56, 59, 63,
    ]
    /// FM F-numbers for pitch codes 0-13 (13 reads past the table: B# is B).
    public static let fnum: [UInt16] = [
        618, 655, 694, 735, 779, 805, 825, 874, 926, 981, 1040, 1102, 1167, 1167,
    ]
    /// SSG tone periods for pitch codes 0-13, before the octave shift.
    public static let ssgPeriod: [UInt16] = [
        7564, 7152, 6748, 6370, 6006, 5668, 5668, 5356, 5056, 4772, 4502, 4254, 4032, 3782,
    ]
    /// Pitch code → semitones above C. Code 5 is a quarter-tone below F (805
    /// where F is 825, a typo in the driver's table); it is shown as F.
    public static let semitone: [UInt8] = [0, 1, 2, 3, 4, 5, 5, 6, 7, 8, 9, 10, 11, 11]
    /// Operators that carry the level, by algorithm (driver 0x4474).
    public static let carrierMask: [UInt8] = [0x08, 0x08, 0x08, 0x08, 0x0C, 0x0E, 0x0E, 0x0F]
    /// SSG mixer bits by voice flag: 0 tone+noise, 1 tone, 2 noise, 3 off.
    public static let mixerPattern: [UInt8] = [0x00, 0x08, 0x01, 0x09]

    /// Controllers the OPNA backend reads. All other MIDI semantics are absent.
    public enum CC {
        public static let quarterTone: UInt8 = 16
        public static let slur: UInt8 = 17
        public static let envelopeHold: UInt8 = 19
        public static let retouch: UInt8 = 20
    }

    /// Engine-internal markers, carried as channel pressure (forwarded by
    /// CompatEngine, ignored and never replayed by the chaser, ordered with
    /// the notes by tick). Values below 0x40 step that SSG channel's
    /// amplitude envelope by that many ticks; 0x40 runs its Timer B
    /// envelope pass, with 0x20 deactivating it first (its last token ended
    /// this interrupt, so the driver would skip the pass).
    public enum Marker {
        public static let maxSteps: UInt8 = 63
        public static let envelopePass: UInt8 = 0x40
        public static let deactivate: UInt8 = 0x20
    }

    /// Start of the voice-table meta payload in the arena.
    public static let blobMagic: [UInt8] = Array("PLAY5\u{01}".utf8)

    public static func bpm(tempo: UInt8) -> Double {
        Double(masterClock) / Double(irqClocks) * (1 + Double(tempo) / 16) * 60 / Double(driverPPQ)
    }

    /// Sub-ticks per Timer B interrupt: always an integer.
    public static func irqSubTicks(tempo: UInt8) -> Int { 16 + Int(tempo) }

    /// Chip-true pitch of a note byte (driver 0x45B1 `inc dh`): the chip
    /// block is the `.M` octave + 1, so octave 3 is block 4, middle C (MIDI 60).
    public static func midiNote(_ byte: UInt8) -> UInt8 {
        24 + 12 * (byte >> 4) + semitone[Int(byte & 0x0F)]
    }

    /// Driver 0x460C: the gate/delay step is 0 below 16 ticks (length codes
    /// 15 and 17-20), so short notes keep gate = total and delay = 0.
    public static func tickStep(total: Int) -> Int {
        let quarter = total >> 4
        return quarter == 0 ? 0 : quarter + 1
    }

    /// Driver 0x45DC: total minus (15 − gate) steps, set to 1 only once it
    /// goes negative, so the result can be 0.
    public static func gateTicks(total: Int, gate: UInt8) -> Int {
        var bx = total
        let step = tickStep(total: total)
        for _ in 0..<(15 - Int(gate)) {
            bx -= step
            if bx < 0 { return 1 }
        }
        return bx
    }

    // MARK: - Intake

    /// Header test on the raw bytes; `convert` does the full validation.
    public static func isPlay5(_ data: Data) -> Bool {
        guard data.count >= 26 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            func u16(_ offset: Int) -> Int {
                Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            }
            let fm = u16(0)
            let ssg = u16(2)
            let seq = u16(4)
            return fm == 6 && ssg > fm && seq >= ssg && seq + 20 <= data.count
                && (ssg - fm) % 32 == 0 && (seq - ssg) % 8 == 0
        }
    }

    struct Token {
        var code: UInt8
        var dur: UInt8
        var vol: UInt8
        var voice: UInt8
        var gate: UInt8
        var delay: UInt8
        /// A voice index was set since the previous token (driver flag bit 1).
        var voiceFresh: Bool
        var slur: Bool
    }

    struct Track {
        var tokens: [Token]
        var totalTicks: Int
        var loops: Bool
    }

    struct Song {
        var tempo: UInt8
        var beats: UInt8
        var unit: UInt8
        var fmVoices: [UInt8]
        var ssgVoices: [UInt8]
        var tracks: [Track]
    }

    static func parse(_ bytes: [UInt8]) -> Song? {
        guard bytes.count >= 26 else { return nil }
        func u16(_ offset: Int) -> Int {
            Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        }
        let fm = u16(0)
        let ssg = u16(2)
        let seq = u16(4)
        guard fm == 6, ssg >= fm, seq >= ssg, seq + 20 <= bytes.count,
            (ssg - fm) % 32 == 0, (seq - ssg) % 8 == 0,
            (ssg - fm) / 32 <= 16, (seq - ssg) / 8 <= 16
        else { return nil }
        var offsets: [Int] = []
        for index in 0..<6 { offsets.append(u16(seq + 8 + 2 * index)) }
        var tracks: [Track] = []
        for index in 0..<6 {
            guard offsets[index] >= 20 else { return nil }
            let start = seq + offsets[index]
            let end = index < 5 ? seq + offsets[index + 1] : bytes.count
            guard start <= end, end <= bytes.count,
                let track = tokenize(bytes, from: start, to: end)
            else { return nil }
            tracks.append(track)
        }
        return Song(
            tempo: bytes[seq], beats: bytes[seq + 1], unit: bytes[seq + 2],
            fmVoices: Array(bytes[fm..<ssg]), ssgVoices: Array(bytes[ssg..<seq]),
            tracks: tracks)
    }

    private static func tokenize(_ bytes: [UInt8], from: Int, to: Int) -> Track? {
        var tokens: [Token] = []
        var dur: UInt8 = 0xFF
        var vol: UInt8 = 0xFF
        var voice: UInt8 = 0xFF
        var gate: UInt8 = 0xFF
        var delay: UInt8 = 0xFF
        var voiceFresh = false
        var slur = false
        var tick = 0
        var index = from
        while index < to {
            let byte = bytes[index]
            index += 1
            if byte < 0x80 {
                // A note before any duration code would run the driver's
                // total counter from 0 (it wraps to 65535); refuse it.
                guard dur != 0xFF else { return nil }
                tokens.append(
                    Token(
                        code: byte, dur: dur, vol: vol, voice: voice, gate: gate,
                        delay: delay, voiceFresh: voiceFresh, slur: slur))
                voiceFresh = false
                slur = false
                tick += Int(lenTicks[Int(dur)])
            } else if byte <= 0x94 {
                dur = byte & 0x1F
            } else if byte <= 0x9F {
                return nil  // past the length table
            } else if byte <= 0xAF {
                vol = byte & 0x0F
            } else if byte <= 0xBF {
                voice = byte & 0x0F
                voiceFresh = true
            } else if byte <= 0xCF {
                gate = byte & 0x0F
            } else if byte <= 0xDF {
                delay = byte & 0x0F
            } else if byte == 0xE0 {
                slur = true
            } else if byte == 0xF0 || byte == 0xF1 {
                return Track(tokens: tokens, totalTicks: tick, loops: byte == 0xF1)
            }
            // 0xF2-0xFF: the driver skips them.
        }
        return nil  // no terminator
    }

    /// Timer B interrupts advance ((acc + tempo) >> 4) + 1 ticks; the
    /// interrupt covering a tick runs it just ahead of its end boundary.
    struct IRQGrid {
        let tempo: UInt8
        private var starts: [Int] = [0]
        private var acc = 0

        init(tempo: UInt8) { self.tempo = tempo }

        /// Interrupt index, tick offset within it, and its tick count.
        mutating func locate(tick: Int) -> (irq: Int, offset: Int, count: Int) {
            while starts[starts.count - 1] <= tick {
                acc += Int(tempo)
                let next = (acc >> 4) + 1
                acc &= 15
                starts.append(starts[starts.count - 1] + next)
            }
            var low = 0
            var high = starts.count - 1
            while low < high {
                let mid = (low + high + 1) / 2
                if starts[mid] <= tick { low = mid } else { high = mid - 1 }
            }
            return (low, tick - starts[low], starts[low + 1] - starts[low])
        }

        /// Sub-tick position of a tick: its offset ahead of the
        /// interrupt's end boundary, so every send lands before the
        /// envelope pass the backend runs there. Offsets always fit:
        /// an interrupt holds at most 17 ticks of a span of 16 + tempo.
        mutating func position(ofTick tick: Int) -> Int {
            let (irq, offset, count) = locate(tick: tick)
            return (irq + 1) * irqSubTicks(tempo: tempo) - count + offset
        }

        /// End boundary of an interrupt (envelope-pass markers).
        func boundary(ofIrq irq: Int) -> Int { (irq + 1) * irqSubTicks(tempo: tempo) }

        /// (Boundary, last tick) of every interrupt touching [0, lastTick].
        mutating func irqSpans(through lastTick: Int) -> [(boundary: Int, lastTick: Int)] {
            _ = locate(tick: lastTick)
            var out: [(boundary: Int, lastTick: Int)] = []
            var irq = 0
            while starts[irq] <= lastTick {
                out.append((boundary(ofIrq: irq), starts[irq + 1] - 1))
                irq += 1
            }
            return out
        }
    }

    /// Voice tables for the arena: magic, tempo, counts, FM voices, SSG voices.
    static func blob(_ song: Song) -> [UInt8] {
        blobMagic + [song.tempo, UInt8(song.fmVoices.count / 32), UInt8(song.ssgVoices.count / 8)]
            + song.fmVoices + song.ssgVoices
    }

    private static func inline(
        _ tick: Int, _ kind: RawMIDIEvent.Kind, _ channel: UInt8, _ data1: UInt8, _ data2: UInt8 = 0
    ) -> RawMIDIEvent {
        RawMIDIEvent(
            tick: UInt32(tick), kind: kind, channel: channel, port: 0, data1: data1,
            data2: data2, payload: .inlineValue(value: 0, length: 0))
    }

    /// SSG amplitude mirror (driver 0x4DAA): attack rises to the volume,
    /// release falls to 0; sustain and idle never step. The backend owns
    /// the identical stepping; this copy only decides where step markers
    /// go, so the two must stay in lockstep (shared vectors in the
    /// converter and backend tests).
    struct SSGSim {
        /// 0 idle, 1 attack, 2 sustain, 3 release ([si+0x1a]).
        var state: UInt8 = 0
        var acc: UInt8 = 0
        var level: UInt8 = 0
        var target: UInt8 = 0
        var attack: UInt8 = 0
        var decay: UInt8 = 0

        var stepping: Bool { state == 1 || state == 3 }

        mutating func noteStart(target: UInt8, attack: UInt8, decay: UInt8) {
            self.target = target
            self.attack = attack
            self.decay = decay
            level = 0
            acc = 0
            state = 1
        }

        mutating func retarget(target: UInt8, attack: UInt8, decay: UInt8) {
            self.target = target
            self.attack = attack
            self.decay = decay
        }

        mutating func release() { state = 3 }

        /// One driver tick. Mirrors Play5ChipDriver.ssgStep exactly.
        mutating func step() {
            guard state == 1 || state == 3 else { return }
            let sum = acc &+ (state == 1 ? attack : decay)
            guard sum >= 16 else {
                acc = sum
                return
            }
            acc = sum & 0x0F
            let delta = sum >> 4
            if state == 1 {
                level = level &+ delta
                if level >= target {
                    acc = 0
                    state = 2
                    level = target
                }
            } else {
                let (difference, borrow) = level.subtractingReportingOverflow(delta)
                if borrow {
                    acc = 0
                    state = 0
                    level = 0
                } else {
                    level = difference
                }
            }
        }
    }

    /// One .M track → channel events. Note events sit on their own tick's
    /// sub-tick position; SSG step markers cover the eventless ticks while
    /// attack/release runs; one envelope marker per interrupt per channel
    /// runs the Timer B pass at the boundary (the sort key is the
    /// position; same-tick same-channel order is emission order).
    static func channelEvents(
        _ track: Track, channel: UInt8, grid: inout IRQGrid, song: Song
    ) -> [(position: Int, event: RawMIDIEvent)] {
        var out: [(position: Int, event: RawMIDIEvent)] = []
        guard !track.tokens.isEmpty else { return out }
        let isSSG = channel >= 3
        var previousSlur = false
        var sounding: UInt8? = nil
        var sim = SSGSim()
        var tick = 0
        var totalEnds = Set<Int>()

        func put(_ at: Int, _ kind: RawMIDIEvent.Kind, _ data1: UInt8, _ data2: UInt8 = 0) {
            out.append((at, inline(at, kind, channel, data1, data2)))
        }

        /// SSG voice rates for a token (0xFF = never set: the driver's
        /// zeroed work area steps nothing).
        func rates(_ token: Token) -> (attack: UInt8, decay: UInt8) {
            guard token.voice != 0xFF else { return (0, 0) }
            let base = Int(token.voice) * 8
            guard base + 8 <= song.ssgVoices.count else { return (0, 0) }
            return (song.ssgVoices[base], song.ssgVoices[base + 1])
        }

        for token in track.tokens {
            let total = Int(lenTicks[Int(token.dur)])
            let step = tickStep(total: total)
            // Gate 0xFF (never set): the driver's latch persists across
            // songs; c=14 is the documented common value (FORMAT.md §3).
            let g = gateTicks(total: total, gate: token.gate == 0xFF ? 14 : token.gate)
            let d = Int(token.delay == 0xFF ? 0 : token.delay) * step
            let slur = token.slur
            let legato = previousSlur
            previousSlur = slur
            let isRest = token.code == 0x0E
            let t0 = tick
            let pos0 = grid.position(ofTick: t0)
            let velocity = (token.vol == 0xFF ? 0 : token.vol) * 8 + 4
            totalEnds.insert(t0 + total - 1)

            // Token start: voice registers, then level, then the note itself.
            if token.voiceFresh { put(pos0, .programChange, token.voice) }
            if isSSG {
                let vol: UInt8 = token.vol == 0xFF ? 0 : token.vol
                let (attack, decay) = rates(token)
                if !legato && !isRest {
                    sim.noteStart(target: vol, attack: attack, decay: decay)
                } else {
                    sim.retarget(target: vol, attack: attack, decay: decay)
                }
                sim.step()  // folded: the backend steps with the note event
            }
            if isRest || (legato && sounding == Play5.midiNote(token.code)) {
                // A rest, or a tie onto the same pitch: frequency and level
                // are rewritten, nothing is keyed.
                put(pos0, .controlChange, CC.retouch, velocity)
            }
            var offTick: Int? = nil
            if !isRest {
                let key = Play5.midiNote(token.code)
                if legato {
                    if sounding != key {
                        put(pos0, .controlChange, CC.slur, 1)
                        if token.code & 0x0F == 5 {
                            put(pos0, .controlChange, CC.quarterTone, 1)
                        }
                        put(pos0, .noteOn, key, velocity)
                        if token.code & 0x0F == 5 {
                            put(pos0, .controlChange, CC.quarterTone, 0)
                        }
                        put(pos0, .controlChange, CC.slur, 0)
                        if let old = sounding { put(pos0, .noteOff, old) }
                        sounding = key
                    }
                } else {
                    if token.code & 0x0F == 5 {
                        put(pos0, .controlChange, CC.quarterTone, 1)
                    }
                    put(pos0, .noteOn, key, velocity)
                    if token.code & 0x0F == 5 {
                        put(pos0, .controlChange, CC.quarterTone, 0)
                    }
                    sounding = key
                }
            }
            // The delay counter reloads on every token (driver 0x464B); the
            // envelopes run again once it hits zero on tick t0 + D − 1.
            if d > 0 {
                put(pos0, .controlChange, CC.envelopeHold, 0)
                put(grid.position(ofTick: t0 + d - 1), .controlChange, CC.envelopeHold, 1)
            }
            if !slur {
                if isSSG {
                    if !isRest {
                        // No total==1 fallback: a gate at or past the total,
                        // or a zero gate, never fires (the tone sustains).
                        if 1 <= g && g <= total - 1 { offTick = t0 + g }
                    }
                    // SSG rests decide at their gate tick (see the walk).
                } else if sounding != nil {
                    // FM falls back to the last tick of the note.
                    offTick = g >= 1 ? min(t0 + g, t0 + total - 1) : t0 + total - 1
                }
            }
            if let off = offTick, let key = sounding {
                put(grid.position(ofTick: off), .noteOff, key)
                sounding = nil
            }
            if isSSG {
                // Walk the token's ticks: off ticks fold their step into the
                // note-off; eventless stepping ticks become markers. A rest
                // cuts attack short or releases a sustain its note's own
                // gate lost; ongoing or finished release needs nothing.
                var run = 0
                var runEnd = t0
                func flushRun(at position: Int) {
                    var left = run
                    while left > 0 {
                        let n = min(left, Int(Marker.maxSteps))
                        put(position, .channelPressure, UInt8(n))
                        left -= n
                    }
                    run = 0
                }
                let restGate: Int? =
                    (isRest && !slur && 1 <= g && g <= total - 1) ? t0 + g : nil
                for t in (t0 + 1)..<(t0 + total) {
                    if t == offTick {
                        sim.release()
                        sim.step()
                        flushRun(at: grid.position(ofTick: runEnd))
                    } else if t == restGate, sim.state == 1 || sim.state == 2 {
                        if let key = sounding {
                            put(grid.position(ofTick: t), .noteOff, key)
                            sounding = nil
                        }
                        sim.release()
                        sim.step()
                        flushRun(at: grid.position(ofTick: runEnd))
                    } else if sim.stepping {
                        sim.step()
                        run += 1
                        runEnd = t
                    } else if run > 0 {
                        flushRun(at: grid.position(ofTick: runEnd))
                    }
                }
                flushRun(at: grid.position(ofTick: runEnd))
            }
            tick += total
        }
        // One envelope marker per interrupt: the Timer B pass runs at the
        // boundary, skipped while the channel is idle (its last token
        // ended, or the track did). No tail note-off: the driver leaves
        // slurred and lost-gate tails ringing into the stop or the loop.
        if tick > 0 {
            for span in grid.irqSpans(through: tick - 1) {
                let idle = span.lastTick >= tick || totalEnds.contains(span.lastTick)
                var value = Marker.envelopePass
                if idle { value |= Marker.deactivate }
                put(span.boundary, .channelPressure, value)
            }
        }
        return out
    }

    public static func convert(_ data: Data, budget: inout MemoryBudget) throws -> ParsedMIDIFile {
        let bytes = Array(data)
        guard let song = parse(bytes) else {
            throw EngineError.invalidMIDIFormat(
                "PLAY5 header present, but the sequence is malformed")
        }
        // Legal tokens are the rest (whole byte 0x0E) and pitch codes
        // 0...13 (low nibble), the only entries in the driver's 14-entry
        // pitch tables. Low nibble 14 with a nonzero octave (0x1E...0x7E)
        // is NOT a rest (isRest compares the whole byte) and low nibble 15
        // has no entry either; both would trap in midiNote (batch-4 F3).
        guard
            song.tracks.allSatisfy({ track in
                track.tokens.allSatisfy { $0.code == 0x0E || ($0.code & 0x0F) <= 13 }
            })
        else {
            throw EngineError.invalidMIDIFormat("PLAY5 pitch code out of range")
        }
        let tokenCount = song.tracks.reduce(0) { $0 + $1.tokens.count }
        let totalTicks = song.tracks.reduce(0) { $0 + $1.totalTicks }
        // Markers: one envelope pass per interrupt per channel (at most one
        // interrupt per tick) plus step runs bounded by the tick count.
        try budget.reserve(
            (tokenCount * 8 + totalTicks * 8) * MemoryLayout<RawMIDIEvent>.stride + bytes.count,
            context: "Play5.convert")

        var arena = PayloadArena()
        let blobSlice = arena.append(blob(song))
        let endTick = song.tracks.map { $0.totalTicks * Int(subTicksPerTick) }.max() ?? 0
        let names = ["FM1", "FM2", "FM3", "SSG1", "SSG2", "SSG3"]

        var conductor: [(position: Int, event: RawMIDIEvent)] = []
        let microseconds = UInt32((60_000_000 / bpm(tempo: song.tempo)).rounded())
        conductor.append(
            (
                0,
                RawMIDIEvent(
                    tick: 0, kind: .meta, channel: 0, port: 0, data1: 0x51, data2: 0,
                    payload: .inlineValue(value: microseconds, length: 3))
            ))
        if song.beats > 0, song.unit <= 6 {
            let timeSignature = UInt32(song.beats) << 24 | UInt32(song.unit) << 16 | 24 << 8 | 8
            conductor.append(
                (
                    0,
                    RawMIDIEvent(
                        tick: 0, kind: .meta, channel: 0, port: 0, data1: 0x58, data2: 0,
                        payload: .inlineValue(value: timeSignature, length: 4))
                ))
        }
        conductor.append(
            (
                0,
                RawMIDIEvent(
                    tick: 0, kind: .meta, channel: 0, port: 0, data1: 0x7F, data2: 0,
                    payload: .arena(blobSlice))
            ))

        var tracks: [ParsedMIDIFile.Track] = [
            ParsedMIDIFile.Track(events: ordered(conductor).map(\.event), endTick: UInt32(endTick))
        ]
        var grid = IRQGrid(tempo: song.tempo)
        for (index, track) in song.tracks.enumerated() {
            let nameSlice = arena.append(Array(names[index].utf8))
            let name = RawMIDIEvent(
                tick: 0, kind: .meta, channel: UInt8(index), port: 0, data1: 0x03, data2: 0,
                payload: .arena(nameSlice))
            guard !track.tokens.isEmpty else {
                tracks.append(ParsedMIDIFile.Track(events: [name], endTick: UInt32(endTick)))
                continue
            }
            var events = channelEvents(track, channel: UInt8(index), grid: &grid, song: song)
            events.append((0, name))
            let sorted = ordered(events)
            let last = sorted.last?.position ?? 0
            tracks.append(
                ParsedMIDIFile.Track(
                    events: sorted.map(\.event),
                    endTick: UInt32(max(track.totalTicks * Int(subTicksPerTick), last, endTick))))
        }
        return ParsedMIDIFile(
            format: .type1, timeDivision: .ppq(ppq), tracks: tracks, arena: arena)
    }

    /// Stable sort by position: equal positions keep the driver's order.
    private static func ordered(_ events: [(position: Int, event: RawMIDIEvent)])
        -> [(position: Int, event: RawMIDIEvent)]
    {
        events.enumerated().sorted { lhs, rhs in
            lhs.element.position != rhs.element.position
                ? lhs.element.position < rhs.element.position : lhs.offset < rhs.offset
        }.map(\.element)
    }
}
