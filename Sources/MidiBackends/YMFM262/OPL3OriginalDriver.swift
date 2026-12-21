// SPDX-License-Identifier: GPL-3.0-or-later
// Original-mode driver: a Swift transcription of devinacker/ymfmidi
// 0.6.0 `player.cpp` / `patches.cpp` (pinned upstream commit
// 94b0ab10f901c2208ffe8c28f7373e56a782dde7), OPL3 type, one chip.
// Deliberately NOT the improved allocator/register plan: voice
// stealing, patch application, pitch/volume/pan laws and the
// sample-rate/gain/filter generation loop follow upstream exactly
// (including quirks such as same-tick note-off misses caused by the
// `justChanged` flag). Sound generation still goes through the
// existing cymf262_* facade; instruments come from the existing
// WOPL parser, converted with upstream `loadWOPL` field rules.
// Hot paths allocate nothing: fixed arrays, a preallocated FIFO ring.

import CYMFM
import Foundation

final class OPL3OriginalDriver {
    // MARK: - Upstream data model (player.h)

    enum MIDIType {
        case generalMIDI, rolandGS, yamahaXG, generalMIDI2
    }

    struct MIDIChannel {
        var num: UInt8 = 0
        var percussion = false
        var bank: UInt8 = 0
        var patchNum: UInt8 = 0
        var volume: UInt8 = 127
        var pan: UInt8 = 64
        var basePitch: Double = 0.0
        var pitch: Double = 1.0
        var rpn: UInt16 = 0x3FFF
        var bendRange: UInt8 = 2
    }

    struct PatchVoice {
        var opMode: [UInt8] = [0, 0]
        var opKsr: [UInt8] = [0, 0]
        var opLevel: [UInt8] = [0, 0]
        var opAd: [UInt8] = [0, 0]
        var opSr: [UInt8] = [0, 0]
        var conn: UInt8 = 0
        var opWave: [UInt8] = [0, 0]
        var tune: Int = 0
        var finetune: Double = 1.0
    }

    struct OrigPatch {
        var fourOp = false
        var dualTwoOp = false
        var fixedNote: UInt8 = 0
        var velocity: Int8 = 0
        var voice: [PatchVoice] = [PatchVoice(), PatchVoice()]
    }

    struct Voice {
        var channel: Int = -1  // MIDIChannel index, -1 = none (upstream nullptr)
        var patchIndex: Int = -1  // index into patches, -1 = none
        var patchVoiceIndex: Int = 0
        var num: UInt16 = 0  // voice_num
        var op: UInt16 = 0  // oper_num
        var fourOpPrimary = false
        var fourOpOther: Int = -1
        var on = false
        var justChanged = false
        var note: UInt8 = 0
        var velocity: UInt8 = 0
        var freq: UInt16 = 0
        var duration: UInt32 = UInt32.max
    }

    private static let voiceNum: [UInt16] = [
        0x0, 0x1, 0x2, 0x3, 0x4, 0x5, 0x6, 0x7, 0x8,
        0x100, 0x101, 0x102, 0x103, 0x104, 0x105, 0x106, 0x107, 0x108,
    ]
    private static let operNum: [UInt16] = [
        0x0, 0x1, 0x2, 0x8, 0x9, 0xA, 0x10, 0x11, 0x12,
        0x100, 0x101, 0x102, 0x108, 0x109, 0x10A, 0x110, 0x111, 0x112,
    ]
    private static let noteFreq: [Int] = [
        345, 365, 387, 410, 435, 460, 488, 517, 547, 580, 615, 651,
    ]
    private static let volumeMap: [UInt8] = [
        80, 63, 40, 36, 32, 28, 23, 21,
        19, 17, 15, 14, 13, 12, 11, 10,
        9, 8, 7, 6, 5, 5, 4, 4,
        3, 3, 2, 2, 1, 1, 0, 0,
    ]

    private static let regOpLevel: UInt16 = 0x40
    private static let regVoiceFreqH: UInt16 = 0xB0
    private static let regVoiceCnt: UInt16 = 0xC0
    private static let regOpSr: UInt16 = 0x80
    private static let reg4Op: UInt16 = 0x104

    // MARK: - State

    private var chip: OpaquePointer?
    private var writeHook: ((UInt16, UInt8) -> Void)?
    private var patches: [OrigPatch] = []
    private var patchIndexByKey: [UInt16: Int] = [:]
    private var channels: [MIDIChannel] = Array(repeating: MIDIChannel(), count: 16)
    private var voices: [Voice] = Array(repeating: Voice(), count: 18)
    private var midiType: MIDIType = .generalMIDI

    // Upstream generation state (player.cpp updateMIDI / generate).
    private var sampleStep: Double = 1.0  // outputRate / nativeRate
    private var samplePos: Double = 0.0
    private var outputL: Int32 = 0
    private var outputR: Int32 = 0
    private var lastOutL: Int32 = 0
    private var lastOutR: Int32 = 0
    private var currentGain: Double = 1.0
    private var hpCoef: Float = 1.0
    private var hpLastInL: Float = 0
    private var hpLastInR: Float = 0
    private var hpLastOutL: Float = 0
    private var hpLastOutR: Float = 0

    // runSamples FIFO (upstream m_sampleFIFO), fixed ring, no alloc.
    private static let fifoCapacity = 8192
    private var fifoL = [Int32](repeating: 0, count: OPL3OriginalDriver.fifoCapacity)
    private var fifoR = [Int32](repeating: 0, count: OPL3OriginalDriver.fifoCapacity)
    private var fifoHead = 0
    private var fifoCount = 0

    private(set) var droppedVoices: UInt32 = 0
    private(set) var stolenVoices: UInt32 = 0

    func drainVoiceCounts() -> UInt32 {
        let total = droppedVoices &+ stolenVoices
        droppedVoices = 0
        stolenVoices = 0
        return total
    }

    init() {
        resetModelState()
    }

    // MARK: - Setup (control side)

    func attach(chip: OpaquePointer, writeHook: @escaping (UInt16, UInt8) -> Void) {
        self.chip = chip
        self.writeHook = writeHook
    }

    func setOutputRate(_ rate: Double) {
        let native = 49_716.0  // 14_318_180 / 288, upstream rounding
        sampleStep = rate > 0 ? rate / native : 1.0
        // Upstream setFilter(5 Hz): coef = 1 / (1 + 2*pi*5/rate).
        hpCoef = Float(1.0 / (1.0 + 2.0 * Double.pi * 5.0 / max(rate, 1)))
    }

    func resetFilterState() {
        hpLastInL = 0
        hpLastInR = 0
        hpLastOutL = 0
        hpLastOutR = 0
    }

    /// Convert a parsed WOPL bank set with upstream `loadWOPL` rules:
    /// skip instruments with flags & 0x3C (blank or rhythm bits),
    /// tune = (int8)lowByte(noteOffset) - 12, second-voice finetune
    /// from detune, 4op iff (flags & 3) == 1, dual iff == 3, and the
    /// file-op order swap (index 0/1 -> patchVoice slots 1/0).
    func install(bankSet: WOPLBankSet) {
        patches = []
        patchIndexByKey = [:]
        func addBank(_ bank: WOPLBank, melodic: Bool) {
            for program in 0..<128 {
                guard bank.instruments.indices.contains(program) else { continue }
                let inst = bank.instruments[program]
                if inst.flags & 0x3C != 0 { continue }
                var key: UInt16 = UInt16(program)
                if bankSet.version >= 2 {
                    if melodic {
                        if bank.lsb != 0 {
                            key |= UInt16(bank.lsb) << 8
                        } else if bank.msb != 0 {
                            key |= UInt16(bank.msb) << 8
                        }
                    } else {
                        key |= (UInt16(bank.lsb) << 8) | 0x80
                    }
                }
                var patch = OrigPatch()
                patch.fourOp = (inst.flags & 3) == 1
                patch.dualTwoOp = (inst.flags & 3) == 3
                patch.fixedNote = inst.fixedNote
                patch.velocity = inst.velocityOffset
                for v in 0..<2 {
                    var pv = PatchVoice()
                    let f0 = 2 * v
                    let f1 = 2 * v + 1
                    // File op f -> slot (f % 2) ^ 1 within its voice.
                    pv.opMode[0] = inst.ops[f1].avekf
                    pv.opMode[1] = inst.ops[f0].avekf
                    pv.opKsr[0] = inst.ops[f1].kslTl & 0xC0
                    pv.opKsr[1] = inst.ops[f0].kslTl & 0xC0
                    pv.opLevel[0] = inst.ops[f1].kslTl & 0x3F
                    pv.opLevel[1] = inst.ops[f0].kslTl & 0x3F
                    pv.opAd[0] = inst.ops[f1].atdec
                    pv.opAd[1] = inst.ops[f0].atdec
                    pv.opSr[0] = inst.ops[f1].susrel
                    pv.opSr[1] = inst.ops[f0].susrel
                    pv.opWave[0] = inst.ops[f1].wave
                    pv.opWave[1] = inst.ops[f0].wave
                    pv.conn = v == 0 ? inst.fbConn1 : inst.fbConn2
                    pv.tune = 0
                    pv.finetune = 1.0
                    patch.voice[v] = pv
                }
                patch.voice[0].tune = Int(Int8(truncatingIfNeeded: inst.noteOffset1)) - 12
                patch.voice[1].tune = Int(Int8(truncatingIfNeeded: inst.noteOffset2)) - 12
                patch.voice[1].finetune = Self.midiCalcBend(Double(inst.detune) / 64.0)
                let index = patches.count
                patches.append(patch)
                patchIndexByKey[key] = index
            }
        }
        for bank in bankSet.melodicBanks { addBank(bank, melodic: true) }
        for bank in bankSet.percussionBanks { addBank(bank, melodic: false) }
    }

    private func resetModelState() {
        midiType = .generalMIDI
        for i in 0..<16 {
            channels[i] = MIDIChannel()
            channels[i].num = UInt8(i)
        }
        channels[9].percussion = true
        for i in 0..<18 {
            voices[i] = Voice()
            voices[i].num = Self.voiceNum[i]
            voices[i].op = Self.operNum[i]
            switch i % 9 {
            case 0, 1, 2:
                voices[i].fourOpPrimary = true
                voices[i].fourOpOther = i + 3
            case 3, 4, 5:
                voices[i].fourOpPrimary = false
                voices[i].fourOpOther = i - 3
            default:
                voices[i].fourOpPrimary = false
                voices[i].fourOpOther = -1
            }
        }
        fifoHead = 0
        fifoCount = 0
        samplePos = 0
        outputL = 0
        outputR = 0
        lastOutL = 0
        lastOutR = 0
    }

    /// Upstream `reset()`: chip reset + OPL3-new write, channels and
    /// voices back to power-on state. HP filter state is untouched
    /// upstream; `configure` clears it separately.
    func resetAll() {
        if let chip {
            cymf262_reset(chip)
            writeHook?(0x105, 0x01)
        }
        resetModelState()
    }

    // MARK: - Register write / sample FIFO

    private func write(_ addr: UInt16, _ data: UInt8) {
        writeHook?(addr, data)
    }

    private func runSamples(_ count: Int) {
        guard let chip else { return }
        var remaining = count
        var l: Int32 = 0
        var r: Int32 = 0
        while remaining > 0 {
            // Clock the chip even when the FIFO is full: upstream
            // `runSamples` always generates (the point is letting
            // the silenced envelope decay); only the enqueue is
            // dropped when full.
            cymf262_generate(chip, &l, &r, 1)
            if fifoCount < Self.fifoCapacity {
                let tail = (fifoHead + fifoCount) % Self.fifoCapacity
                fifoL[tail] = l
                fifoR[tail] = r
                fifoCount += 1
            }
            remaining -= 1
        }
    }

    private func nextNativeSample() -> (l: Int32, r: Int32) {
        if fifoCount > 0 {
            let l = fifoL[fifoHead]
            let r = fifoR[fifoHead]
            fifoHead = (fifoHead + 1) % Self.fifoCapacity
            fifoCount -= 1
            return (l, r)
        }
        guard let chip else { return (0, 0) }
        var l: Int32 = 0
        var r: Int32 = 0
        cymf262_generate(chip, &l, &r, 1)
        return (l, r)
    }

    // MARK: - Voice lookup (player.cpp findVoice, verbatim priority)

    private func useFourOp(patchIndex: Int) -> Bool {
        guard patches.indices.contains(patchIndex) else { return false }
        return patches[patchIndex].fourOp
    }

    private func silenceVoice(_ index: Int) {
        voices[index].on = false
        voices[index].justChanged = true
        voices[index].duration = UInt32.max
        write(Self.regOpSr + voices[index].op, 0xFF)
        write(Self.regOpSr + voices[index].op &+ 3, 0xFF)
        write(Self.regVoiceFreqH + voices[index].num, UInt8(voices[index].freq >> 8))
    }

    /// Oldest released/same-note, then oldest same-patch, then oldest
    /// any (2op patches never steal a sounding 4op voice).
    private func findVoice(channel: UInt8, patchIndex: Int, note: UInt8) -> Int {
        var found: Int = -1
        var duration: UInt32 = 0
        let wantFour = useFourOp(patchIndex: patchIndex)

        for i in 0..<18 {
            if wantFour && !voices[i].fourOpPrimary { continue }
            if voices[i].channel < 0 { return i }
            if !voices[i].on && !voices[i].justChanged {
                if voices[i].channel == Int(channel) && voices[i].note == note
                    && voices[i].duration < UInt32.max
                {
                    silenceVoice(i)
                    if useFourOp(patchIndex: voices[i].patchIndex),
                        voices[i].fourOpOther >= 0
                    {
                        silenceVoice(voices[i].fourOpOther)
                    }
                } else if voices[i].duration > duration {
                    found = i
                    duration = voices[i].duration
                }
            }
        }
        if found >= 0 { return found }

        for i in 0..<18 {
            if wantFour && !voices[i].fourOpPrimary { continue }
            if voices[i].patchIndex == patchIndex && voices[i].duration > duration {
                found = i
                duration = voices[i].duration
            }
        }
        if found >= 0 { return found }

        for i in 0..<18 {
            if wantFour && !voices[i].fourOpPrimary { continue }
            if !wantFour && voices[i].on
                && useFourOp(patchIndex: voices[i].patchIndex)
            {
                continue
            }
            if voices[i].duration > duration {
                found = i
                duration = voices[i].duration
            }
        }
        return found
    }

    /// Voice playing `note` on `channel` with the given justChanged
    /// state (upstream `findVoice(channel, note, justChanged)`).
    private func findVoice(channel: UInt8, note: UInt8, justChanged: Bool) -> Int {
        let ch = Int(channel & 15)
        for i in 0..<18 {
            if voices[i].on && voices[i].justChanged == justChanged
                && voices[i].channel == ch && voices[i].note == note
            {
                return i
            }
        }
        return -1
    }

    private func findPatch(channel: UInt8, note: UInt8) -> Int {
        let ch = channels[Int(channel & 15)]
        var key: UInt16
        if ch.percussion {
            key = 0x80 | UInt16(note) | (UInt16(ch.patchNum) << 8)
        } else {
            key = UInt16(ch.patchNum) | (UInt16(ch.bank) << 8)
        }
        if patchIndexByKey[key] == nil { key &= 0x00FF }
        if patchIndexByKey[key] == nil { key &= 0x0080 }
        return patchIndexByKey[key] ?? -1
    }

    // MARK: - Per-voice updates (player.cpp)

    private func activeCarriers(_ index: Int) -> (first: Bool, second: Bool) {
        let voice = voices[index]
        guard voice.patchIndex >= 0 else { return (false, false) }
        let patch = patches[voice.patchIndex]
        let pv = patch.voice[voice.patchVoiceIndex]
        if !patch.fourOp {
            return ((pv.conn & 1) != 0, true)
        } else if voice.fourOpPrimary {
            let s0 = (patch.voice[0].conn & 1) != 0
            let s1 = ((patch.voice[1].conn & 1) != 0) && !s0
            return (s0, s1)
        } else {
            let s0 = ((patch.voice[0].conn & 1) != 0) && ((patch.voice[1].conn & 1) != 0)
            return (s0, true)
        }
    }

    private func updatePatch(voice index: Int, patchIndex: Int, numVoice: Int) {
        let pv = patches[patchIndex].voice[numVoice]
        if voices[index].patchIndex != patchIndex || voices[index].patchVoiceIndex != numVoice {
            let oldFourOp =
                voices[index].patchIndex >= 0
                ? useFourOp(patchIndex: voices[index].patchIndex) : false
            voices[index].patchIndex = patchIndex
            voices[index].patchVoiceIndex = numVoice

            if useFourOp(patchIndex: patchIndex) != oldFourOp {
                let other = voices[index].fourOpOther
                if other >= 0 && voices[other].patchIndex >= 0
                    && useFourOp(patchIndex: voices[other].patchIndex)
                    && !useFourOp(patchIndex: patchIndex)
                {
                    silenceVoice(other)
                }
                var enable: UInt8 = 0
                var bit: UInt8 = 0x01
                for i in 0..<18 {
                    if voices[i].fourOpPrimary {
                        if voices[i].patchIndex >= 0
                            && useFourOp(patchIndex: voices[i].patchIndex)
                        {
                            enable |= bit
                        }
                        bit <<= 1
                    }
                }
                write(Self.reg4Op, enable)
            }

            silenceVoice(index)
            runSamples(48)

            let op = voices[index].op
            write(0x20 + op, pv.opMode[0])
            write(0x20 + op + 3, pv.opMode[1])
            write(0x60 + op, pv.opAd[0])
            write(0x60 + op + 3, pv.opAd[1])
            write(0xE0 + op, pv.opWave[0])
            write(0xE0 + op + 3, pv.opWave[1])
        }
        let op = voices[index].op
        write(Self.regOpSr + op, pv.opSr[0])
        write(Self.regOpSr + op + 3, pv.opSr[1])
    }

    private func updateVolume(_ index: Int) {
        let voice = voices[index]
        guard voice.patchIndex >= 0, voice.channel >= 0 else { return }
        let pv = patches[voice.patchIndex].voice[voice.patchVoiceIndex]
        let ch = channels[voice.channel]
        let atten = Self.volumeMap[Int((UInt16(voice.velocity) * UInt16(ch.volume)) >> 9)]
        let scale = activeCarriers(index)
        var level = scale.first ? min(0x3F, pv.opLevel[0] + atten) : pv.opLevel[0]
        write(Self.regOpLevel + voice.op, level | pv.opKsr[0])
        level = scale.second ? min(0x3F, pv.opLevel[1] + atten) : pv.opLevel[1]
        write(Self.regOpLevel + voice.op + 3, level | pv.opKsr[1])
    }

    private func updatePanning(_ index: Int) {
        let voice = voices[index]
        guard voice.patchIndex >= 0, voice.channel >= 0 else { return }
        var pan: UInt8 = 0x30
        let chPan = channels[voice.channel].pan
        if chPan < 32 {
            pan = 0x10
        } else if chPan >= 96 {
            pan = 0x20
        }
        let conn = patches[voice.patchIndex].voice[voice.patchVoiceIndex].conn
        write(Self.regVoiceCnt + voice.num, conn | pan)
    }

    private func updateFrequency(_ index: Int) {
        let voice = voices[index]
        guard voice.patchIndex >= 0, voice.channel >= 0 else { return }
        let patch = patches[voice.patchIndex]
        if patch.fourOp && !voice.fourOpPrimary { return }
        let ch = channels[voice.channel]
        let pv = patch.voice[voice.patchVoiceIndex]

        var note = (ch.percussion ? Int(patch.fixedNote) : Int(voice.note)) + pv.tune
        var octave = note / 12
        note %= 12
        var freq: UInt32 =
            note >= 0 ? UInt32(Self.noteFreq[note]) : UInt32(Self.noteFreq[note + 12] >> 1)
        if octave < 0 {
            freq >>= UInt32(-octave)
        } else if octave > 0 {
            freq <<= UInt32(octave)
        }
        // Upstream: freq *= channel.pitch * finetune (unsigned truncation).
        // Clamp only where upstream's double->unsigned conversion is UB.
        let scaled = Double(freq) * ch.pitch * pv.finetune
        freq = UInt32(min(max(scaled, 0), Double(UInt32.max)))
        octave = 0
        while freq > 0x3FF {
            freq >>= 1
            octave += 1
        }
        octave = min(7, octave)
        let full = freq | (UInt32(octave) << 10)
        voices[index].freq = UInt16(full)
        write(0xA0 + voice.num, UInt8(full & 0xFF))
        write(Self.regVoiceFreqH + voice.num, UInt8(full >> 8) | (voice.on ? (1 << 5) : 0))
    }

    private func forEachVoice(onChannel channel: Int, _ body: (Int) -> Void) {
        for i in 0..<18 where channel < 0 || voices[i].channel == channel {
            body(i)
        }
    }

    // MARK: - MIDI events (player.cpp midi*)

    func midiNoteOn(channel: UInt8, note rawNote: UInt8, velocity rawVelocity: UInt8) {
        let note = rawNote & 0x7F
        let velocity = rawVelocity & 0x7F
        if findVoice(channel: channel, note: note, justChanged: true) >= 0 {
            return
        }
        if velocity == 0 {
            midiNoteOff(channel: channel, note: note)
            return
        }
        let patchIndex = findPatch(channel: channel, note: note)
        guard patchIndex >= 0 else { return }
        let patch = patches[patchIndex]
        let numVoices = (patch.fourOp || patch.dualTwoOp) ? 2 : 1

        var voice = -1
        for i in 0..<numVoices {
            if voice >= 0 && patch.fourOp && voices[voice].fourOpOther >= 0 {
                voice = voices[voice].fourOpOther
            } else {
                voice = findVoice(channel: channel, patchIndex: patchIndex, note: note)
                if voice < 0 {
                    droppedVoices &+= 1
                    continue
                }
                if voices[voice].on { stolenVoices &+= 1 }
            }
            updatePatch(voice: voice, patchIndex: patchIndex, numVoice: i)
            voices[voice].channel = Int(channel & 15)
            voices[voice].on = true
            voices[voice].justChanged = true
            voices[voice].note = note
            voices[voice].velocity = UInt8(min(127, max(0, Int(velocity) + Int(patch.velocity))))
            voices[voice].duration = 0
            updateVolume(voice)
            updatePanning(voice)
            if !patch.fourOp {
                updateFrequency(voice)
            } else if i > 0 {
                updateFrequency(voices[voice].fourOpOther)
            }
        }
    }

    func midiNoteOff(channel: UInt8, note rawNote: UInt8) {
        let note = rawNote & 0x7F
        while true {
            let voice = findVoice(channel: channel, note: note, justChanged: false)
            if voice < 0 { break }
            voices[voice].justChanged = voices[voice].on
            voices[voice].on = false
            write(Self.regVoiceFreqH + voices[voice].num, UInt8(voices[voice].freq >> 8))
        }
    }

    static func midiCalcBend(_ semitones: Double) -> Double {
        pow(2.0, semitones / 12.0)
    }

    func midiPitchControl(channel: UInt8, pitch: Double) {
        let chIndex = Int(channel & 15)
        channels[chIndex].basePitch = pitch
        channels[chIndex].pitch = Self.midiCalcBend(pitch * Double(channels[chIndex].bendRange))
        forEachVoice(onChannel: chIndex) { updateFrequency($0) }
    }

    func setBendRange(channel: UInt8, semitones: UInt8) {
        let chIndex = Int(channel & 15)
        channels[chIndex].bendRange = semitones
        midiPitchControl(channel: channel, pitch: channels[chIndex].basePitch)
    }

    func midiProgramChange(channel: UInt8, patchNum: UInt8) {
        channels[Int(channel & 15)].patchNum = patchNum & 0x7F
    }

    func setPercussion(channel: UInt8, _ percussion: Bool) {
        channels[Int(channel & 15)].percussion = percussion
    }

    /// Upstream `midiControlChange`: only CC0/6/7/10/32/98/99/100/101
    /// act, and CC0/CC32 bank meaning depends on the SysEx-detected
    /// MIDI type. Everything else (expression, sustain, mod wheel,
    /// portamento, all-notes-off, ...) is ignored upstream.
    func midiControlChange(
        channel rawChannel: UInt8, control rawControl: UInt8, value rawValue: UInt8
    ) {
        let channel = Int(rawChannel & 15)
        let control = rawControl & 0x7F
        let value = rawValue & 0x7F
        switch control {
        case 0:
            if midiType == .rolandGS {
                channels[channel].bank = value
            } else if midiType == .yamahaXG {
                channels[channel].percussion = (value == 0x7F)
            }
        case 6:
            if channels[channel].rpn == 0 {
                channels[channel].bendRange = value
                midiPitchControl(channel: rawChannel, pitch: channels[channel].basePitch)
            }
        case 7:
            channels[channel].volume = value
            forEachVoice(onChannel: channel) { updateVolume($0) }
        case 10:
            channels[channel].pan = value
            forEachVoice(onChannel: channel) { updatePanning($0) }
        case 32:
            if midiType == .yamahaXG || midiType == .generalMIDI2 {
                channels[channel].bank = value
            }
        case 98, 99:
            channels[channel].rpn = 0x3FFF
        case 100:
            channels[channel].rpn = (channels[channel].rpn & 0x3F80) | UInt16(value)
        case 101:
            channels[channel].rpn = (channels[channel].rpn & 0x7F) | (UInt16(value) << 7)
        default:
            break
        }
    }

    /// Upstream `midiSysEx` (GM/GM2 universal reset, Roland GS mode
    /// + drum-map part parameter, Yamaha XG header). `bytes` includes
    /// the leading 0xF0 when present, like the arena payload.
    func midiSysEx(_ bytes: ArraySlice<UInt8>) {
        var data = bytes
        if !data.isEmpty && data.first == 0xF0 { data = data.dropFirst() }
        if data.isEmpty { return }
        let count = data.count
        func at(_ i: Int) -> UInt8 { data[data.index(data.startIndex, offsetBy: i)] }
        if at(0) == 0x7E {
            if count == 5 && at(1) == 0x7F && at(2) == 0x09 {
                if at(3) == 0x01 {
                    midiType = .generalMIDI
                } else if at(3) == 0x03 {
                    midiType = .generalMIDI2
                }
            }
        } else if at(0) == 0x41 && count >= 10 && at(2) == 0x42 && at(3) == 0x12 {
            midiType = .rolandGS
            let address = (UInt32(at(4)) << 16) | (UInt32(at(5)) << 8) | UInt32(at(6))
            var channel = Int((address & 0xF00) >> 8)
            if channel == 0 {
                channel = 9
            } else if channel <= 9 {
                channel -= 1
            }
            if (address & 0xFFF0FF) == 0x401015 {
                channels[channel].percussion = (at(7) != 0x00)
            }
        } else if count >= 8 {
            let header: [UInt8] = [0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7]
            var match = true
            for i in 0..<8 where at(i) != header[i] { match = false }
            if match { midiType = .yamahaXG }
        }
    }

    // MARK: - Transport silencing (engine needs; no upstream namesake)

    func allNotesOff() {
        for i in 0..<18 where voices[i].on {
            voices[i].justChanged = true
            voices[i].on = false
            write(Self.regVoiceFreqH + voices[i].num, UInt8(voices[i].freq >> 8))
        }
    }

    /// Hard mute: reset the chip (exact digital silence, like the
    /// professional `doAllSoundOff`) and drop every already-
    /// generated sample (FIFO queue + pending output
    /// accumulation), so no queued PCM can play after the mute.
    /// Voice patch identities are invalidated because the reset
    /// wiped the operator registers; the next note-on rewrites
    /// the full patch (incl. the 0x104 topology) as upstream
    /// `updatePatch` does for a changed patch.
    func allSoundOff() {
        if let chip {
            cymf262_reset(chip)
            write(0x105, 0x01)
        }
        for i in 0..<18 {
            voices[i].on = false
            voices[i].justChanged = false
            voices[i].duration = UInt32.max
            voices[i].patchIndex = -1
            voices[i].patchVoiceIndex = 0
            voices[i].freq = 0
        }
        fifoHead = 0
        fifoCount = 0
        samplePos = 0
        outputL = 0
        outputR = 0
        lastOutL = 0
        lastOutR = 0
    }

    /// The transport Reset's standard is authoritative over the
    /// GM default `resetAll` restores (seek/loop bank replay).
    func syncMIDIType(_ type: MIDIType) {
        midiType = type
    }

    /// One upstream `updateMIDI` sequence-update tick: durations
    /// advance and `justChanged` clears. Called at MIDI batch
    /// boundaries (see backend send), not per render block, so a
    /// short note's off in a later batch/offset still releases.
    func tickDurations() {
        for i in 0..<18 {
            if voices[i].duration < UInt32.max {
                voices[i].duration &+= 1
            }
            voices[i].justChanged = false
        }
    }

    func fillActiveCounts(_ out: inout [UInt8]) {
        for i in out.indices { out[i] = 0 }
        for voice in voices where voice.on && voice.channel >= 0 {
            out[voice.channel] &+= 1
        }
    }

    // MARK: - Generation (player.cpp updateMIDI + generate(float))

    private func updateMIDI() {
        if samplePos >= 1.0 { return }
        outputL = lastOutL
        outputR = lastOutR
        while samplePos < 1.0 {
            let s = nextNativeSample()
            samplePos += sampleStep
            if samplePos <= 1.0 || sampleStep > 1.0 {
                outputL &+= s.l
                outputR &+= s.r
                lastOutL = 0
                lastOutR = 0
            } else {
                let remainder = (samplePos - Double(Int(samplePos))) / sampleStep
                outputL &+= Int32(Double(s.l) * (1.0 - remainder))
                outputR &+= Int32(Double(s.r) * (1.0 - remainder))
                lastOutL = Int32(Double(s.l) * remainder)
                lastOutR = Int32(Double(s.r) * remainder)
            }
        }
        let step = min(sampleStep, 1.0)
        outputL = Int32(Double(outputL) * currentGain * step)
        outputR = Int32(Double(outputR) * currentGain * step)
    }

    func generate(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int,
        nextGain: () -> Double
    ) {
        var produced = 0
        while produced < frameCount {
            // Upstream applies gain per produced output sample;
            // pull the smoothed master value per frame so a fade
            // keeps its wall-clock duration at any block size.
            currentGain = nextGain()
            updateMIDI()
            while samplePos >= 1.0 && produced < frameCount {
                var fl = Float(outputL) / 32767.0
                var fr = Float(outputR) / 32767.0
                if hpCoef < 1.0 {
                    let prevL = hpLastInL
                    hpLastInL = fl
                    hpLastOutL = hpCoef * (hpLastOutL + fl - prevL)
                    fl = hpLastOutL
                    let prevR = hpLastInR
                    hpLastInR = fr
                    hpLastOutR = hpCoef * (hpLastOutR + fr - prevR)
                    fr = hpLastOutR
                }
                left[produced] = fl
                right[produced] = fr
                produced += 1
                samplePos -= 1.0
            }
        }
    }
}
