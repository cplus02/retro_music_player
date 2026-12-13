// SPDX-License-Identifier: GPL-3.0-or-later
// S04: programmatic SMF/RMI/KAR byte builder for parser tests (E02+).
// Builds legal files and malformed inputs (bad VLQ, truncated tracks, tail
// garbage, split SysEx, multi-port, SMPTE). KAR needs no container: it is an
// SMF carrying @K lyrics (see text/meta helpers).

import Foundation

public enum SMFBuilder {
    // MARK: - primitives

    public static func be16(_ v: UInt16) -> [UInt8] {
        [UInt8(v >> 8), UInt8(v & 0xFF)]
    }

    public static func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    /// RIFF chunk sizes are little-endian per the RIFF spec (SMF's own
    /// MThd/MTrk lengths above stay big-endian per the SMF spec).
    public static func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
    }

    /// Standard VLQ (clamped to 0x0FFF_FFFF).
    public static func vlq(_ value: UInt32) -> [UInt8] {
        var bytes: [UInt8] = []
        var n = value & 0x0FFF_FFFF
        repeat {
            bytes.insert(UInt8(n & 0x7F), at: 0)
            n >>= 7
        } while n > 0
        for i in 0..<(bytes.count - 1) {
            bytes[i] |= 0x80
        }
        return bytes
    }

    /// Malformed VLQ: `count` continuation bytes, never terminated.
    public static func badVLQ(bytes count: Int = 8) -> [UInt8] {
        Array(repeating: 0x81, count: count)
    }

    // MARK: - track assembly

    /// Assembles one MTrk body event-by-event.
    public struct Track {
        public var bytes: [UInt8] = []
        public init() {}

        public mutating func event(delta: UInt32, status: [UInt8]) {
            bytes += SMFBuilder.vlq(delta) + status
        }

        /// Escape hatch for malformations (running status, bad VLQ, ...).
        public mutating func raw(_ b: [UInt8]) {
            bytes += b
        }

        public mutating func raw(_ b: UInt8...) {
            bytes += b
        }

        public mutating func noteOn(
            delta: UInt32 = 0, channel: UInt8, key: UInt8, velocity: UInt8
        ) {
            event(delta: delta, status: [0x90 | (channel & 0x0F), key, velocity])
        }

        public mutating func noteOff(
            delta: UInt32 = 0, channel: UInt8, key: UInt8, velocity: UInt8 = 64
        ) {
            event(delta: delta, status: [0x80 | (channel & 0x0F), key, velocity])
        }

        public mutating func zeroVelNoteOn(delta: UInt32 = 0, channel: UInt8, key: UInt8) {
            event(delta: delta, status: [0x90 | (channel & 0x0F), key, 0x00])
        }

        public mutating func cc(
            delta: UInt32 = 0, channel: UInt8, controller: UInt8, value: UInt8
        ) {
            event(delta: delta, status: [0xB0 | (channel & 0x0F), controller, value])
        }

        public mutating func programChange(delta: UInt32 = 0, channel: UInt8, program: UInt8) {
            event(delta: delta, status: [0xC0 | (channel & 0x0F), program])
        }

        public mutating func pitchBend(delta: UInt32 = 0, channel: UInt8, lsb: UInt8, msb: UInt8) {
            event(delta: delta, status: [0xE0 | (channel & 0x0F), lsb, msb])
        }

        public mutating func meta(delta: UInt32 = 0, type: UInt8, payload: [UInt8]) {
            event(
                delta: delta,
                status: [0xFF, type] + SMFBuilder.vlq(UInt32(payload.count)) + payload
            )
        }

        /// Text-family meta: 0x01 text, 0x02 copyright, 0x03 track name,
        /// 0x05 lyrics, 0x06 marker. Payload is raw bytes (caller encodes).
        public mutating func text(delta: UInt32 = 0, type: UInt8, bytes payload: [UInt8]) {
            meta(delta: delta, type: type, payload: payload)
        }

        public mutating func tempo(delta: UInt32 = 0, usPerQuarter: UInt32) {
            let b = [
                UInt8((usPerQuarter >> 16) & 0xFF),
                UInt8((usPerQuarter >> 8) & 0xFF),
                UInt8(usPerQuarter & 0xFF),
            ]
            meta(delta: delta, type: 0x51, payload: b)
        }

        public mutating func timeSignature(
            delta: UInt32 = 0, numerator: UInt8, denominatorPow2: UInt8,
            clocksPerClick: UInt8 = 24, notes32PerQuarter: UInt8 = 8
        ) {
            meta(
                delta: delta, type: 0x58,
                payload: [numerator, denominatorPow2, clocksPerClick, notes32PerQuarter]
            )
        }

        /// MIDI port prefix (FF 21): affects this track's later events only.
        public mutating func port(delta: UInt32 = 0, _ port: UInt8) {
            meta(delta: delta, type: 0x21, payload: [port])
        }

        public mutating func channelPrefix(delta: UInt32 = 0, _ channel: UInt8) {
            meta(delta: delta, type: 0x20, payload: [channel])
        }

        public mutating func smpteOffset(
            delta: UInt32 = 0, hour: UInt8, minute: UInt8, second: UInt8,
            frame: UInt8, subFrame: UInt8
        ) {
            meta(delta: delta, type: 0x54, payload: [hour, minute, second, frame, subFrame])
        }

        /// Complete SysEx as given (caller includes F0/F7 delimiters).
        public mutating func sysEx(delta: UInt32 = 0, bytes payload: [UInt8]) {
            event(delta: delta, status: payload)
        }

        /// Unterminated F0 part (cross-tick continuation starts here).
        public mutating func sysExStart(delta: UInt32 = 0, bytes payload: [UInt8]) {
            event(delta: delta, status: [0xF0] + SMFBuilder.vlq(UInt32(payload.count)) + payload)
        }

        /// F7 continuation (or standalone escape when nothing is pending).
        public mutating func sysExContinue(delta: UInt32 = 0, bytes payload: [UInt8]) {
            event(delta: delta, status: [0xF7] + SMFBuilder.vlq(UInt32(payload.count)) + payload)
        }

        public mutating func endOfTrack(delta: UInt32 = 0) {
            meta(delta: delta, type: 0x2F, payload: [])
        }

        /// Wrap the body as MTrk. `declaredLength` overrides the chunk length
        /// (larger = truncated track: chunk runs past available bytes).
        public func build(declaredLength: UInt32? = nil) -> [UInt8] {
            let n = declaredLength ?? UInt32(bytes.count)
            return Array("MTrk".utf8) + SMFBuilder.be32(n) + bytes
        }
    }

    // MARK: - file assembly

    public static func ppq(_ ticks: UInt16) -> UInt16 {
        ticks & 0x7FFF
    }

    /// SMPTE division word: `fps` in {-24,-25,-29,-30} (two's complement).
    public static func smpte(fps: Int, ticksPerFrame: UInt8) -> UInt16 {
        UInt16(UInt8(bitPattern: Int8(fps))) << 8 | UInt16(ticksPerFrame)
    }

    public static func file(
        format: UInt16,
        division: UInt16,
        tracks: [[UInt8]],
        prefixNoise: [UInt8] = [],
        tailGarbage: [UInt8] = [],
        headerLength: UInt32 = 6
    ) -> Data {
        var out = prefixNoise
        out +=
            Array("MThd".utf8) + be32(headerLength) + be16(format)
            + be16(UInt16(tracks.count)) + be16(division)
        if headerLength > 6 {
            out += [UInt8](repeating: 0, count: Int(headerLength - 6))
        }
        for t in tracks {
            out += t
        }
        out += tailGarbage
        return Data(out)
    }

    // MARK: - RIFF/RMI wrapper

    /// Minimal nested `RIFF .... DLS ` chunk from raw content bytes. The
    /// content is NOT a valid downloadable-sounds file (parser-level tests
    /// only check detection/extraction/budgeting, per E03).
    public static func dlsChunk(content: [UInt8]) -> [UInt8] {
        let inner: [UInt8] = Array("DLS ".utf8) + content
        var out: [UInt8] = Array("RIFF".utf8) + le32(UInt32(inner.count)) + inner
        if inner.count % 2 == 1 {
            out += [0]
        }
        return out
    }

    /// RIFF RMID file: `data` chunk + optional LIST INFO + optional DLS.
    /// `infoFirst` puts LIST INFO before `data` (order must not matter).
    public static func rmi(
        smf: Data,
        info: [(fourCC: String, text: [UInt8])] = [],
        dlsContent: [UInt8]? = nil,
        infoFirst: Bool = false
    ) -> Data {
        var dataChunk: [UInt8] =
            Array("data".utf8) + le32(UInt32(smf.count)) + [UInt8](smf)
        if smf.count % 2 == 1 {
            dataChunk += [0]
        }
        var listChunk: [UInt8] = []
        if !info.isEmpty {
            var list: [UInt8] = Array("INFO".utf8)
            for (cc, text) in info {
                var sub = Array(cc.utf8) + le32(UInt32(text.count)) + text
                if text.count % 2 == 1 {
                    sub += [0]
                }
                list += sub
            }
            listChunk = Array("LIST".utf8) + le32(UInt32(list.count)) + list
        }
        var body: [UInt8] = Array("RMID".utf8)
        body += infoFirst ? listChunk + dataChunk : dataChunk + listChunk
        if let dlsContent {
            body += dlsChunk(content: dlsContent)
        }
        var out: [UInt8] = Array("RIFF".utf8) + le32(UInt32(body.count)) + body
        if body.count % 2 == 1 {
            out += [0]
        }
        return Data(out)
    }
}
