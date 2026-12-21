// SPDX-License-Identifier: GPL-3.0-or-later
// WOPL bank parser (WP2a data layer). Format follows Wohlstand's
// published WOPL layout (upstream `wopl_file.h`).

import Foundation

enum WOPLError: Error, Equatable {
    case truncated
    case badMagic
    case newerVersion
    case empty
    case tooLarge
    case malformed
}

struct WOPLOpRegs: Equatable {
    var avekf: UInt8
    var kslTl: UInt8
    var atdec: UInt8
    var susrel: UInt8
    var wave: UInt8

    init(
        avekf: UInt8 = 0, kslTl: UInt8 = 0x3F, atdec: UInt8 = 0, susrel: UInt8 = 0, wave: UInt8 = 0
    ) {
        self.avekf = avekf
        self.kslTl = kslTl
        self.atdec = atdec
        self.susrel = susrel
        self.wave = wave
    }
}

enum WOPLVoiceKind: Equatable {
    case twoOperator
    case fourOperator
    case pseudoFourOperator
}

/// Rhythm classification stored in instrument flags bits 3-5
/// (`WOPL_RhythmModeMask` 0x38; wopl_file.h upstream).
enum WOPLRhythmKind: Equatable {
    case bassDrum
    case snare
    case tomTom
    case cymbal
    case hiHat

    init?(flags: UInt8) {
        switch flags & 0x38 {
        case 0x08: self = .bassDrum
        case 0x10: self = .snare
        case 0x18: self = .tomTom
        case 0x20: self = .cymbal
        case 0x28: self = .hiHat
        default: return nil
        }
    }
}

struct WOPLInstrument: Equatable {
    var name: String
    var noteOffset1: Int16
    var noteOffset2: Int16
    var velocityOffset: Int8
    var detune: Int8
    var fixedNote: UInt8
    var flags: UInt8
    var fbConn1: UInt8
    var fbConn2: UInt8
    var ops: [WOPLOpRegs]
    var delayOnMs: UInt16
    var delayOffMs: UInt16

    var isBlank: Bool { flags & 0x04 != 0 }
    var isFixedPitch: Bool { flags & 0x40 != 0 }
    /// Voice kind from the low two flag bits, upstream rule
    /// (`adlmidi_cvt.hpp`): `0x03` (4op + pseudo) is pseudo-4op,
    /// `0x01` alone is real 4op, `0x02` alone (and `0x00`) is plain
    /// 2-operator. Higher flag bits do not participate.
    var kind: WOPLVoiceKind {
        switch flags & 0x03 {
        case 0x01: return .fourOperator
        case 0x03: return .pseudoFourOperator
        default: return .twoOperator
        }
    }
    /// `fixedNote` (upstream `percussion_key_number`) resolved the
    /// way ADLMIDI applies it (`adlmidi_midiplay.cpp`): values
    /// >= 128 wrap down by 128, so 128...255 map to 0...127 and
    /// 200 -> 72. Boundary: 128 resolves to 0, so a caller gating
    /// on "fixed pitch applies" must test the *raw* `fixedNote`
    /// (upstream tests `drumTone != 0`), not this resolved value.
    var resolvedFixedNote: UInt8 {
        fixedNote > 127 ? fixedNote - 128 : fixedNote
    }
    /// Second-voice fine tune in semitones, upstream formula
    /// (`adlmidi_cvt.hpp`): `(((detune + 128) >> 1) - 64) / 32`.
    /// `detune` is widened to `Int` first (Int8 + 128 would trap at
    /// 127). The `>> 1` drops the low bit, so adjacent pairs share
    /// a value: -128/-127 -> -2.0, 0/1 -> 0.0, 126/127 -> 1.96875.
    /// Range is -2.0...1.96875 in 1/32-semitone steps. Only sounding
    /// on the pseudo-4op second voice upstream; computed here
    /// unconditionally like the upstream conversion.
    var secondVoiceDetune: Double {
        Double(((Int(detune) + 128) >> 1) - 64) / 32.0
    }
    var rhythmKind: WOPLRhythmKind? { WOPLRhythmKind(flags: flags) }
}

struct WOPLBank: Equatable {
    var name: String
    var msb: UInt8
    var lsb: UInt8
    var percussion: Bool
    var instruments: [WOPLInstrument]

    func instrument(program: UInt8) -> WOPLInstrument? {
        let index = Int(program)
        guard instruments.indices.contains(index) else { return nil }
        return instruments[index]
    }
}

struct WOPLBankSet: Equatable {
    var version: Int
    var melodicBanks: [WOPLBank]
    var percussionBanks: [WOPLBank]
    var deepTremolo: Bool
    var deepVibrato: Bool
    var mt32Defaults: Bool
    var volumeModelId: UInt8

    /// Bank lookup chain: exact (msb, lsb), else the (0, 0) bank, else first.
    private func find(in banks: [WOPLBank], msb: UInt8, lsb: UInt8) -> WOPLBank? {
        banks.first(where: { $0.msb == msb && $0.lsb == lsb })
            ?? banks.first(where: { $0.msb == 0 && $0.lsb == 0 })
            ?? banks.first
    }

    func melodicBank(msb: UInt8, lsb: UInt8) -> WOPLBank? {
        find(in: melodicBanks, msb: msb, lsb: lsb)
    }

    /// Percussion lookup uses the channel's bank-select MSB/LSB as-is
    /// (the channel's CC0/CC32 state; banks in the wild carry MSB 120
    /// or 127, matched by the same find chain — there is no
    /// special-cased 120/127 rule here).
    func percussionBank(msb: UInt8, lsb: UInt8) -> WOPLBank? {
        find(in: percussionBanks, msb: msb, lsb: lsb)
    }

    var hasRhythmInstruments: Bool {
        percussionBanks.contains { $0.instruments.contains { $0.rhythmKind != nil } }
    }
}

/// Validate a user selection without constructing or resetting a synth.
package func validateWOPLBank(at url: URL) throws {
    let file = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard file.isRegularFile == true else { throw WOPLError.malformed }
    guard let size = file.fileSize, size <= WOPLBankParser.maxFileBytes else {
        throw WOPLError.tooLarge
    }
    _ = try WOPLBankParser.parse(Data(contentsOf: url))
}

enum WOPLBankParser {
    // 64 MiB ceiling: real WOPL banks (the bundled DMXOPL builtin is
    // 212 KiB) are far below this; the bound only exists so a hostile
    // header cannot force a giant allocation before validation.
    static let maxFileBytes = 64 * 1024 * 1024
    // 256 per kind mirrors the msb/lsb byte address space; the
    // bundled DMXOPL builtin is 22 melodic + 3 percussion.
    static let maxBanksPerKind = 256
    static let instrumentsPerBank = 128

    static func parse(_ data: Data) throws -> WOPLBankSet {
        if data.count > maxFileBytes { throw WOPLError.tooLarge }
        if data.count < 11 { throw WOPLError.truncated }
        return try data.withUnsafeBytes { raw -> WOPLBankSet in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes.count >= 11 else { throw WOPLError.truncated }
            let magic: [UInt8] = Array("WOPL3-BANK".utf8) + [0]
            var at = 0
            for expected in magic {
                guard bytes[at] == expected else { throw WOPLError.badMagic }
                at += 1
            }
            func readU16LE() throws -> Int {
                guard at + 1 < bytes.count else { throw WOPLError.truncated }
                defer { at += 2 }
                return Int(bytes[at]) | (Int(bytes[at + 1]) << 8)
            }
            func readU8(_ offset: Int) throws -> UInt8 {
                guard offset < bytes.count else { throw WOPLError.truncated }
                return bytes[offset]
            }
            let version = try readU16LE()
            if version > 3 { throw WOPLError.newerVersion }
            guard at + 6 <= bytes.count else { throw WOPLError.truncated }
            let melodicCount = (Int(bytes[at]) << 8) | Int(bytes[at + 1])
            let percussionCount = (Int(bytes[at + 2]) << 8) | Int(bytes[at + 3])
            let flags = bytes[at + 4]
            let volumeModel = bytes[at + 5]
            at += 6
            if melodicCount == 0 && percussionCount == 0 { throw WOPLError.empty }
            guard melodicCount <= maxBanksPerKind, percussionCount <= maxBanksPerKind else {
                throw WOPLError.tooLarge
            }
            let instSize = version > 2 ? 66 : 62
            let bankMetaSize = version >= 2 ? 34 : 0
            let totalBanks = melodicCount + percussionCount
            let expected: Int
            do {
                expected = try checkedTotal(
                    header: at, banks: totalBanks, meta: bankMetaSize, inst: instSize)
            } catch {
                throw WOPLError.tooLarge
            }
            if expected > maxFileBytes { throw WOPLError.tooLarge }
            if bytes.count < expected { throw WOPLError.truncated }
            if bytes.count > expected { throw WOPLError.malformed }

            func cstr(_ start: Int, _ length: Int) -> String {
                var end = start
                while end < start + length && bytes[end] != 0 { end += 1 }
                return String(decoding: bytes[start..<end], as: UTF8.self)
            }
            func parseInstrument(at start: Int) -> WOPLInstrument {
                var ops: [WOPLOpRegs] = []
                ops.reserveCapacity(4)
                for i in 0..<4 {
                    let off = start + 42 + i * 5
                    ops.append(
                        WOPLOpRegs(
                            avekf: bytes[off], kslTl: bytes[off + 1], atdec: bytes[off + 2],
                            susrel: bytes[off + 3], wave: bytes[off + 4]))
                }
                let delayOn: UInt16 =
                    version >= 3
                    ? UInt16(bytes[start + 62]) << 8 | UInt16(bytes[start + 63]) : 0
                let delayOff: UInt16 =
                    version >= 3
                    ? UInt16(bytes[start + 64]) << 8 | UInt16(bytes[start + 65]) : 0
                return WOPLInstrument(
                    name: cstr(start, 32),
                    noteOffset1: Int16(
                        bitPattern: UInt16(bytes[start + 32]) << 8 | UInt16(bytes[start + 33])),
                    noteOffset2: Int16(
                        bitPattern: UInt16(bytes[start + 34]) << 8 | UInt16(bytes[start + 35])),
                    velocityOffset: Int8(bitPattern: bytes[start + 36]),
                    detune: Int8(bitPattern: bytes[start + 37]),
                    fixedNote: bytes[start + 38],
                    flags: bytes[start + 39],
                    fbConn1: bytes[start + 40],
                    fbConn2: bytes[start + 41],
                    ops: ops,
                    delayOnMs: delayOn,
                    delayOffMs: delayOff)
            }
            // Layout (WOPL file format): ALL bank headers (melodic then
            // percussion) first, then every bank's instruments in order.
            func parseHeaders(count: Int, percussion: Bool) throws -> [WOPLBank] {
                var banks: [WOPLBank] = []
                banks.reserveCapacity(count)
                for _ in 0..<count {
                    if version >= 2 {
                        let name = cstr(at, 32)
                        let lsb = try readU8(at + 32)
                        let msb = try readU8(at + 33)
                        at += 34
                        banks.append(
                            WOPLBank(
                                name: name, msb: msb, lsb: lsb, percussion: percussion,
                                instruments: []))
                    } else {
                        banks.append(
                            WOPLBank(
                                name: "", msb: 0, lsb: 0, percussion: percussion,
                                instruments: []))
                    }
                }
                return banks
            }
            func parseInstruments(_ banks: inout [WOPLBank]) {
                for bi in banks.indices {
                    var instruments: [WOPLInstrument] = []
                    instruments.reserveCapacity(instrumentsPerBank)
                    for _ in 0..<instrumentsPerBank {
                        instruments.append(parseInstrument(at: at))
                        at += instSize
                    }
                    banks[bi].instruments = instruments
                }
            }
            var melodic = try parseHeaders(count: melodicCount, percussion: false)
            var percussion = try parseHeaders(count: percussionCount, percussion: true)
            parseInstruments(&melodic)
            parseInstruments(&percussion)
            return WOPLBankSet(
                version: version,
                melodicBanks: melodic,
                percussionBanks: percussion,
                deepTremolo: flags & 0x01 != 0,
                deepVibrato: flags & 0x02 != 0,
                mt32Defaults: flags & 0x04 != 0,
                volumeModelId: volumeModel)
        }
    }

    private static func checkedTotal(header: Int, banks: Int, meta: Int, inst: Int) throws -> Int {
        var total = header
        total = try add(total, try mul(banks, meta))
        total = try add(total, try mul(try mul(banks, instrumentsPerBank), inst))
        return total
    }

    private static func add(_ a: Int, _ b: Int) throws -> Int {
        if a > Int.max - b { throw WOPLError.tooLarge }
        return a + b
    }

    private static func mul(_ a: Int, _ b: Int) throws -> Int {
        if a != 0 && b > Int.max / a { throw WOPLError.tooLarge }
        return a * b
    }
}
