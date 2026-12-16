import Foundation

// SPDX-License-Identifier: GPL-3.0-or-later
// Dragon Knight 4 (PC-98, 1994, elf/Witch MUSIC.BIN v0.38) `.M` sequence decoder.
//
// Shares the YM2203 (OPNA) synthesis layer with PLAY5 via MIDI-shaped events
// and an arena voice blob ("DK4M\x01"). All estimated/uncalibrated constants
// live in `DK4.Calibration` so tuning after listening changes one place.

public enum DK4 {
    /// Sequence ticks per quarter note (verified across 57 DK4 `.M` files).
    public static let ppq: UInt16 = 48
    /// Start of the DK4 voice-bank meta payload in the arena.
    public static let blobMagic: [UInt8] = Array("DK4M\u{01}".utf8)

    /// Controllers the OPNA backend reads in DK4 mode. Non-OPNA backends ignore them.
    public enum CC {
        /// Exact DK4 volume level (f1/fb), clamped to 0...127.
        public static let level: UInt8 = 16
        /// 1 immediately before a tied note-on (pitch change without re-key-on), 0 after.
        public static let tie: UInt8 = 17
        /// Signed 14-bit detune (offset +8192): low 7 bits, then high 7 bits.
        public static let detuneLo: UInt8 = 18
        public static let detuneHi: UInt8 = 19
        /// Vibrato / LFO mode from f4: 0 off, 1 mode 1, 2 mode 2.
        public static let vibrato: UInt8 = 20
        /// SSG fa envelope status: 1 = all-zero (off), 0 = non-zero (active/uncalibrated).
        public static let ssgEnvelopeOff: UInt8 = 21
    }

    // MARK: - Calibration (single place for all estimated constants)

    /// Byte-offset layout of a 25-byte DK4 FM voice (estimated, pending listening calibration).
    public struct FMVoiceLayout: Sendable, Equatable {
        /// Bytes 0..2: unknown (suspected SR or reserved).
        public var reservedPrefix: Range<Int> = 0..<3
        /// Bytes 3..6: TL (0x40+op), low 7 bits.
        public var tlOffset: Int = 3
        /// Bytes 7..10: KS/AR (0x50+op).
        public var ksArOffset: Int = 7
        /// Bytes 11..14: AM/DR (0x60+op).
        public var amDrOffset: Int = 11
        /// Bytes 15..18: SL/RR (0x80+op).
        public var slRrOffset: Int = 15
        /// Byte 19: FB/ALG (0xB0+ch).
        public var fbAlgOffset: Int = 19
        /// Bytes 20..23: DT/MUL (0x30+op).
        public var dtMulOffset: Int = 20
        /// Byte 24: unknown (suspected AMS/PMS 0xB4 or SSG-EG).
        public var trailingByteOffset: Int = 24

        public init() {}
    }

    /// Centralized calibration parameters for DK4 playback.
    /// Every constant marked uncalibrated in the format spec is exposed here.
    public struct Calibration: Sendable, Equatable {
        /// PC-98 OPN master clock in Hz.
        public var masterClock: Double = 3_993_600
        /// Numerator for `BPM = tempoNumerator / (256 - timerB)`.
        /// Default: `masterClock / (16 * 12 * 6) * 60 / 48 ≈ 4333.3333`.
        public var tempoNumerator: Double = 3_993_600.0 / (16.0 * 12.0 * 6.0) * 60.0 / 48.0
        /// Reference pitch frequency for `a4MidiNote` (default A4 = 440 Hz).
        public var a4Hz: Double = 440.0
        /// MIDI note number corresponding to `a4Hz` (default 69 = A4; 0x50 = C4 = 60).
        public var a4MidiNote: Int = 69
        /// Semitone offset applied to `octave * 12 + note` (0 maps 0x50 → MIDI 60 = C4).
        public var pitchOffsetSemitones: Int = 0
        /// SSG tone period divisor: `period = masterClock / (ssgClockDivisor * freq)`.
        /// Matches `YMFM.xcframework`'s YM2203 default prescaler (32).
        public var ssgClockDivisor: Double = 32.0
        /// YM2203 register slot order for voice bytes op1..op4:
        /// slots 0,2,1,3 → register offsets 0x30, 0x38, 0x34, 0x3C.
        public var fmOpOrder: [Int] = [0, 2, 1, 3]
        /// Byte layout for 25-byte FM voice records.
        public var fmVoiceLayout: FMVoiceLayout = FMVoiceLayout()
        /// Reference FM volume level (`f1`/`fb`) producing 0 dB extra carrier TL attenuation.
        public var fmReferenceLevel: Int = 19
        /// Carrier TL attenuation units added per volume step below `fmReferenceLevel` (1 TL = 0.75 dB).
        public var fmVolumeStepTL: Int = 3
        /// Maximum SSG amplitude level (YM2203 SSG hardware range is 0...15).
        public var ssgMaxLevel: Int = 15
        /// Cents per unit of `f2` signed 16-bit detune (uncalibrated).
        public var detuneCentsPerUnit: Double = 1.0
        /// Approximate vibrato LFO rate in Hz when `f4` mode 1 or 2 is active (uncalibrated).
        public var vibratoRateHz: Double = 6.0
        /// Approximate vibrato LFO depth in cents for `f4 01` / `f4 02` (uncalibrated).
        public var vibratoDepthCentsMode1: Double = 18.0
        public var vibratoDepthCentsMode2: Double = 35.0
        /// Ticks subtracted from note duration per `f3` gate mode unit when `mode > 0` (uncalibrated).
        public var gateSubtractPerMode: Int = 1

        public static let `default` = Calibration()

        public init() {}

        public func bpm(timerB: UInt8) -> Double {
            let divisor = max(1, 256 - Int(timerB))
            return tempoNumerator / Double(divisor)
        }
    }

    // MARK: - Format Detection (§1)

    /// Exact 4-condition header sniff distinguishing DK4 `.M` from PLAY5 `.M` and SMF:
    /// 1. byte 0 = Timer B, bytes 1..46 = 23 u16le offsets with offset[0] == 47
    /// 2. voice bank count `n = data[bankOffset]` in 1...9
    /// 3. `data.count == bankOffset + 6 + 25 * n`
    /// 4. all 11 track segments non-empty and ending with 0x00
    public static func isDK4(_ data: Data) -> Bool {
        guard data.count >= 47 + 6 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            func u16(_ offset: Int) -> Int {
                Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian)
            }
            let intro0 = u16(1)
            guard intro0 == 47 else { return false }
            let bankOffset = u16(45)
            guard bankOffset > 47, bankOffset + 6 <= data.count else { return false }
            let voiceCount = Int(raw[bankOffset])
            guard (1...9).contains(voiceCount) else { return false }
            guard data.count == bankOffset + 6 + 25 * voiceCount else { return false }

            var prevIntro = 47
            for track in 0..<11 {
                let intro = u16(1 + track * 4)
                let loop = u16(3 + track * 4)
                let nextIntro = track < 10 ? u16(1 + (track + 1) * 4) : bankOffset
                guard intro >= prevIntro, nextIntro > intro, nextIntro <= bankOffset else {
                    return false
                }
                guard raw[nextIntro - 1] == 0x00 else { return false }
                if loop != 0 {
                    guard loop >= intro, loop < nextIntro else { return false }
                }
                prevIntro = intro
            }
            return true
        }
    }

    // MARK: - Parsed Model

    public struct Segment: Sendable, Equatable {
        public var trackIndex: Int
        public var introOffset: Int
        public var loopOffset: Int
        public var endOffset: Int
        /// Total ticks from a single pass of `[introOffset, endOffset)` with repeats expanded.
        public var expandedTicks: Int
        /// Tick offset where `loopOffset` is reached on the first pass, or nil if `loopOffset == 0`.
        public var loopTick: Int?
        public var isEmpty: Bool { endOffset - introOffset <= 1 }
    }

    public struct ParsedSong: Sendable {
        public var tempo: UInt8
        public var voiceCount: Int
        /// 5-byte bank header bytes `bank[1...5]` (preserved, semantics uncalibrated).
        public var bankHeader: [UInt8]
        /// `voiceCount * 25` raw FM voice bytes.
        public var fmVoices: [UInt8]
        public var segments: [Segment]
        /// Count of unknown opcodes (`f7`, `f8`, `f9`, `fc`) seen across all segments.
        public var unknownOpcodeCounts: [UInt8: Int]
    }

    private struct TrackState {
        var voice: UInt8? = nil
        var volume: Int = 15
        var detune: Int16 = 0
        var gateMode: UInt8 = 0
        var vibratoMode: UInt8 = 0
        /// Last `f4 00` 5-byte vibrato definition (preserved, uncalibrated).
        var vibratoDef: [UInt8] = []
        /// Last SSG `fa` 6-byte envelope definition (preserved, uncalibrated).
        var ssgEnvelope: [UInt8] = []
    }

    private struct RepeatFrame {
        var bodyStart: Int
        var f6Pos: Int?
        var totalCount: Int?
        var iteration: Int
    }

    private struct PendingNote {
        var key: UInt8
        var gatedOffTick: Int
        var fullOffTick: Int
    }

    private struct DecodedTrack {
        var segment: Segment
        var events: [(tick: Int, event: RawMIDIEvent)]
        var tempoChanges: [(tick: Int, timerB: UInt8)]
        var unknownCounts: [UInt8: Int]
        /// State snapshot at `loopOffset` (unused unless extending).
        var endTick: Int
    }

    private static let maxStepsPerTrack = 500_000
    private static let maxRepeatDepth = 16

    public static func parse(_ bytes: [UInt8], calibration: Calibration = .default) -> ParsedSong? {
        guard let decoded = decodeSong(bytes, calibration: calibration, alignLoops: false) else {
            return nil
        }
        return decoded.song
    }

    public static func convert(
        _ data: Data, budget: inout MemoryBudget, calibration: Calibration = .default
    ) throws -> (file: ParsedMIDIFile, diagnostics: [Diagnostic]) {
        let bytes = Array(data)
        guard let decoded = decodeSong(bytes, calibration: calibration, alignLoops: true) else {
            throw EngineError.invalidMIDIFormat(
                "DK4 header present, but the sequence is malformed")
        }
        let song = decoded.song
        let eventCount = decoded.tracks.reduce(0) { $0 + $1.events.count }
        try budget.reserve(
            (eventCount + 64) * MemoryLayout<RawMIDIEvent>.stride + bytes.count,
            context: "DK4.convert")

        var arena = PayloadArena()
        let blobSlice = arena.append(blob(song))
        let names = ["FM1", "FM2", "FM3", "SSG1", "SSG2", "SSG3"]

        let songEndTick = decoded.songEndTick
        var conductor: [(tick: Int, event: RawMIDIEvent)] = []
        conductor.append((0, tempoMeta(tick: 0, timerB: song.tempo, calibration: calibration)))

        // Mid-song FM `fa 26 xx` tempo writes (deduplicated at identical ticks).
        var allTempos: [(tick: Int, timerB: UInt8)] = []
        for track in decoded.tracks { allTempos += track.tempoChanges }
        allTempos.sort { $0.tick < $1.tick }
        var lastTempo: (tick: Int, timerB: UInt8)? = nil
        for change in allTempos {
            if change.tick == 0 && change.timerB == song.tempo { continue }
            if let prev = lastTempo, prev.tick == change.tick, prev.timerB == change.timerB {
                continue
            }
            conductor.append(
                (change.tick, tempoMeta(tick: change.tick, timerB: change.timerB, calibration: calibration)))
            lastTempo = change
        }

        if let loopStart = decoded.songLoopStartTick, loopStart < songEndTick {
            let loopSlice = arena.append(Array("loopStart".utf8))
            conductor.append(
                (
                    loopStart,
                    RawMIDIEvent(
                        tick: UInt32(loopStart), kind: .meta, channel: 0, port: 0,
                        data1: 0x06, data2: 0, payload: .arena(loopSlice))
                ))
        }

        conductor.append(
            (
                0,
                RawMIDIEvent(
                    tick: 0, kind: .meta, channel: 0, port: 0, data1: 0x7F, data2: 0,
                    payload: .arena(blobSlice))
            ))

        var midiTracks: [ParsedMIDIFile.Track] = [
            ParsedMIDIFile.Track(
                events: stableSort(conductor).map(\.event), endTick: UInt32(songEndTick))
        ]
        for channel in 0..<6 {
            let nameSlice = arena.append(Array(names[channel].utf8))
            let nameMeta = RawMIDIEvent(
                tick: 0, kind: .meta, channel: UInt8(channel), port: 0,
                data1: 0x03, data2: 0, payload: .arena(nameSlice))
            var trackEvents = decoded.tracks[channel].events
            trackEvents.insert((0, nameMeta), at: 0)
            let sorted = stableSort(trackEvents)
            let trackEnd = max(songEndTick, sorted.last?.tick ?? 0)
            midiTracks.append(
                ParsedMIDIFile.Track(events: sorted.map(\.event), endTick: UInt32(trackEnd)))
        }

        var diagnostics: [Diagnostic] = []
        if !song.unknownOpcodeCounts.isEmpty {
            let summary = song.unknownOpcodeCounts.keys.sorted().map { op in
                String(format: "0x%02X×%d", op, song.unknownOpcodeCounts[op] ?? 0)
            }.joined(separator: ", ")
            diagnostics.append(
                Diagnostic(
                    severity: .info, code: .play5Sequence,
                    message: "DK4.M skipped uncalibrated events: \(summary)"))
        }

        let file = ParsedMIDIFile(
            format: .type1, timeDivision: .ppq(ppq), tracks: midiTracks, arena: arena)
        return (file, diagnostics)
    }

    // MARK: - Blob

    /// Arena voice blob: magic ("DK4M\x01"), tempo, voiceCount, 5-byte bankHeader, n×25 FM voices.
    static func blob(_ song: ParsedSong) -> [UInt8] {
        blobMagic + [song.tempo, UInt8(song.voiceCount)] + song.bankHeader + song.fmVoices
    }

    // MARK: - Core Decoder

    private struct DecodedSong {
        var song: ParsedSong
        var tracks: [DecodedTrack]
        var songEndTick: Int
        var songLoopStartTick: Int?
    }

    private static func u16le(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
    }

    private static func i16le(_ bytes: [UInt8], _ offset: Int) -> Int16 {
        let raw = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        return Int16(bitPattern: raw)
    }

    private static func midiNote(_ pitchByte: UInt8, calibration: Calibration) -> UInt8 {
        let octave = Int(pitchByte >> 4)
        let note = Int(pitchByte & 0x0F)
        let raw = octave * 12 + note + calibration.pitchOffsetSemitones
        return UInt8(max(0, min(127, raw)))
    }

    private static func decodeSong(
        _ bytes: [UInt8], calibration: Calibration, alignLoops: Bool
    ) -> DecodedSong? {
        guard bytes.count >= 47 + 6 else { return nil }
        let tempo = bytes[0]
        let intro0 = u16le(bytes, 1)
        let bankOffset = u16le(bytes, 45)
        guard intro0 == 47, bankOffset > 47, bankOffset + 6 <= bytes.count else { return nil }
        let voiceCount = Int(bytes[bankOffset])
        guard (1...9).contains(voiceCount),
            bytes.count == bankOffset + 6 + 25 * voiceCount
        else { return nil }

        let bankHeader = Array(bytes[(bankOffset + 1)..<(bankOffset + 6)])
        let fmVoices = Array(bytes[(bankOffset + 6)..<bytes.count])

        var intros: [Int] = []
        var loops: [Int] = []
        for track in 0..<11 {
            intros.append(u16le(bytes, 1 + track * 4))
            loops.append(u16le(bytes, 3 + track * 4))
        }
        var ends: [Int] = []
        for track in 0..<11 {
            let end = track < 10 ? intros[track + 1] : bankOffset
            guard end > intros[track], end <= bankOffset, bytes[end - 1] == 0x00 else {
                return nil
            }
            if loops[track] != 0 {
                guard loops[track] >= intros[track], loops[track] < end else { return nil }
            }
            ends.append(end)
        }

        // First pass: decode every segment cleanly (all 11 tracks validated).
        var firstPass: [DecodedTrack] = []
        var unknownTotals: [UInt8: Int] = [:]
        for track in 0..<11 {
            guard
                let decoded = decodeSegment(
                    bytes, trackIndex: track, intro: intros[track], loop: loops[track],
                    end: ends[track], extendToTick: nil, calibration: calibration)
            else { return nil }
            for (op, count) in decoded.unknownCounts {
                unknownTotals[op, default: 0] += count
            }
            firstPass.append(decoded)
        }

        let activeTracks = firstPass.prefix(6)
        let songEndTick = activeTracks.map(\.segment.expandedTicks).max() ?? 0
        let loopingTracks = activeTracks.filter {
            !$0.segment.isEmpty && $0.segment.loopOffset != 0 && $0.segment.loopTick != nil
        }
        let songLoopStart: Int? =
            loopingTracks.isEmpty
            ? nil
            : loopingTracks.compactMap(\.segment.loopTick).max()

        // If looping tracks have differing intro lengths (e.g. M01: 192 vs 0),
        // extend shorter looping tracks through their loop body to `songEndTick`
        // so every track lands at the exact same loop phase at wrap time.
        var finalTracks = Array(firstPass.prefix(6))
        if alignLoops, songLoopStart != nil {
            for track in 0..<6 {
                let seg = finalTracks[track].segment
                if !seg.isEmpty, seg.loopOffset != 0,
                    let loopTick = seg.loopTick,
                    seg.expandedTicks > loopTick,
                    seg.expandedTicks < songEndTick
                {
                    if let extended = decodeSegment(
                        bytes, trackIndex: track, intro: intros[track], loop: loops[track],
                        end: ends[track], extendToTick: songEndTick, calibration: calibration)
                    {
                        finalTracks[track] = extended
                    }
                }
            }
        }

        let song = ParsedSong(
            tempo: tempo, voiceCount: voiceCount, bankHeader: bankHeader,
            fmVoices: fmVoices, segments: firstPass.map(\.segment),
            unknownOpcodeCounts: unknownTotals)
        return DecodedSong(
            song: song, tracks: finalTracks, songEndTick: songEndTick,
            songLoopStartTick: songLoopStart)
    }

    private static func decodeSegment(
        _ bytes: [UInt8], trackIndex: Int, intro: Int, loop: Int, end: Int,
        extendToTick: Int?, calibration: Calibration
    ) -> DecodedTrack? {
        let isSSG = trackIndex >= 3 && trackIndex < 6
        let emitMIDI = trackIndex < 6
        let channel = UInt8(min(trackIndex, 5))

        var events: [(tick: Int, event: RawMIDIEvent)] = []
        var tempoChanges: [(tick: Int, timerB: UInt8)] = []
        var unknownCounts: [UInt8: Int] = [:]
        var state = TrackState()
        var pending: PendingNote? = nil
        var tiedIntoNext = false

        var pc = intro
        var tick = 0
        var firstPassTicks: Int? = nil
        var loopTick: Int? = nil
        var stack: [RepeatFrame] = []
        var steps = 0

        func emit(_ at: Int, _ kind: RawMIDIEvent.Kind, _ d1: UInt8, _ d2: UInt8 = 0) {
            guard emitMIDI else { return }
            events.append(
                (
                    at,
                    RawMIDIEvent(
                        tick: UInt32(max(0, at)), kind: kind, channel: channel, port: 0,
                        data1: d1, data2: d2, payload: .inlineValue(value: 0, length: 0))
                ))
        }

        func emitDetune(_ at: Int, _ detune: Int16) {
            let biased = max(0, min(16383, Int(detune) + 8192))
            emit(at, .controlChange, CC.detuneLo, UInt8(biased & 0x7F))
            emit(at, .controlChange, CC.detuneHi, UInt8((biased >> 7) & 0x7F))
        }

        func emitVolume(_ at: Int, _ volume: Int) {
            let clamped = UInt8(max(0, min(127, volume)))
            emit(at, .controlChange, CC.level, clamped)
        }

        func noteVelocity(_ volume: Int) -> UInt8 {
            if isSSG {
                let scaled = volume * 127 / max(1, calibration.ssgMaxLevel)
                return UInt8(max(1, min(127, scaled)))
            } else {
                let scaled = volume * 127 / max(1, calibration.fmReferenceLevel)
                return UInt8(max(1, min(127, scaled)))
            }
        }

        func flushPending(useFullLength: Bool) {
            guard let note = pending else { return }
            let offAt = useFullLength ? note.fullOffTick : note.gatedOffTick
            let clampedOff = extendToTick.map { min(offAt, $0) } ?? offAt
            emit(clampedOff, .noteOff, note.key, 0)
            pending = nil
        }

        func resolveF6(near target: Int) -> Int? {
            if target < end && bytes[target] == 0xF6 { return target }
            if target > intro && target - 1 < end && bytes[target - 1] == 0xF6 {
                return target - 1
            }
            return nil
        }

        while pc < end {
            steps += 1
            if steps > maxStepsPerTrack { return nil }
            if let limit = extendToTick, tick >= limit { break }
            if loop != 0, pc == loop, loopTick == nil { loopTick = tick }

            let op = bytes[pc]
            pc += 1

            switch op {
            case 0x00:
                if pc == end {
                    if firstPassTicks == nil { firstPassTicks = tick }
                    if let limit = extendToTick, loop != 0, tick < limit {
                        // Wrap cleanly to loop point to pad phase alignment.
                        stack.removeAll()
                        pc = loop
                        continue
                    }
                    break
                }
                // Mid-segment 0x00 (86 occurrences in corpus): no-op, continue.
                continue

            case 0x01...0x7F:
                guard pc < end else { return nil }
                let pitchByte = bytes[pc]
                pc += 1
                let rawDur = Int(op)
                let dur = extendToTick.map { min(rawDur, max(0, $0 - tick)) } ?? rawDur
                if dur == 0 { break }
                let key = midiNote(pitchByte, calibration: calibration)
                let gateCut = Int(state.gateMode) * calibration.gateSubtractPerMode
                let gatedLen = state.gateMode == 0 ? dur : max(1, dur - gateCut)
                let gatedOff = tick + gatedLen
                let fullOff = tick + dur

                if tiedIntoNext, let prev = pending {
                    tiedIntoNext = false
                    if prev.key == key {
                        pending = PendingNote(key: key, gatedOffTick: gatedOff, fullOffTick: fullOff)
                    } else {
                        emit(tick, .controlChange, CC.tie, 1)
                        emit(tick, .noteOn, key, noteVelocity(state.volume))
                        emit(tick, .controlChange, CC.tie, 0)
                        emit(tick, .noteOff, prev.key, 0)
                        pending = PendingNote(key: key, gatedOffTick: gatedOff, fullOffTick: fullOff)
                    }
                } else {
                    flushPending(useFullLength: false)
                    tiedIntoNext = false
                    emit(tick, .noteOn, key, noteVelocity(state.volume))
                    pending = PendingNote(key: key, gatedOffTick: gatedOff, fullOffTick: fullOff)
                }
                tick += dur

            case 0x80...0xEF:
                flushPending(useFullLength: tiedIntoNext)
                tiedIntoNext = false
                let rawDur = Int(op & 0x7F)
                let dur = extendToTick.map { min(rawDur, max(0, $0 - tick)) } ?? rawDur
                tick += dur

            case 0xF0:
                guard pc < end else { return nil }
                let idx = bytes[pc]
                pc += 1
                state.voice = idx
                emit(tick, .programChange, idx)

            case 0xF1:
                guard pc < end else { return nil }
                let level = bytes[pc]
                pc += 1
                // 0xFF occasionally appears in corpus; clamp cleanly.
                state.volume = level == 0xFF ? 0 : Int(level)
                emitVolume(tick, state.volume)

            case 0xFB:
                guard pc < end else { return nil }
                let delta = Int(Int8(bitPattern: bytes[pc]))
                pc += 1
                state.volume = max(0, min(127, state.volume + delta))
                emitVolume(tick, state.volume)

            case 0xF2:
                guard pc + 3 <= end else { return nil }
                let detune = i16le(bytes, pc)
                pc += 3
                state.detune = detune
                emitDetune(tick, detune)

            case 0xF3:
                guard pc < end else { return nil }
                state.gateMode = bytes[pc]
                pc += 1

            case 0xF4:
                guard pc < end else { return nil }
                let mode = bytes[pc]
                pc += 1
                if mode == 0 {
                    guard pc + 5 <= end else { return nil }
                    state.vibratoDef = Array(bytes[pc..<(pc + 5)])
                    pc += 5
                }
                state.vibratoMode = mode
                emit(tick, .controlChange, CC.vibrato, mode)

            case 0xF5:
                guard pc + 2 <= end, stack.count < maxRepeatDepth else { return nil }
                let f5Pos = pc - 1
                let len = u16le(bytes, pc)
                pc += 2
                let f6Pos = resolveF6(near: f5Pos + len)
                let totalCount: Int? =
                    f6Pos.flatMap { pos in
                        pos + 2 < end ? max(1, Int(bytes[pos + 2])) : nil
                    }
                stack.append(
                    RepeatFrame(
                        bodyStart: pc, f6Pos: f6Pos, totalCount: totalCount, iteration: 0))

            case 0xF6:
                guard pc + 4 <= end else { return nil }
                let countB = max(1, Int(bytes[pc + 1]))
                pc += 4
                guard var frame = stack.popLast() else { return nil }
                if frame.totalCount == nil { frame.totalCount = countB }
                frame.iteration += 1
                if frame.iteration < (frame.totalCount ?? countB) {
                    stack.append(frame)
                    pc = frame.bodyStart
                }

            case 0xFE:
                guard pc + 2 <= end else { return nil }
                let fePos = pc - 1
                let len = u16le(bytes, pc)
                pc += 2
                guard var frame = stack.popLast() else { return nil }
                let targetF6 = resolveF6(near: fePos + len)
                if frame.totalCount == nil, let f6 = targetF6, f6 + 2 < end {
                    frame.totalCount = max(1, Int(bytes[f6 + 2]))
                }
                if let total = frame.totalCount, frame.iteration + 1 >= total {
                    // Final pass: break out past matching f6.
                    if let f6 = targetF6, f6 + 5 <= end {
                        pc = f6 + 5
                    } else {
                        pc = min(end, fePos + len)
                    }
                } else {
                    stack.append(frame)
                }

            case 0xF7, 0xF8:
                guard pc < end else { return nil }
                pc += 1
                unknownCounts[op, default: 0] += 1

            case 0xF9, 0xFC:
                unknownCounts[op, default: 0] += 1

            case 0xFA:
                if isSSG || trackIndex >= 6 {
                    guard pc + 6 <= end else { return nil }
                    let env = Array(bytes[pc..<(pc + 6)])
                    pc += 6
                    state.ssgEnvelope = env
                    let allZero = env.allSatisfy { $0 == 0 }
                    emit(tick, .controlChange, CC.ssgEnvelopeOff, allZero ? 1 : 0)
                } else {
                    guard pc + 2 <= end else { return nil }
                    let reg = bytes[pc]
                    let val = bytes[pc + 1]
                    pc += 2
                    if reg == 0x26 {
                        tempoChanges.append((tick, val))
                    }
                }

            case 0xFD:
                if pending != nil { tiedIntoNext = true }

            case 0xFF:
                guard pc < end else { return nil }
                let pitchByte = bytes[pc]
                pc += 1
                let rawDur = 255
                let dur = extendToTick.map { min(rawDur, max(0, $0 - tick)) } ?? rawDur
                if dur == 0 { break }
                let key = midiNote(pitchByte, calibration: calibration)
                let gateCut = Int(state.gateMode) * calibration.gateSubtractPerMode
                let gatedLen = state.gateMode == 0 ? dur : max(1, dur - gateCut)
                let gatedOff = tick + gatedLen
                let fullOff = tick + dur

                if tiedIntoNext, let prev = pending {
                    tiedIntoNext = false
                    if prev.key == key {
                        pending = PendingNote(key: key, gatedOffTick: gatedOff, fullOffTick: fullOff)
                    } else {
                        emit(tick, .controlChange, CC.tie, 1)
                        emit(tick, .noteOn, key, noteVelocity(state.volume))
                        emit(tick, .controlChange, CC.tie, 0)
                        emit(tick, .noteOff, prev.key, 0)
                        pending = PendingNote(key: key, gatedOffTick: gatedOff, fullOffTick: fullOff)
                    }
                } else {
                    flushPending(useFullLength: false)
                    tiedIntoNext = false
                    emit(tick, .noteOn, key, noteVelocity(state.volume))
                    pending = PendingNote(key: key, gatedOffTick: gatedOff, fullOffTick: fullOff)
                }
                tick += dur

            default:
                return nil
            }
        }

        if extendToTick == nil && pc != end { return nil }
        flushPending(useFullLength: tiedIntoNext)

        let segment = Segment(
            trackIndex: trackIndex, introOffset: intro, loopOffset: loop, endOffset: end,
            expandedTicks: firstPassTicks ?? tick, loopTick: loopTick)
        return DecodedTrack(
            segment: segment, events: events, tempoChanges: tempoChanges,
            unknownCounts: unknownCounts, endTick: tick)
    }

    private static func tempoMeta(
        tick: Int, timerB: UInt8, calibration: Calibration
    ) -> RawMIDIEvent {
        let microseconds = UInt32(max(1, (60_000_000.0 / calibration.bpm(timerB: timerB)).rounded()))
        return RawMIDIEvent(
            tick: UInt32(max(0, tick)), kind: .meta, channel: 0, port: 0,
            data1: 0x51, data2: 0, payload: .inlineValue(value: microseconds, length: 3))
    }

    private static func stableSort(_ events: [(tick: Int, event: RawMIDIEvent)])
        -> [(tick: Int, event: RawMIDIEvent)]
    {
        events.enumerated().sorted { lhs, rhs in
            lhs.element.tick != rhs.element.tick
                ? lhs.element.tick < rhs.element.tick : lhs.offset < rhs.offset
        }.map(\.element)
    }
}
