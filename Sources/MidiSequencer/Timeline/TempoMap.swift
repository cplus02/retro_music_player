// SPDX-License-Identifier: GPL-3.0-or-later
// E11: double-precision tick<->seconds + measure map (ENGINE_SPEC §6.1).

import MidiEngineCore
import Synchronization

// Published at song preparation. A seek selects another snapshot, never
// mutates a clock shared with a concurrent offline render.
private final class EffectClock: Sendable, Equatable {
    let micros: Atomic<UInt32>
    init(_ value: UInt32) { micros = Atomic(value) }
    static func == (lhs: EffectClock, rhs: EffectClock) -> Bool {
        lhs.micros.load(ordering: .relaxed) == rhs.micros.load(ordering: .relaxed)
    }
}

/// Tempo + meter map for one segment (Type 2 segments each get their own).
/// PPQ default 120 BPM; SMPTE ignores FF51 (`-29` = 30000/1001 fps exactly,
/// FF54 never offsets). All queries O(log N).
public struct TempoMap: Sendable, Equatable {
    public struct TempoSegment: Sendable, Equatable {
        public var startTick: UInt32
        private var clock: EffectClock
        public var microsPerQuarter: UInt32 {
            get { clock.micros.load(ordering: .relaxed) }
            set { clock = EffectClock(newValue) }
        }
        public var startSeconds: Double

        public init(startTick: UInt32, microsPerQuarter: UInt32, startSeconds: Double) {
            self.startTick = startTick
            clock = EffectClock(microsPerQuarter)
            self.startSeconds = startSeconds
        }
    }

    public struct SigSegment: Sendable, Equatable {
        public var startTick: UInt32
        /// 0-based measure number starting here (UI displays +1).
        public var startMeasure: Int
        public var ticksPerMeasure: Double
        public var ticksPerBeat: Double
        public var numerator: Int
        public var denominator: Int

        public init(
            startTick: UInt32, startMeasure: Int, ticksPerMeasure: Double,
            ticksPerBeat: Double, numerator: Int, denominator: Int
        ) {
            self.startTick = startTick
            self.startMeasure = startMeasure
            self.ticksPerMeasure = ticksPerMeasure
            self.ticksPerBeat = ticksPerBeat
            self.numerator = numerator
            self.denominator = denominator
        }
    }

    public var division: TimeDivision
    public var endTick: UInt32
    public var tempoSegments: [TempoSegment]
    public var sigSegments: [SigSegment]

    public init(events: [MergedEvent], division: TimeDivision, endTick: UInt32) {
        self.division = division
        self.endTick = endTick
        // Tempo (PPQ scans FF51; SMPTE ignores it entirely).
        var tempos = [TempoSegment(startTick: 0, microsPerQuarter: 500_000, startSeconds: 0)]
        if case .ppq(let ppqValue) = division {
            let ppq = Double(ppqValue)
            for merged in events {
                let event = merged.event
                guard event.kind == .meta, event.data1 == 0x51,
                    case .inlineValue(let value, _) = event.payload
                else { continue }
                let mpq = max(1, value)
                if tempos.last!.startTick == event.tick {
                    tempos[tempos.count - 1].microsPerQuarter = mpq
                } else {
                    let start = Self.seconds(
                        atTick: event.tick, segments: tempos, ppq: ppq)
                    tempos.append(
                        TempoSegment(
                            startTick: event.tick, microsPerQuarter: mpq, startSeconds: start
                        ))
                }
            }
        }
        tempoSegments = tempos
        // Meter (default 4/4 from tick 0; mid-measure changes start a new
        // measure number at their tick, leaving a short partial bar behind).
        sigSegments = [Self.defaultSig(division: division)]
        for merged in events {
            let event = merged.event
            guard event.kind == .meta, event.data1 == 0x58,
                case .inlineValue(let value, _) = event.payload
            else { continue }
            let numerator = max(1, Int((value >> 24) & 0xFF))
            let power = Int((value >> 16) & 0xFF)
            let denominator = power <= 5 ? 1 << power : 4
            let (ticksPerMeasure, ticksPerBeat) = Self.measureTicks(
                division: division, numerator: numerator, denominator: denominator
            )
            if sigSegments.last!.startTick == event.tick {
                sigSegments[sigSegments.count - 1] = SigSegment(
                    startTick: event.tick, startMeasure: sigSegments.last!.startMeasure,
                    ticksPerMeasure: ticksPerMeasure, ticksPerBeat: ticksPerBeat,
                    numerator: numerator, denominator: denominator
                )
            } else {
                let (measure, beat) = Self.measureAndBeat(atTick: event.tick, segments: sigSegments)
                sigSegments.append(
                    SigSegment(
                        startTick: event.tick, startMeasure: beat > 0 ? measure + 1 : measure,
                        ticksPerMeasure: ticksPerMeasure, ticksPerBeat: ticksPerBeat,
                        numerator: numerator, denominator: denominator
                    ))
            }
        }
    }

    /// Song seconds (1.0x) at a tick; extrapolates past the end.
    public func tickToSongSeconds(_ tick: UInt32) -> Double {
        switch division {
        case .ppq(let ppqValue):
            let ppq = Double(ppqValue)
            let seg = tempoSegments[Self.lastIndex(tempoSegments, startTick: tick)]
            return seg.startSeconds + Double(tick - seg.startTick) * Double(seg.microsPerQuarter)
                / (ppq * 1_000_000)
        case .smpte(let fps, let tpf):
            return Double(tick) / (Self.fps(fps) * Double(tpf))
        }
    }

    /// Greatest tick at or before these seconds (floor: never skips an event
    /// at exactly this time). Total (clamps negatives, extrapolates past end).
    public func songSecondsToTick(_ seconds: Double) -> UInt32 {
        if seconds <= 0 { return 0 }
        switch division {
        case .ppq(let ppqValue):
            let ppq = Double(ppqValue)
            let seg = tempoSegments[Self.lastIndexBySeconds(tempoSegments, seconds: seconds)]
            let dtick =
                (seconds - seg.startSeconds) * ppq * 1_000_000 / Double(seg.microsPerQuarter)
            let tick = Int64(seg.startTick) + Int64(dtick.rounded(.down))
            return UInt32(max(0, min(Int64(UInt32.max), tick)))
        case .smpte(let fps, let tpf):
            let tick = (seconds * Self.fps(fps) * Double(tpf)).rounded(.down)
            return UInt32(max(0, min(Double(UInt32.max), tick)))
        }
    }

    /// 0-based measure + 0-based fractional beat at a tick.
    public func measureAndBeat(atTick tick: UInt32) -> (measure: Int, beat: Double) {
        Self.measureAndBeat(atTick: tick, segments: sigSegments)
    }

    /// Time signature in force at a tick (for the player readout).
    public func timeSignature(atTick tick: UInt32) -> (numerator: Int, denominator: Int) {
        let seg = sigSegments[Self.lastSigIndex(sigSegments, tick: tick)]
        return (seg.numerator, seg.denominator)
    }

    public var durationSeconds: Double { tickToSongSeconds(endTick) }

    // MARK: - Internals

    private static func fps(_ rate: SMPTEFrameRate) -> Double {
        switch rate {
        case .fps24: 24
        case .fps25: 25
        case .fps29: 30000.0 / 1001.0
        case .fps30: 30
        }
    }

    private static func defaultSig(division: TimeDivision) -> SigSegment {
        let (measure, beat) = measureTicks(division: division, numerator: 4, denominator: 4)
        return SigSegment(
            startTick: 0, startMeasure: 0, ticksPerMeasure: measure, ticksPerBeat: beat,
            numerator: 4, denominator: 4
        )
    }

    /// Ticks per measure/beat. SMPTE has no musical grid: one beat = one
    /// second, measures = numerator seconds (denominator ignored).
    private static func measureTicks(
        division: TimeDivision, numerator: Int, denominator: Int
    ) -> (measure: Double, beat: Double) {
        switch division {
        case .ppq(let ppqValue):
            let beat = Double(ppqValue) * 4 / Double(denominator)
            return (beat * Double(numerator), beat)
        case .smpte(let fps, let tpf):
            let beat = Self.fps(fps) * Double(tpf)
            return (beat * Double(numerator), beat)
        }
    }

    private static func seconds(atTick tick: UInt32, segments: [TempoSegment], ppq: Double)
        -> Double
    {
        let seg = segments[lastIndex(segments, startTick: tick)]
        return seg.startSeconds + Double(tick - seg.startTick) * Double(seg.microsPerQuarter)
            / (ppq * 1_000_000)
    }

    private static func measureAndBeat(atTick tick: UInt32, segments: [SigSegment])
        -> (measure: Int, beat: Double)
    {
        let seg = segments[lastSigIndex(segments, tick: tick)]
        let rel = Double(tick - seg.startTick)
        let measure = seg.startMeasure + Int(rel / seg.ticksPerMeasure)
        let beat = rel.truncatingRemainder(dividingBy: seg.ticksPerMeasure) / seg.ticksPerBeat
        return (measure, beat)
    }

    /// Index of the last segment with startTick <= tick (segments non-empty,
    /// tick-ascending, first starts at 0).
    private static func lastIndex(_ segments: [TempoSegment], startTick tick: UInt32) -> Int {
        var lo = 0
        var hi = segments.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if segments[mid].startTick <= tick {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    func effectTiming(at seconds: Double, scale: Double) -> (beat: Float, next: Double?) {
        guard case .ppq = division, !tempoSegments.isEmpty else { return (0.5, nil) }
        let i = Self.lastIndexBySeconds(tempoSegments, seconds: seconds)
        let micros = tempoSegments[i].microsPerQuarter
        let next = i + 1 < tempoSegments.count ? tempoSegments[i + 1].startSeconds : nil
        return (Float(Double(micros) / 1_000_000 / scale), next)
    }

    private static func lastIndexBySeconds(_ segments: [TempoSegment], seconds: Double) -> Int {
        var lo = 0
        var hi = segments.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if segments[mid].startSeconds <= seconds {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    private static func lastSigIndex(_ segments: [SigSegment], tick: UInt32) -> Int {
        var lo = 0
        var hi = segments.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if segments[mid].startTick <= tick {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }
}
