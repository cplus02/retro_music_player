// SPDX-License-Identifier: GPL-3.0-or-later
// load-time song assembly — segments, tempo, loop, score (ENGINE_SPEC
// §3.1 Type 2, §2.3 positions). MIDIPlayerEngine feeds this plus routing/tracker/compat
// state into the render loop and UI snapshots.

import MidiEngineCore

/// Type 2 subsequence selection (`load` option `sequenceMode`).
public enum SequenceMode: Sendable, Equatable {
    /// One file track as the whole song (Type 0/1: only index 0 is valid).
    case single(Int)
    /// Type 2: every track in file order; Type 0/1: identical to `.single(0)`.
    case concatenate
}

/// One prepared subsequence: merged events plus its independent timeline.
public struct PreparedSegment: Sendable, Equatable {
    /// File track index (Type 2) or 0.
    public var index: Int
    public var events: [MergedEvent]
    public var endTick: UInt32
    public var tempoMap: TempoMap
    public var loop: LoopRange
    public var loopDiagnostics: [Diagnostic]
    public var score: ScoreTimeline
    public var durationSeconds: Double
    /// Song offset of this segment's tick 0 (concatenate accumulation).
    public var startSeconds: Double

    public init(
        index: Int, events: [MergedEvent], endTick: UInt32, tempoMap: TempoMap,
        loop: LoopRange, loopDiagnostics: [Diagnostic], score: ScoreTimeline,
        durationSeconds: Double, startSeconds: Double
    ) {
        self.index = index
        self.events = events
        self.endTick = endTick
        self.tempoMap = tempoMap
        self.loop = loop
        self.loopDiagnostics = loopDiagnostics
        self.score = score
        self.durationSeconds = durationSeconds
        self.startSeconds = startSeconds
    }
}

public struct PreparedSong: Sendable, Equatable {
    public var segments: [PreparedSegment]
    public var mode: SequenceMode
    public var totalSeconds: Double

    public init(segments: [PreparedSegment], mode: SequenceMode, totalSeconds: Double) {
        self.segments = segments
        self.mode = mode
        self.totalSeconds = totalSeconds
    }

    /// First playback and an unmarked whole-song loop share the same lead-in.
    /// TrackMerger emits events in tick order; velocity-zero note-ons are offs.
    public static func trimmedStartSeconds(events: [MergedEvent], tempoMap: TempoMap) -> Double {
        guard let first = events.first(where: { $0.event.kind == .noteOn && $0.event.data2 > 0 })
        else { return 0 }
        return max(0, tempoMap.tickToSongSeconds(first.event.tick) - 0.1)
    }

    /// Assembles the song for one sequence selection. Each segment gets an
    /// independent merge, tempo map, loop range, and score timeline.
    public static func build(
        file: ParsedMIDIFile,
        mode: SequenceMode,
        routing: PortRouting,
        standards: [MIDIStandard],
        trimLeadingSilence: Bool = false,
        budget: inout MemoryBudget
    ) throws -> PreparedSong {
        let merger = TrackMerger()
        let groups: [(index: Int, tracks: [ParsedMIDIFile.Track])]
        switch (file.format, mode) {
        case (.type2, .single(let index)):
            guard index >= 0, index < file.tracks.count else {
                throw EngineError.invalidSequenceIndex(index)
            }
            groups = [(index, [file.tracks[index]])]
        case (.type2, .concatenate):
            groups = file.tracks.enumerated().map { ($0.offset, [$0.element]) }
        case (_, .single(let index)):
            guard index == 0 else {
                throw EngineError.invalidSequenceIndex(index)
            }
            groups = [(0, file.tracks)]
        case (_, .concatenate):
            groups = [(0, file.tracks)]
        }
        var segments: [PreparedSegment] = []
        var offset = 0.0
        for group in groups {
            let merged = try merger.merge(tracks: group.tracks, arena: file.arena, budget: &budget)
            let endTick = group.tracks.map { $0.endTick }.max() ?? 0
            let tempoMap = TempoMap(
                events: merged, division: file.timeDivision, endTick: endTick
            )
            // Resolve before keyframe construction so controller/program chase
            // includes the skipped setup. Never override authored markers or CC111.
            let lead = trimLeadingSilence && segments.isEmpty
                ? trimmedStartSeconds(events: merged, tempoMap: tempoMap) : 0
            let (loop, loopDiagnostics) = LoopDetector.detect(
                events: merged, arena: file.arena, eotTick: endTick,
                fallbackStartTick: tempoMap.songSecondsToTick(lead)
            )
            let score = ScoreTimelineBuilder.build(
                events: merged, tempoMap: tempoMap, routing: routing,
                standards: standards, arena: file.arena, endTick: endTick
            )
            let duration = tempoMap.durationSeconds
            segments.append(
                PreparedSegment(
                    index: group.index, events: merged, endTick: endTick, tempoMap: tempoMap,
                    loop: loop, loopDiagnostics: loopDiagnostics, score: score,
                    durationSeconds: duration, startSeconds: offset
                ))
            offset += duration
        }
        return PreparedSong(segments: segments, mode: mode, totalSeconds: offset)
    }

    /// Song position for 1.0x seconds (clamped to the song; exactly on a
    /// segment boundary selects the latter segment).
    public func positionForSongSeconds(_ seconds: Double) -> SongPosition {
        // Degenerate empty song (e.g. a zero-track Type 2 file under
        // .concatenate): degrade to the zero position instead of trapping.
        guard !segments.isEmpty else {
            return SongPosition(segment: 0, tick: 0, songSeconds: 0)
        }
        let clamped = min(max(seconds, 0), totalSeconds)
        var selected = 0
        for (position, segment) in segments.enumerated() {
            if segment.startSeconds <= clamped {
                selected = position
            } else {
                break
            }
        }
        let segment = segments[selected]
        let tick = segment.tempoMap.songSecondsToTick(clamped - segment.startSeconds)
        return SongPosition(
            segment: segment.index, tick: Int64(tick), songSeconds: clamped
        )
    }

    /// 1.0x seconds for a (segment file index, tick). The segment must exist
    /// (MIDIPlayerEngine validates seeks to `invalidSequenceIndex` first).
    public func songSeconds(segment: Int, tick: UInt32) -> Double {
        guard let found = segments.first(where: { $0.index == segment }) else {
            preconditionFailure("unknown segment \(segment)")
        }
        return found.startSeconds + found.tempoMap.tickToSongSeconds(tick)
    }
}
