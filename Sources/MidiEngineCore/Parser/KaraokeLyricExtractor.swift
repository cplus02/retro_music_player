// SPDX-License-Identifier: GPL-3.0-or-later
// karaoke lyric source selection (ENGINE_SPEC §4.1 item 7).
// File-wide @K detection picks exactly one lyric stream; the two never mix.
// Texts stay raw bytes (slices); RIFFMIDIParser decodes.

public struct KaraokeLyricExtractor: Sendable {
    public init() {}

    /// One lyric (or header) line: tick, source track, arena text, break mark.
    public struct Line: Sendable, Equatable {
        public enum BreakBefore: Sendable, Equatable {
            case none
            case newLine
            case newParagraph
        }

        public var tick: UInt32
        public var track: Int
        public var slice: PayloadSlice
        public var breakBefore: BreakBefore

        public init(
            tick: UInt32, track: Int, slice: PayloadSlice,
            breakBefore: BreakBefore = .none
        ) {
            self.tick = tick
            self.track = track
            self.slice = slice
            self.breakBefore = breakBefore
        }
    }

    public struct Result: Sendable, Equatable {
        /// Lyric lines in file order (track, then tick).
        public var lines: [Line]
        /// `@`-headed FF 01 metadata (detector + `@T`/`@L`/…). Empty unless KAR.
        public var headers: [Line]

        public init(lines: [Line] = [], headers: [Line] = []) {
            self.lines = lines
            self.headers = headers
        }
    }

    /// Extract lyrics from a parsed file.
    public func extract(from file: ParsedMIDIFile) -> Result {
        var karMode = false
        scan: for track in file.tracks {
            for event in track.events {
                guard event.kind == .meta, event.data1 == 0x01,
                    let slice = event.payloadSlice
                else {
                    continue
                }
                let bytes = file.arena[slice]
                if bytes.count >= 2, bytes[bytes.startIndex] == 0x40,
                    bytes[bytes.startIndex + 1] == 0x4B
                {
                    karMode = true
                    break scan
                }
            }
        }
        var lines: [Line] = []
        var headers: [Line] = []
        let wanted: UInt8 = karMode ? 0x01 : 0x05
        for (trackIndex, track) in file.tracks.enumerated() {
            for event in track.events {
                guard event.kind == .meta, event.data1 == wanted,
                    let slice = event.payloadSlice
                else {
                    continue
                }
                // Invariant: MIDI core model stores every text-family meta in the arena,
                // so text events always carry slices. Anything else is our bug.
                let bytes = file.arena[slice]
                if karMode, let first = bytes.first, first == 0x40 {
                    headers.append(
                        Line(tick: event.tick, track: trackIndex, slice: slice)
                    )
                    continue
                }
                guard !bytes.isEmpty else {
                    continue  // Silent empties carry nothing.
                }
                if karMode {
                    let mark = bytes[bytes.startIndex]
                    if mark == 0x2F || mark == 0x5C {
                        let advanced = PayloadSlice(
                            offset: slice.offset + 1, length: slice.length - 1
                        )
                        lines.append(
                            Line(
                                tick: event.tick, track: trackIndex, slice: advanced,
                                breakBefore: mark == 0x2F ? .newLine : .newParagraph
                            )
                        )
                        continue
                    }
                }
                lines.append(Line(tick: event.tick, track: trackIndex, slice: slice))
            }
        }
        return Result(lines: lines, headers: headers)
    }
}
