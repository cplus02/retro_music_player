// SPDX-License-Identifier: GPL-3.0-or-later
// structured SysEx decoding (ENGINE_SPEC §5.2, §5.3).
//
// Input is an MIDI core model-framed message (leading F0, trailing F7). Device IDs are
// never filtered. Every GS/XG/GM message decodes to a structured event (never
// raw) except MTS, which passes through with its Device ID rewritten to 0x7F.

import MidiEngineCore

/// XG part mode (`08 pp 07`).
public enum XGPartMode: UInt8, Sendable, Equatable {
    case normal
    case drum
    case drums1
    case drums2
    case drums3
    case drums4

    public var isDrum: Bool { self != .normal }
}

/// MT-32 part 1-8 + rhythm channel assignment, wire values (0-15 = MIDI
/// channel 0-based, 16 = OFF).
public struct MT32ChannelAssignment: Sendable, Equatable {
    public var channels: InlineArray<9, UInt8>

    public init(_ channels: InlineArray<9, UInt8>) {
        self.channels = channels
    }

    public static func == (lhs: MT32ChannelAssignment, rhs: MT32ChannelAssignment) -> Bool {
        for i in 0..<9 {
            if lhs.channels[i] != rhs.channels[i] {
                return false
            }
        }
        return true
    }
}

/// One decoded SysEx message. Multi-byte effect blocks may yield several.
public enum DecodedSysEx: Sendable, Equatable {
    /// System reset (shared `ResetMarker`; never `.mt32`, which routes below).
    case reset(ResetMarker)
    /// GS `USE FOR RHYTHM PART` (map 1-2 when drum, 0 when melodic).
    case gsRhythmPart(channel: UInt8, isDrum: Bool, map: UInt8)
    case gsDrumKey(map: UInt8, key: UInt8, parameter: DrumKeyParameter, value: UInt8)
    case xgPartMode(channel: UInt8, mode: XGPartMode)
    /// Normalized 0...1 linear gain (port-scoped; backend smooths 5 ms).
    case masterVolume(level: Float)
    case masterFineTuning(cents: Float)
    case masterCoarseTuning(semitones: Int8)
    /// GS `40 1p 16` / XG `08 pp 08` Part Key Shift (semitones, ±24).
    case partCoarseTuning(channel: UInt8, semitones: Int8)
    case xgPartPan(channel: UInt8, value: UInt8)
    case xgEffect(address: UInt8, value: UInt8, low: UInt8?)
    case xgPartEffect(channel: UInt8, address: UInt8, value: UInt8)
    case effect(EffectMacroEvent)
    case gsChorusParameter(address: UInt8, value: UInt8)
    case gsInsertionType(UInt16)
    case gsInsertionParameter(address: UInt8, value: UInt8)
    case gsPartInsertion(channel: UInt8, enabled: Bool)
    case gsDelayParameter(index: UInt8, value: UInt8)
    case gsEQParameter(index: UInt8, value: UInt8)
    case gsPartEQ(channel: UInt8, enabled: Bool)
    case gsPartSend(channel: UInt8, controller: UInt8, value: UInt8)
    /// Full message bytes with Device ID rewritten to 0x7F (caller arenas it).
    case mtsPassthrough(data: [UInt8])
    case scaleTuning(channel: UInt8, tuning: OctaveTuning)
    case hardwareDisplay(HardwareDisplayEvent)
    /// MT-32 part 1-8 + rhythm channel assignment.
    case mt32ChannelAssignment(MT32ChannelAssignment)

}

public struct SysExDecodeResult: Sendable, Equatable {
    public var events: [DecodedSysEx]
    /// A Roland checksum failed validation; parsing continued anyway (§5.2).
    public var rolandChecksumFixed: Bool

    public init(events: [DecodedSysEx] = [], rolandChecksumFixed: Bool = false) {
        self.events = events
        self.rolandChecksumFixed = rolandChecksumFixed
    }
}

/// Stateless SysEx decoder. Runs at load/Chase time (control side).
public struct SysExDecoder: Sendable {
    private let display = HardwareDisplayDecoder()

    public init() {}

    public func decode(_ message: ArraySlice<UInt8>) -> SysExDecodeResult {
        let n = message.count
        guard n >= 2, at(message, 0) == 0xF0, at(message, n - 1) == 0xF7 else {
            return SysExDecodeResult()
        }
        // Resets first (shared matcher; MT-32 DT1 falls through to §5.6 data).
        if let marker = ResetMarker.classify(message), marker != .mt32 {
            return SysExDecodeResult(
                events: [.reset(marker)], rolandChecksumFixed: rolandFixed(message)
            )
        }
        if n >= 4, at(message, 1) == 0x7E || at(message, 1) == 0x7F {
            return decodeUniversal(message)
        }
        if ResetMarker.isGSSysEx(message) || isRolandDisplay(message)
            || ResetMarker.isMT32Data(message)
        {
            return decodeRoland(message)
        }
        if ResetMarker.isXGSysEx(message) {
            return decodeXG(message)
        }
        return SysExDecodeResult()
    }

    // MARK: - Roland checksum

    /// Roland 7-bit checksum over address + data bytes (CompatEngine uses this to
    /// rebuild corrected messages for forwarding).
    public static func rolandChecksum(of payload: ArraySlice<UInt8>) -> UInt8 {
        var sum = 0
        for byte in payload { sum += Int(byte) }
        return UInt8((128 - sum & 0x7F) & 0x7F)
    }

    /// True when the message is a structurally complete Roland DT1 (models
    /// 42/16/45) whose checksum byte mismatches.
    private func rolandFixed(_ message: ArraySlice<UInt8>) -> Bool {
        let n = message.count
        guard n >= 10, at(message, 1) == 0x41, at(message, 4) == 0x12,
            [0x42, 0x16, 0x45].contains(at(message, 3))
        else { return false }
        let payload = message[(message.startIndex + 5)..<(message.startIndex + n - 2)]
        return Self.rolandChecksum(of: payload) != at(message, n - 2)
    }

    private func isRolandDisplay(_ message: ArraySlice<UInt8>) -> Bool {
        message.count >= 6 && at(message, 0) == 0xF0 && at(message, 1) == 0x41
            && at(message, 3) == 0x45 && at(message, 4) == 0x12
    }

    // MARK: - Universal (7E/7F)

    private func decodeUniversal(_ message: ArraySlice<UInt8>) -> SysExDecodeResult {
        let n = message.count
        guard n >= 6 else { return SysExDecodeResult() }
        // MTS passthrough (any length, Device ID rewritten to All Call).
        if at(message, 3) == 0x08 {
            var data = Array(message)
            data[2] = 0x7F
            return SysExDecodeResult(events: [.mtsPassthrough(data: data)])
        }
        if at(message, 1) == 0x7F, at(message, 3) == 0x04, at(message, 4) == 0x05 {
            return decodeGM2GlobalParameter(message)
        }
        guard n == 8, at(message, 3) == 0x04 else { return SysExDecodeResult() }
        switch at(message, 4) {
        case 0x01:  // Master Volume (14-bit).
            let value = Int(at(message, 5)) | Int(at(message, 6)) << 7
            return SysExDecodeResult(events: [.masterVolume(level: Float(value) / 16383)])
        case 0x03:  // Master Fine Tuning (center 8192).
            let value = Int(at(message, 5)) | Int(at(message, 6)) << 7
            let cents = (Float(value) - 8192) * 100 / 8192
            return SysExDecodeResult(events: [.masterFineTuning(cents: cents)])
        case 0x04:  // Master Coarse Tuning (mm - 64 semitones).
            let semitones = Int(at(message, 6)) - 64
            return SysExDecodeResult(events: [.masterCoarseTuning(semitones: Int8(semitones))])
        default:
            return SysExDecodeResult()
        }
    }

    /// GM2 Global Parameter Control: `F0 7F dev 04 05 sl ww pp <slot path>
    /// (<param id> <value>)… F7`. Only the GM2 Reverb (01 01) and Chorus
    /// (01 02) slots with one-byte ids/values are defined; anything else is
    /// ignored (no state change).
    private func decodeGM2GlobalParameter(_ message: ArraySlice<UInt8>) -> SysExDecodeResult {
        let n = message.count
        guard n >= 13, at(message, 5) == 1, at(message, 6) == 1, at(message, 7) == 1 else {
            return SysExDecodeResult()
        }
        let slot = Int(at(message, 8)) << 8 | Int(at(message, 9))
        var events: [DecodedSysEx] = []
        var i = 10
        while i + 1 < n - 1 {  // (id, value) pairs up to the trailing F7.
            let id = at(message, i)
            let value = at(message, i + 1)
            switch (slot, id) {
            case (0x0101, 0): events.append(.effect(.gm2ReverbType(value)))
            case (0x0101, 1): events.append(.effect(.gm2ReverbTime(value)))
            case (0x0102, 0): events.append(.effect(.gm2ChorusType(value)))
            case (0x0102, 1): events.append(.effect(.gm2ChorusModRate(value)))
            case (0x0102, 2): events.append(.effect(.gm2ChorusModDepth(value)))
            case (0x0102, 3): events.append(.gsChorusParameter(address: 0x3B, value: value))
            case (0x0102, 4): events.append(.gsChorusParameter(address: 0x3F, value: value))
            default: break
            }
            i += 2
        }
        return SysExDecodeResult(events: events)
    }

    // MARK: - Roland DT1 (41 dev 42/16/45 12)

    private func decodeRoland(_ message: ArraySlice<UInt8>) -> SysExDecodeResult {
        let n = message.count
        let fixed = rolandFixed(message)
        guard n >= 11 else { return SysExDecodeResult(rolandChecksumFixed: fixed) }
        let base = message.startIndex
        let model = at(message, 3)
        let addr = Int(at(message, 5)) << 16 | Int(at(message, 6)) << 8 | Int(at(message, 7))
        let data = message[(base + 8)..<(base + n - 2)]
        var events: [DecodedSysEx] = []
        switch model {
        case 0x42:
            decodeGS(addr: addr, data: data, events: &events)
        case 0x16:
            decodeMT32(addr: addr, data: data, events: &events)
        case 0x45:
            decodeSCDisplay(addr: addr, data: data, events: &events)
        default:
            break
        }
        return SysExDecodeResult(events: events, rolandChecksumFixed: fixed)
    }

    private func decodeGS(addr: Int, data: ArraySlice<UInt8>, events: inout [DecodedSysEx]) {
        // SC-8850 p.240: 41 mP rr. DT1 addresses carry at 128, not 256.
        if addr >> 16 == 0x41 {
            let start = ((addr >> 8) & 0xFF) * 128 + (addr & 0xFF)
            guard addr & 0x8080 == 0 else { return }
            for (offset, byte) in data.enumerated() where byte < 128 {
                let address = start + offset
                guard address < 0x20 * 128 else { break }
                let parameter: DrumKeyParameter
                switch (address >> 7) & 0x0F {
                case 1: parameter = .pitchCoarse
                case 2: parameter = .level
                case 4: parameter = .pan
                case 5: parameter = .reverbSend
                case 6: parameter = .chorusSend
                case 9: parameter = .delaySend
                default: continue
                }
                // PLAY NOTE NUMBER is centred on C4 (60), unlike NRPN 18h (64).
                let value = parameter == .pitchCoarse ? min(127, byte + 4) : byte
                events.append(.gsDrumKey(
                    map: UInt8(address >> 11) + 1, key: UInt8(address & 127),
                    parameter: parameter, value: value))
            }
            return
        }
        // Master Volume (single byte; first of a block wins).
        if addr == 0x40_0004, let first = data.first {
            events.append(.masterVolume(level: Float(first) / 127))
            return
        }
        var i = 0
        let bytes = Array(data)
        while i < bytes.count {
            let a = addr + i
            // EFX TYPE is a single two-byte value, not two independent writes.
            if a == 0x40_0300 {
                guard i + 1 < bytes.count else { break }
                events.append(.gsInsertionType(UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])))
                i += 2
                continue
            }
            // Master Tune (40 00 00): four 4-bit nibbles, 0x0400 = 0, 0.1 cent/step.
            if a == 0x40_0000 {
                if bytes.count - i >= 4 {
                    events.append(
                        .masterFineTuning(cents: nibbleMasterTune(bytes[i..<(i + 4)], limit: 100)))
                    i += 4
                    continue
                }
                break
            }
            // Scale tuning block (40 1p 40 + 12 bytes).
            if a & 0xFFF0FF == 0x401040 {
                if bytes.count - i >= 12 {
                    let part = UInt8((a >> 8) & 0x0F)
                    events.append(
                        .scaleTuning(
                            channel: gsPartChannel(part),
                            tuning: octaveTuning(bytes[(i..<(i + 12))])
                        ))
                    i += 12
                    continue
                }
                break  // Truncated scale block: nothing completable remains.
            }
            let value = bytes[i]
            switch a {
            case 0x40_0130: events.append(.effect(.gsReverbMacro(value)))
            case 0x40_0131: events.append(.effect(.gsReverbCharacter(value)))
            case 0x40_0132 where value <= 7: events.append(.effect(.gsReverbPreLPF(value)))
            case 0x40_0133: events.append(.effect(.gsReverbLevel(value)))
            case 0x40_0134: events.append(.effect(.gsReverbTime(value)))
            case 0x40_0135: events.append(.effect(.gsReverbDelayFeedback(value)))
            case 0x40_0005:  // Master Key Shift (0x28...0x58, 0x40 = 0).
                events.append(.masterCoarseTuning(semitones: keyShift(value)))
            case 0x40_0138: events.append(.effect(.gsChorusMacro(value)))
            case 0x40_013A: events.append(.effect(.gsChorusLevel(value)))
            case 0x40_0139 where value <= 7, 0x40_013B...0x40_0140:
                events.append(.gsChorusParameter(address: UInt8(a & 0xFF), value: value))
            // SC-8850 p. 237: 1A is unused; 1B...1E are Source/Depth 1 and 2.
            case 0x40_0303...0x40_0319, 0x40_031B...0x40_031E:
                events.append(.gsInsertionParameter(address: UInt8(a & 0xFF), value: value))
            case 0x40_031F where value <= 1:
                events.append(.gsInsertionParameter(address: 0x1F, value: value))
            case 0x40_0150...0x40_015A:
                let index = UInt8(a - 0x40_0150)
                switch index {
                case 0 where value > 9, 1 where value > 7: break
                case 2 where !(1...115).contains(value): break
                case 3, 4:
                    if (1...120).contains(value) {
                        events.append(.gsDelayParameter(index: index, value: value))
                    }
                default: events.append(.gsDelayParameter(index: index, value: value))
                }
            case 0x40_0200...0x40_0203:
                let index = UInt8(a - 0x40_0200)
                if index.isMultiple(of: 2) ? value <= 1 : (52...76).contains(value) {
                    events.append(.gsEQParameter(index: index, value: value))
                }
            default:
                let gsPart = gsPartChannel(UInt8((a >> 8) & 0x0F))
                switch a & 0xFFF0FF {
                case 0x404022 where value <= 1:
                    events.append(.gsPartInsertion(channel: gsPart, enabled: value == 1))
                case 0x404020 where value <= 1:
                    events.append(.gsPartEQ(channel: gsPart, enabled: value == 1))
                case 0x401021, 0x401022, 0x40102C:
                    let cc: UInt8 = a & 0xFF == 0x21 ? 93 : (a & 0xFF == 0x22 ? 91 : 94)
                    events.append(.gsPartSend(channel: gsPart, controller: cc, value: value))
                default: break
                }
                // Part Key Shift (40 1p 16). The Fine offset (40 1p 17) is a
                // Hz offset, not a pitch shift in cents: not modelled.
                if a & 0xFFF0FF == 0x401016 {
                    let part = UInt8((a >> 8) & 0x0F)
                    events.append(
                        .partCoarseTuning(
                            channel: gsPartChannel(part), semitones: keyShift(value)))
                }
                // USE FOR RHYTHM PART (40 1p 15).
                if a & 0xFFF0FF == 0x401015 {
                    let part = UInt8((a >> 8) & 0x0F)
                    switch value {
                    case 0:
                        events.append(
                            .gsRhythmPart(
                                channel: gsPartChannel(part), isDrum: false, map: 0
                            ))
                    case 1, 2:
                        events.append(
                            .gsRhythmPart(
                                channel: gsPartChannel(part), isDrum: true, map: value
                            ))
                    default:
                        break
                    }
                }
            }
            i += 1
        }
    }

    /// GS part nibble to 0-based channel (0 -> Ch 10, 1-9 -> Ch 1-9, A-F -> Ch 11-16).
    private func gsPartChannel(_ part: UInt8) -> UInt8 {
        if part == 0 { return 9 }
        if part <= 9 { return part - 1 }
        return part
    }

    private func decodeMT32(addr: Int, data: ArraySlice<UInt8>, events: inout [DecodedSysEx]) {
        // LCD text (start-exact; partial writes need a framebuffer CompatEngine lacks).
        if addr == 0x20_0000, !data.isEmpty {
            events.append(
                .hardwareDisplay(
                    .lcdText(
                        source: .mt32, text: display.lcdText(data, max: 20)
                    )))
        }
        // Channel assignment (any write covering 10 00 0D + 9 bytes).
        let base = 0x10_000D
        if addr <= base, addr + data.count >= base + 9 {
            let offset = base - addr
            var channels: InlineArray<9, UInt8> = [16, 16, 16, 16, 16, 16, 16, 16, 16]
            for k in 0..<9 {
                channels[k] = data[data.startIndex + offset + k]
            }
            events.append(.mt32ChannelAssignment(MT32ChannelAssignment(channels)))
        }
    }

    private func decodeSCDisplay(addr: Int, data: ArraySlice<UInt8>, events: inout [DecodedSysEx]) {
        if addr == 0x10_0000, !data.isEmpty {
            events.append(
                .hardwareDisplay(
                    .lcdText(
                        source: .sc, text: display.lcdText(data, max: 32)
                    )))
            return
        }
        // Bitmap pages (10 0p 00, p 1-15, start-exact, 64+ bytes).
        if addr & 0xFFF0FF == 0x100000, addr & 0xFF == 0,
            addr & 0x00_0F00 != 0, data.count >= 64
        {
            let page = UInt8((addr >> 8) & 0xFF)
            events.append(
                .hardwareDisplay(
                    .dotMatrix(
                        source: .sc, page: page, matrix: display.scBitmap(data)
                    )))
        }
    }

    // MARK: - Yamaha XG (43 1n 4C)

    private func decodeXG(_ message: ArraySlice<UInt8>) -> SysExDecodeResult {
        let n = message.count
        guard n >= 8 else { return SysExDecodeResult() }
        let base = message.startIndex
        let addr = Int(at(message, 4)) << 16 | Int(at(message, 5)) << 8 | Int(at(message, 6))
        let data = message[(base + 7)..<(base + n - 1)]
        var events: [DecodedSysEx] = []
        // MU1000/2000 Data List pp. 94, 99–101, 106. Parameter Change
        // carries exactly one parameter; a truncated pair is not an MSB edit.
        if addr >> 8 == 0x0201 {
            let a = UInt8(addr & 0xFF)
            guard let value = data.first, value < 128 else { return .init() }
            switch a {
            case 0, 0x20, 0x40...0x55:
                guard a.isMultiple(of: 2), data.count == 2, let low = data.last, low < 128 else { return .init() }
                return .init(events: [.xgEffect(address: a, value: value, low: low)])
            case 2...0x0D, 0x10...0x15, 0x22...0x2E, 0x30...0x35, 0x56...0x5B, 0x70...0x75:
                guard data.count == 1, a != 0x5A || value <= 1,
                      a != 0x5B || value <= 65 || value == 127,
                      value != 0 || (a != 0x0D && a != 0x2D && a != 0x57) else { return .init() }
                return .init(events: [.xgEffect(address: a, value: value, low: nil)])
            default: return .init()
            }
        }
        if addr >> 12 == 0x080, (0x11...0x14).contains(addr & 0xFF),
           data.count == 1, let value = data.first, value < 128 {
            return .init(events: [.xgPartEffect(channel: UInt8((addr >> 8) & 15),
                                                address: UInt8(addr & 0xFF), value: value)])
        }
        // MU128 System, All Parameter Reset (receive only).
        if addr == 0x00_007F, data.count == 1, data.first == 0 {
            return SysExDecodeResult(events: [.reset(.xg)])
        }
        // Master Volume (single byte).
        if addr == 0x00_0004, let first = data.first {
            events.append(.masterVolume(level: Float(first) / 127))
            return SysExDecodeResult(events: events)
        }
        // Master Tune (00 00 00, four nibbles) and Master Transpose (00 00 06).
        if addr == 0x00_0000, data.count >= 4 {
            events.append(
                .masterFineTuning(
                    cents: nibbleMasterTune(
                        data[data.startIndex..<(data.startIndex + 4)], limit: 102.4)
                ))
            return SysExDecodeResult(events: events)
        }
        if addr == 0x00_0006, let first = data.first {
            events.append(.masterCoarseTuning(semitones: keyShift(first)))
            return SysExDecodeResult(events: events)
        }
        // Random Pan (0) has no CC10 equivalent. Preserve the existing position.
        if addr & 0xFF00FF == 0x08_000E, (addr >> 8) & 0xFF < 0x10, let first = data.first {
            if first != 0 {
                events.append(.xgPartPan(channel: UInt8((addr >> 8) & 0xFF), value: first))
            }
        }
        // Part Note Shift (08 pp 08). Detune (08 pp 09–0A) is Hz-based: not modelled.
        if addr & 0xFF00FF == 0x08_0008, (addr >> 8) & 0xFF < 0x10, let first = data.first {
            events.append(
                .partCoarseTuning(channel: UInt8((addr >> 8) & 0xFF), semitones: keyShift(first)))
        }
        // Display letter (start-exact).
        if addr == 0x06_0000, !data.isEmpty {
            events.append(
                .hardwareDisplay(
                    .lcdText(
                        source: .mu, text: display.lcdText(data, max: 32)
                    )))
            return SysExDecodeResult(events: events)
        }
        // Display bitmap (start-exact 07 00 00; vh expansions unsupported).
        if addr == 0x07_0000 {
            if data.count >= 48 {
                events.append(
                    .hardwareDisplay(
                        .dotMatrix(
                            source: .mu, page: 0, matrix: display.muBitmap(data)
                        )))
            }
            return SysExDecodeResult(events: events)
        }
        // Part-indexed block (08 pp xx, pp < 16).
        if addr & 0xFF00FF == 0x08_0007, (addr >> 8) & 0xFF < 0x10, let first = data.first {
            let channel = UInt8((addr >> 8) & 0xFF)
            let mode: XGPartMode? =
                switch first {
                case 0: .normal
                case 1: .drum
                case 2: .drums1
                case 3: .drums2
                case 4: .drums3
                case 5: .drums4
                default: nil
                }
            if let mode {
                events.append(.xgPartMode(channel: channel, mode: mode))
            }
        }
        if addr & 0xFF00FF == 0x08_0041, (addr >> 8) & 0xFF < 0x10 {
            if data.count >= 12 {
                let channel = UInt8((addr >> 8) & 0xFF)
                events.append(
                    .scaleTuning(
                        channel: channel,
                        tuning: octaveTuning(data[data.startIndex..<(data.startIndex + 12)])
                    ))
            }
        }
        return SysExDecodeResult(events: events)
    }


    // MARK: - Helpers

    /// GS/XG key shift byte (0x28...0x58, 0x40 = 0) to semitones, clamped to ±24.
    private func keyShift(_ value: UInt8) -> Int8 {
        Int8(min(max(Int(value) - 64, -24), 24))
    }

    /// GS/XG Master Tune: four nibbles (0x0400 = 0), 0.1 cent per step.
    private func nibbleMasterTune(_ bytes: ArraySlice<UInt8>, limit: Float) -> Float {
        var value = 0
        for byte in bytes.prefix(4) { value = value << 4 | Int(byte & 0x0F) }
        return min(max(Float(value - 1024) / 10, -limit), limit)
    }

    /// GS/XG scale-tuning bytes (12, 64-center, 1 cent/step) to cents offsets.
    private func octaveTuning(_ bytes: ArraySlice<UInt8>) -> OctaveTuning {
        var values: [Float] = []
        values.reserveCapacity(12)
        for byte in bytes.prefix(12) {
            values.append(Float(Int(byte) - 64))
        }
        return OctaveTuning(values)
    }

    private func at(_ message: ArraySlice<UInt8>, _ index: Int) -> UInt8 {
        message[message.startIndex + index]
    }
}
