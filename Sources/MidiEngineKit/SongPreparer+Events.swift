// SPDX-License-Identifier: GPL-3.0-or-later
// Pure event/loop builders extracted from SongPreparer (P1-3): loop-start applications and scheduled streams. No backend policy; signatures and semantics unchanged.

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer

extension SongPreparer {
    /// Loop-start applications + pacing flags, one entry per segment position
    /// (keyframes carry their segment's base engines; shared by load,
    /// setBackend, and setStandardOverride so folds always chase with
    /// current state).
    static func buildLoopData(
        prepared: PreparedSong, keyframes: [[KeyframeIndex]], baseEngines: [[CompatEngine]],
        backends: [any AudioSynthBackend], isMT32: Bool, arena: PayloadArena
    ) -> (applies: [[LoopApply]], needsPacing: [Bool]) {
        var loopApplies: [[LoopApply]] = []
        var loopNeedsPacing: [Bool] = []
        for (position, segment) in prepared.segments.enumerated() {
            var perEngine: [LoopApply] = []
            for backendIndex in backends.indices {
                if segment.loop.enabled,
                    let startState = keyframes[position][backendIndex].loopStartState
                {
                    let backend = backends[backendIndex]
                    if backend.capabilities.contains(.firmwareSysEx) {
                        let restore = firmwareLoopRestore(
                            start: startState, index: keyframes[position][backendIndex],
                            base: baseEngines[position][backendIndex], events: segment.events,
                            loop: segment.loop, arena: arena,
                            setup: position == 0 ? Emu88Backend.setupOffsets(prepared) : [])
                        perEngine.append(LoopApply(
                            events: [], calls: [], restorePorts: startState.ports,
                            firmwareRestore: restore.events, firmwareReset: restore.reset))
                        continue
                    }
                    let applied = StateChaser.applyEvents(
                        target: startState,
                        caps: [BackendCapabilities](
                            repeating: backend.capabilities,
                            count: startState.ports.count
                        ),
                        defaultSelection: { port, isDrum in
                            baseEngines[position][backendIndex].defaultCatalogSelection(
                                port: UInt8(port), isDrum: isDrum)
                        }
                    )
                    var foldWrites: [MT32TargetWrite] = []
                    var foldChase: [MT32ChaseShort] = []
                    var foldEvents = applied.events
                    var foldCalls = applied.calls
                    if !keyframes[position][backendIndex].mtsInLoopBody {
                        // Loop 內沒有 MTS：折回前後調律表相同，略過（寫表會配置記憶體）。
                        foldCalls.removeAll {
                            if case .setTuningTable = $0 { return true }
                            return false
                        }
                    }
                    var cleanPlan: (needsPreload: Bool, events: [CompatEvent])? = nil
                    if isMT32 {
                        cleanPlan = MT32ROMCoordinator.mt32CleanFoldPlan(
                            entry: keyframes[position][backendIndex].loopEntryState,
                            end: keyframes[position][backendIndex].loopEndState,
                            segment: segment, segmentPosition: position,
                            pacingLog: keyframes[position][backendIndex].pacingLog
                        )
                        // Setup union (folds reset toward loop-start: without
                        // setup the device would lose its timbres for good).
                        let foldSetup = MT32ROMCoordinator.mt32SetupWrites(
                            keyframes: keyframes[position],
                            segments: prepared.segments, segmentIndex: position,
                            backendCount: backends.count
                        )
                        foldWrites = MT32ROMCoordinator.restoreWrites(
                            setup: foldSetup[backendIndex], target: startState)
                        let split = MT32ROMCoordinator.splitMT32Chase(
                            applied.events,
                            explicitLevels: MT32ROMCoordinator.explicitMT32LevelControllers(
                                events: segment.events, beforeTick: segment.loop.startTick
                            )
                        )
                        foldEvents = split.immediate
                        foldChase = split.chase
                    }
                    perEngine.append(
                        LoopApply(
                            events: foldEvents, calls: foldCalls,
                            pacingRestore: isMT32
                                ? PacingRestorePlan(
                                    writes: foldWrites, chaseShorts: foldChase,
                                    isCleanFold: cleanPlan != nil,
                                    cleanNeedsPreload: cleanPlan?.needsPreload ?? false,
                                    cleanEvents: cleanPlan?.events ?? [])
                                : nil, restorePorts: startState.ports))
                } else {
                    perEngine.append(LoopApply(events: [], calls: []))
                }
            }
            loopApplies.append(perEngine)
            let carriesDT1 = keyframes[position].contains { !$0.pacingLog.isEmpty }
            loopNeedsPacing.append(segment.loop.enabled && isMT32 && carriesDT1)
        }
        return (loopApplies, loopNeedsPacing)
    }

    /// Scheduled streams: merged events → CompatInputs, with per-source-port
    /// synthetic reset inputs prepended unless the file sets up within 480
    /// ticks (establishes FluidSynthBackend drums + defaults; cleans reused backends),
    /// except MT32 dests (fresh backends + load-setup: resets redundant).
    /// Internal (not fileprivate) for the @testable rewrite unit test.
    static func buildStreams(
        prepared: PreparedSong, routing: PortRouting, arena: inout PayloadArena,
        budget: inout MemoryBudget, backendIDs: [BackendID] = [],
        segmentStandards: [[DestPortStandard]] = []
    ) throws -> [[ScheduledEvent]] {
        var scratch = PayloadArena()
        let dummyHandle = SysExHandle(slice: scratch.append([0xF0, 0xF7] as [UInt8]))
        let decoder = SysExDecoder()
        let setup = Emu88Backend.setupOffsets(prepared)
        return try prepared.segments.enumerated().map { position, segment in
            // Synthetic resets use the SEGMENT's own initial standards;
            // callers without per-segment tables get the shared mapping.
            let initials =
                position < segmentStandards.count
                ? segmentStandards[position] : routing.initialStandards
            var maxPort = 0
            var hasSetup = Set<UInt8>()
            for merged in segment.events {
                let event = merged.event
                maxPort = max(maxPort, Int(event.port))
                guard event.tick < 480, event.kind == .sysEx,
                    let slice = event.payloadSlice
                else { continue }
                for decoded in decoder.decode(arena[slice]).events {
                    if case .reset = decoded {
                        hasSetup.insert(event.port)
                    }
                }
            }
            var stream: [ScheduledEvent] = []
            stream.reserveCapacity(segment.events.count + maxPort + 1)
            // Synthetic resets (tick 0, source-port keyed; SequencerEngine routes live).
            // Standard per port: the routing's initial standard for the dest
            // this source maps to (folded ports inherit port 0's — matches SequencerEngine).
            for sourcePort in 0...maxPort {
                let port = UInt8(sourcePort)
                guard !hasSetup.contains(port) else { continue }
                guard
                    let dest = routing[port, 0],
                    let entry = initials.first(where: {
                        $0.backend == dest.backend && $0.port == dest.port
                    })
                else { continue }
                // MT32 dests skip the synthetic reset: their backends are
                // never reused (fresh per load) and load-setup already put
                // known state on the device — a reset here would wipe it
                // and burn ~0.9 s of wire on 65 restore messages.
                if Int(dest.backend) < backendIDs.count,
                    backendIDs[Int(dest.backend)] == .mt32
                {
                    continue
                }
                let marker: ResetMarker =
                    switch entry.standard {
                    case .gm1: .gm1
                    case .gm2: .gm2
                    case .gs: .gs
                    case .xg: .xg
                    case .mt32: .mt32
                    }
                stream.append(
                    ScheduledEvent(
                        tick: 0,
                        input: .sysEx(
                            port: port, decoded: .reset(marker), handle: dummyHandle
                        ), syntheticReset: true
                    ))
            }
            // First-note tick for the segment-0 setup mark (same scan shape
            // as mt32SetupWrites: merged streams are tick-ascending).
            var firstNoteTick = UInt32.max
            if position == 0 {
                for merged in segment.events where merged.event.kind == .noteOn {
                    firstNoteTick = merged.event.tick
                    break
                }
            }
            for merged in segment.events {
                let event = merged.event
                // K2TEST10_10 setup mark (segment 0 only): tick-0 non-display
                // MT-32 DT1s ride the silent drive at load, so the live
                // stream must not repeat them (re-send would clobber the
                // just-applied programs). Later segments re-chase live.
                let isSetupDT1: Bool = {
                    guard position == 0, event.tick <= firstNoteTick,
                        event.kind == .sysEx, let slice = event.payloadSlice
                    else { return false }
                    return MT32ROMCoordinator.isPreloadedSetupDT1(arena[slice])
                }()
                switch event.kind {
                case .noteOn, .noteOff, .polyPressure, .controlChange,
                    .programChange, .channelPressure, .pitchBend:
                    stream.append(
                        ScheduledEvent(tick: event.tick, input: .voice(event)))
                case .sysEx:
                    guard let slice = event.payloadSlice else { continue }
                    let handle = SysExHandle(slice: slice)
                    let packet = position == 0 && setup.contains(slice.offset) ? nil : handle
                    // Preserve XG effect edits for FluidSynth, including a backend switch.
                    // Only the fallback advertises xgSystemEffects; MU reads the original song.
                    let isXG = ResetMarker.isXGSysEx(arena[slice])
                    let decoded = decoder.decode(arena[slice]).events.filter { item in
                        switch item {
                        case .reset, .hardwareDisplay, .xgPartMode, .xgEffect, .xgPartEffect: return true
                        default: return !isXG
                        }
                    }
                    let driverDT1 = arena[slice].count >= 11 && ResetMarker.isGSSysEx(arena[slice])
                        && ResetMarker.classify(arena[slice]) == nil
                    if decoded.isEmpty {
                        stream.append(
                            ScheduledEvent(
                                tick: event.tick,
                                input: .sysExRaw(port: event.port, handle: handle),
                                isPreloadedSetupSysEx: isSetupDT1, firmwarePacket: packet,
                                originalDriverDT1: driverDT1
                            ))
                    } else {
                        for (index, item) in decoded.enumerated() {
                            // MTS Device ID 正規化：解碼器已把 ID 改寫為 All Call 落在 item 資料；
                            // 播放串流必須用改寫後的 handle，否則後端收到原始 ID（FluidSynth 只認 All Call）。
                            // 已是 0x7F 者沿用原 handle（arena 不增生）。
                            var itemHandle = handle
                            if case .mtsPassthrough(let data) = item,
                                data.count >= 3, data[2] == 0x7F,
                                arena[slice].count >= 3,
                                arena[slice][arena[slice].startIndex + 2] != 0x7F
                            {
                                try budget.reserve(data.count, context: "mts device rewrite")
                                itemHandle = SysExHandle(slice: arena.append(data))
                            }
                            stream.append(
                                ScheduledEvent(
                                    tick: event.tick,
                                    input: .sysEx(
                                        port: event.port, decoded: item, handle: itemHandle
                                    ),
                                    isPreloadedSetupSysEx: isSetupDT1, firmwarePacket: index == 0 ? packet : nil,
                                    originalDriverDT1: index == 0 && driverDT1
                                ))
                        }
                    }
                case .escape, .meta:
                    break  // lyrics/markers extracted separately; escapes are inert
                }
            }
            return stream
        }
    }
}
