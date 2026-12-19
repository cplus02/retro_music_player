// SPDX-License-Identifier: GPL-3.0-or-later
// seek keyframes — 10 s cadence, change-gated, budget-sparsified.

import MidiCompat
import MidiEngineCore

/// Full compat port states at a keyframe tick.
public struct SongControlSnapshot: Sendable, Equatable {
    public var ports: [PortState]

    public init(ports: [PortState]) {
        self.ports = ports
    }
}

public struct Keyframe: Sendable, Equatable {
    public var tick: UInt32
    public var songSeconds: Double
    /// First event index past this keyframe's tick (replay resumes here).
    public var nextEventIndex: Int
    public var snapshot: SongControlSnapshot

    public init(
        tick: UInt32, songSeconds: Double, nextEventIndex: Int, snapshot: SongControlSnapshot
    ) {
        self.tick = tick
        self.songSeconds = songSeconds
        self.nextEventIndex = nextEventIndex
        self.snapshot = snapshot
    }
}

/// Per-segment seek index: snapshots at ≥10 s (1.0x) state-change points plus
/// the precomputed loop-start chase target. Under budget pressure the cadence
/// doubles instead of failing ( falling back to replay-from-start); the loop
/// target is mandatory and throws `limitExceeded` when it cannot fit.
public struct KeyframeIndex: Sendable, Equatable {
    /// One pacing-log write with its tick (tick-ascending in `pacingLog`).
    /// Device byte retained: channel-specific writes (device < 0x10) replay
    /// raw with original devices, so the log must not drop it.
    public struct PacingLogEntry: Sendable, Equatable {
        public var tick: UInt32
        public var device: UInt8
        public var address: UInt32
        public var data: [UInt8]

        public init(tick: UInt32, device: UInt8, address: UInt32, data: [UInt8]) {
            self.tick = tick
            self.device = device
            self.address = address
            self.data = data
        }
    }

    public var keyframes: [Keyframe]
    public var loopStartState: ChaseTargetState?
    /// State at the loop-end instant (events with tick < endTick applied).
    /// Optional: nil when the loop cannot fold or the budget had no room;
    /// consumers must then treat the fold as "unknown" (full chase).
    public var loopEndState: ChaseTargetState?
    /// State right AFTER the loop-start tick's own events (tick <= startTick).
    /// Those events replay on every pass, so this is the state a fold must
    /// leave behind for the replay to reproduce pass 1 exactly. Computed
    /// together with `loopEndState` (both or neither).
    public var loopEntryState: ChaseTargetState?
    /// Segment-global pacing-write log, tick-ascending (the pacing backend
    /// folds it into its shadow image and diffs at seek/foldback; targets
    /// slice tick < T).
    public var pacingLog: [PacingLogEntry]
    /// Loop 範圍 [start, end) 內有會改調律表的 MTS。false 時 Fold 前後調律表相同，
    /// 不必每圈重寫（寫表在 FluidSynth 會配置記憶體）。
    public var mtsInLoopBody: Bool

    public init(
        keyframes: [Keyframe], loopStartState: ChaseTargetState?,
        pacingLog: [PacingLogEntry] = [], loopEndState: ChaseTargetState? = nil,
        loopEntryState: ChaseTargetState? = nil, mtsInLoopBody: Bool = false
    ) {
        self.mtsInLoopBody = mtsInLoopBody
        self.keyframes = keyframes
        self.loopStartState = loopStartState
        self.loopEndState = loopEndState
        self.loopEntryState = loopEntryState
        self.pacingLog = pacingLog
    }

    public static func build(
        events: [MergedEvent],
        tempoMap: TempoMap,
        routing: PortRouting,
        arena: PayloadArena,
        baseEngine: CompatEngine,
        loop: LoopRange,
        budget: inout MemoryBudget,
        minIntervalSeconds: Double = 10.0
    ) throws -> KeyframeIndex {
        let portCount = baseEngine.portCount
        let snapshotBytes = portCount * (16 * MemoryLayout<ChannelState>.stride + 1024) + 1024
        // Scratch-engine copy peak (control-side transient, charged once).
        try budget.reserve(snapshotBytes, context: "KeyframeIndex.build scratch engine")
        var scratch = baseEngine
        var output = CompatOutput()
        var scratchArena = PayloadArena()
        let dummySlice = scratchArena.append([0xF0, 0xF7] as [UInt8])
        let dummyHandle = SysExHandle(slice: dummySlice)
        var keyframes: [Keyframe] = []
        var lastSnapshotSeconds = -Double.infinity
        var lastSnapshotPorts: [PortState]? = nil
        var interval = minIntervalSeconds
        var pacingLog: [KeyframeIndex.PacingLogEntry] = []
        var index = 0
        while index < events.count {
            let tick = events[index].event.tick
            var end = index
            while end < events.count, events[end].event.tick == tick {
                StateChaser.feed(
                    events[end], routing: routing, arena: arena, engine: &scratch,
                    dummyHandle: dummyHandle, output: &output
                )
                try StateChaser.collectPacingWrite(
                    events[end], arena: arena, into: &pacingLog, chargedTo: &budget
                )
                end += 1
            }
            let seconds = tempoMap.tickToSongSeconds(tick)
            if seconds - lastSnapshotSeconds >= interval {
                var ports: [PortState] = []
                ports.reserveCapacity(portCount)
                for port in 0..<portCount {
                    ports.append(scratch.portState(port: UInt8(port))!)
                }
                if lastSnapshotPorts == nil || ports != lastSnapshotPorts! {
                    do {
                        try budget.reserve(snapshotBytes, context: "KeyframeIndex.snapshot")
                        keyframes.append(
                            Keyframe(
                                tick: tick, songSeconds: seconds, nextEventIndex: end,
                                snapshot: SongControlSnapshot(ports: ports)
                            ))
                        lastSnapshotSeconds = seconds
                        lastSnapshotPorts = ports
                    } catch {
                        // Budget exhausted: double the cadence and abandon this
                        // tick's snapshot. Fall through to `index = end` — the
                        // tick's events must never be re-fed (pacing log would
                        // duplicate, and first-snapshot failure would spin).
                        interval *= 2
                    }
                }
            }
            index = end
        }
        // Precomputed loop-start target (mandatory when the loop can fold).
        var loopStartState: ChaseTargetState? = nil
        if loop.enabled {
            let partial = KeyframeIndex(
                keyframes: keyframes, loopStartState: nil, pacingLog: pacingLog)
            let target = StateChaser.computeTargetState(
                atTick: loop.startTick, events: events, keyframes: partial,
                routing: routing, arena: arena, baseEngine: baseEngine
            )
            let writesBytes =
                target.pacingWrites.reduce(0) { $0 + $1.data.count + 9 }
                + target.mtsTables.count * (128 * MemoryLayout<Double>.stride + 16)
            try budget.reserve(
                snapshotBytes + writesBytes, context: "KeyframeIndex.loopStartState"
            )
            loopStartState = target
        }
        // Loop-entry/loop-end states (optional: let folds prove
        // "end == entry" at load time). A failed reservation leaves both nil
        // (= unknown, full chase).
        var loopEndState: ChaseTargetState? = nil
        var loopEntryState: ChaseTargetState? = nil
        if loop.enabled, loopStartState != nil, loop.startTick < loop.endTick {
            let partial = KeyframeIndex(
                keyframes: keyframes, loopStartState: nil, pacingLog: pacingLog)
            let endTarget = StateChaser.computeTargetState(
                atTick: loop.endTick, events: events, keyframes: partial,
                routing: routing, arena: arena, baseEngine: baseEngine
            )
            let entryTarget = StateChaser.computeTargetState(
                atTick: loop.startTick + 1, events: events, keyframes: partial,
                routing: routing, arena: arena, baseEngine: baseEngine
            )
            if (try? budget.reserve(snapshotBytes * 2, context: "KeyframeIndex.loopEnd")) != nil {
                loopEndState = endTarget
                loopEntryState = entryTarget
            }
        }
        return KeyframeIndex(
            keyframes: keyframes, loopStartState: loopStartState, pacingLog: pacingLog,
            loopEndState: loopEndState, loopEntryState: loopEntryState,
            mtsInLoopBody: loop.enabled
                && MTSTuningFold.hasApplied(
                    events: events, arena: arena, from: loop.startTick, to: loop.endTick)
        )
    }

    /// Last keyframe whose cursor has not passed T's first event (binary
    /// search over ascending `nextEventIndex`), or nil for replay-from-start.
    public func keyframeFor(tick target: UInt32, eventCount: Int, tickAt: (Int) -> UInt32)
        -> Keyframe?
    {
        // Lower bound: first event index with tick >= target.
        var lo = 0
        var hi = eventCount
        while lo < hi {
            let mid = (lo + hi) / 2
            if tickAt(mid) < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let firstAtOrAfter = lo
        var best: Keyframe? = nil
        lo = 0
        hi = keyframes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if keyframes[mid].nextEventIndex <= firstAtOrAfter {
                best = keyframes[mid]
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return best
    }
}
