// SPDX-License-Identifier: GPL-3.0-or-later
// Pure presentation builders extracted from SongPreparer (P1-3): lyrics (tick + UI timeline) and score measure snapshot. Signatures and semantics unchanged.

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer

extension SongPreparer {
    /// Lyrics in both shapes (SequencerEngine (tick, text) cursors + UI timeline).
    /// Type 2 maps track → segment index; other formats pool every track.
    static func buildLyrics(
        file: ParsedMIDIFile, prepared: PreparedSong, encoding: String.Encoding
    ) -> (e13: [[(tick: UInt32, text: String)]], timeline: LyricsTimeline) {
        let result = KaraokeLyricExtractor().extract(from: file)
        let isType2 = file.format == .type2
        var e13: [[(tick: UInt32, text: String)]] = []
        var lines: [LyricLine] = []
        for (position, segment) in prepared.segments.enumerated() {
            var entries: [(tick: UInt32, text: String)] = []
            for line in result.lines {
                if isType2, line.track != segment.index { continue }
                let bytes = Array(file.arena[line.slice])
                var text = EncodingDetector.decode(bytes, as: encoding)
                switch line.breakBefore {
                case .none:
                    break
                case .newLine:
                    text = "\n" + text
                case .newParagraph:
                    text = "\n\n" + text
                }
                entries.append((line.tick, text))
                lines.append(
                    LyricLine(
                        songSeconds: segment.startSeconds
                            + segment.tempoMap.tickToSongSeconds(line.tick),
                        text: text
                    ))
            }
            entries.sort { $0.tick < $1.tick }
            e13.append(entries)
            _ = position
        }
        lines.sort { $0.songSeconds < $1.songSeconds }
        return (e13, LyricsTimeline(lines: lines))
    }

    /// A3 snapshot: ActiveNoteTracker timelines + measure boundaries (+ song end fencepost).
    static func buildScore(prepared: PreparedSong) -> ScoreTimelineSnapshot {
        let segments = prepared.segments.map { segment in
            let total = segment.score.totalMeasures
            var measures: [MeasureBoundary] = []
            measures.reserveCapacity(total + 1)
            for m in 0..<total {
                var active = segment.tempoMap.sigSegments.first
                for sig in segment.tempoMap.sigSegments where sig.startMeasure <= m {
                    active = sig
                }
                let tick: UInt32
                if let sig = active {
                    let offset = Double(m - sig.startMeasure) * sig.ticksPerMeasure
                    tick = sig.startTick + UInt32(max(0, offset.rounded()))
                } else {
                    tick = 0
                }
                measures.append(
                    MeasureBoundary(
                        tick: tick,
                        seconds: segment.startSeconds
                            + segment.tempoMap.tickToSongSeconds(tick)
                    ))
            }
            measures.append(
                MeasureBoundary(
                    tick: segment.endTick,
                    seconds: segment.startSeconds + segment.tempoMap.durationSeconds
                ))
            return ScoreTimelineSnapshot.Segment(
                index: segment.index, timeline: segment.score, measures: measures,
                tempoSegments: segment.tempoMap.tempoSegments
            )
        }
        return ScoreTimelineSnapshot(segments: segments)
    }
}
