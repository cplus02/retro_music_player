// SPDX-License-Identifier: GPL-3.0-or-later
// E25: Phase 1 acceptance freeze — ENGINE_SPEC §9.2 item-by-item audit.
// Every bullet below names its covering test (file + name); bullets with no
// prior end-to-end coverage get a lean test in this file (marked NEW).
// Deliberately non-covered items live in HANDOFF.md Backlog, not here.
//
// §9.2 MAP (situation at freeze; all green):
// - RecordingBackend infra ............. MidiCompat/Testing/RecordingBackend.swift (used by all engine tests)
// - Tolerance audio regression ......... AudioRegressionTests (6 scenarios; RMS/peak/centroid, never bit-exact)
// - Parser fuzzing ..................... ParserFuzzTests.parserFuzz
// - Malformed files .................... SMFParserTests (truncation/CRLF/EOT/VLQ/running-status/SysEx/SMPTE/limits)
// - GS multi-drum / XG banks / fallback  AudioRegressionTests.singleNoteAndMultiDrum_classicGS + PresetResolverTests (SC-88 chain)
// - No CC0/CC32 resend ................. CompatEngineTests.catalogNoDoubleSend
// - GS+XG dual-reset conflict .......... PreScannerTests.lastResetWinsAndConflict (.standardConflict)
// - MV fade / RPN bend ................. CompatEngineTests.masterVolumeAndTuning + .rpnPitchBendRange + AudioRegressionTests.masterVolumeFadeSmooth
// - LCD decode ......................... SysExAndLCDTests (MT-32/SC-88/MU100 text + bitmaps)
// - Encodings + Big5 counterexample .... EncodingDetectorTests (UTF-8/Big5/SJIS/GBK/EUC-KR, big5OverlapCounterexample)
// - Head off-first / zero-length ....... MergeAndRoutingTests.crossTrackOffBeforeOn + .zeroLengthSameTrackKept
// - Same-key counts / FIFO17 / budget .. MergeAndRoutingTests.tracker* (17-ref, sustain/epochs, limitExceeded, reserve-before-merge)
// - Fold / drop / secondary ............ MergeAndRoutingTests.routing* (+ R3 setBackendReroutesForNewCapacity)
// - Seek ChannelState .................. ChaseStateTests (keyframe cadence/budget, chase==live catalog+native, apply catalog+native)
// - Seek never retriggers .............. CONSTRUCTION: StateChaser.feed ignores .noteOn/.noteOff (chase == controllers only)
// - MT-32 seek pacing .................. MT32EngineTests (readySeekStaysReady, playingSeek*, seekToZeroUnionsSetupSilently)
// - CC111 fold ......................... TimelineAndLoopTests.loopPairLevels (CC111 case)
// - Limiter ceiling .................... SoftLimiterTests.limiterCeilingHoldsOnExtremes (|sample| <= 1.0)
// - Port-1 GS inheritance + CC0 ........ PreScannerTests.port1InheritsGS
// - MTS 0x10 -> 0x7F ................... FacadeStateMachineTests.mtsDeviceRewriteLandsInStream + FluidSynthBackendTests MTS audio trio
// - No raw GS/XG to Fluid .............. NEW rawSysExGatedByCapability (Fluid lacks .rawSysEx -> gate drops)
// - Pause tail keeps ringing ........... SoftLimiterTests.pauseFreezesTapButKeepsRendering + NEW pauseReleasesNotesWithoutSoundOff (§7.4 mechanism)
// - Handoff backend silence ............ SoftLimiterTests.releaseBackendFadesAndHandsOff (frozen renderCount + silence)
// - Fold reverb continuity ............. CONSTRUCTION: no fold path resets PortEffectsUnit (sends only; state persists in backend)
// - MT-32 chase reset resend ........... MT32BackendTests.diffResetChaseBlockSizeParity (Reset -> DT1 -> chase, exact frames)
// - RT/offline pacing parity ........... MT32BackendTests.pacingIdenticalAcrossBlockSizes + MT32EngineTests live + export flows
// - Same-tick (A,1),(B,2) order ........ MergeAndRoutingTests.bankPCPairsNeverSplit (merge) + NEW sameTickBankPCPairsSelectInOrder (selects)
// - Native double-PC ................... NEW sameTickBankPCPairsSelectInOrder (native half: PC,PC -> two programChange in order)
// - Catalog sourced selects ............ CompatEngineTests.catalogNoDoubleSend + NEW sameTick test (two sourced selects)
// - Chase restores A + staged B ........ ChaseStateTests.applyNativeActiveThenPending + CompatEngineTests.nativeActivePendingSplit
// - Dual-port reset isolation .......... NEW dualPortResetDoesNotCutOtherPort (port-1 GS reset; port-0 long note intact)
// - Fold shares dest state ............. MergeAndRoutingTests.routingFold (+ Backlog B1: joint-mute futures)
// - Type 2 segments/bounds ............. TimelineAndLoopTests.type2* + FacadeStateMachineTests.type2SegmentsKeepOwnStandards
// - Type 2 EOT cut-in gain 1.0 ......... BACKLOG B2 (see HANDOFF)
// - Seek into long note ................ CONSTRUCTION (see "Seek never retriggers" above)
// - Fade counts (0 + N) ................ SequencerEngineTests.countZeroFadePlaysThroughOnce + .countFadeRendersExactFrameCount (120,000)
// - Lyric before EOT / no early tail ... SequencerEngineTests.lyricsDrainBeforeTailStarts
// - CC94 isolation / dual reverb ....... AudioRegressionTests.delaySendIsolated + .dualPortReverbIndependent
// - 64ch peaks ......................... FluidSynthBackendTests.peaksArePerChannel
// - missingDrumPreset + resume ......... CompatEngineTests.unresolvedSuppressesAndResumes + .unresolvedDrumNeverPiano (+ Fluid/Resolver pins)
// - Load-fail keeps old song ........... FacadeStateMachineTests.failedCandidateKeepsOldSongPlaying + NEW failedExplicitStackKeepsOldOutput (*Kit)
// - ended play / failed recover ........ FacadeStateMachineTests.endedPlayReplaysAndEndedSeekPauses + .failedPlayRecovers
// - Escape / continuations / MTrk text . SMFParserTests.standaloneEscape + .sysExContinue* (completion-tick dispatch)
// - Blank gaps add no keyframes ........ ChaseStateTests.keyframeCadenceAndGaps
// - Small budget limitExceeded ......... FacadeStateMachineTests.tinyBudgetRefusesAtEntry (+ R3 entry/subdata/merge/encoding pins)
// - Queue saturation counts ............ FacadeStateMachineTests.lyricOverflowCountIsExact + .overflowCounts + E14 return-slot tests
// - Delayed retirement ................. LockFreeConcurrencyTests (gen1Alive until .retired confirms)
// - Unbounded/bounded/cancel/failure ... OfflineExporterTests (refuse-unbounded, exact truncation, cancel/failed cleanup, atomic replace)
// - Tuning: other port/key ............. NEW tuningStaysOnItsPort + CompatEngineTests.drumKeyOverrideRetunesOneKey
// - Tuning reset/seek rebuild .......... CompatEngineTests.resetStateDefaults + chase replays CCs (construction; same RPN path)
// - Fluid tuning-unsupported diagnostic  CompatEngineTests.drumUnsupportedBackendDiagnosesOnce
// - Ready seek behind upload ........... MT32EngineTests.readySeekStaysReady (finite frames, stays ready)
// - Same target, different diff ........ MT32BackendTests.sameTargetDifferentPriorsDiffer
// - Pedals across folds/mute ........... SequencerEngineTests.pedalsAcrossFoldsAndMuteStayBalanced
// - Ch10 transpose flip ................ SequencerEngineTests.drumFlipMidHoldKeepsRecordedPitch
// - Clock 3/5/2 right-edge ............. SequencerEngineTests.rightEdgeEventsFireOnceAtNextOffsetZero + HardwareClockMockTests.oddWindowsDeliverRightEdgeOnce
// - GS lock + mid-song XG reset ........ CompatEngineTests.resetLockedStandardKeepsProfile + SequencerEngineTests.standardLockSurvivesMidSongReset + ChaseStateTests.chaseHonorsStandardLock
// - Unlock rebuilds at cursor .......... BACKLOG B3 (see HANDOFF)
// - RT zero-alloc ...................... RealtimeZeroAllocTests (1000 blocks strict 0 + Fluid measurements + R4 MT32 trio)
// - v1.6 backend/ROM selection ......... MT32EngineTests (fixedMT32WithoutROMThrows, automaticFallsBackToFluid/SelectsMT32WithFake, romSettingsNeverAutoSwitch)
// - v1.6 setBackend handoff + rollback . FacadeStateMachineTests.setBackendReroutesForNewCapacity + MT32EngineTests.setBackendNoROMKeepsPlaying
// - v1.6 2x position ................... NEW tempoScaleKeepsSongSeconds (engine level; Facade passthrough via queriesReturnSongData)
// - v1.6 FF54 no start delay ........... CONSTRUCTION: smpteOffset is parse-only metadata (SMFParser -> ParsedMIDIFile; scheduling never reads it)
// - v1.6 ended seek -> paused .......... FacadeStateMachineTests.endedPlayReplaysAndEndedSeekPauses
// - v1.6 load races cancelled .......... FacadeStateMachineTests.newerLoadRevokesGatedLoad + .unloadRevokesGatedLoad
// - v1.6 fold mute sharing ............. BACKLOG B1 (pedal sharing holds; joint-mute futures diverge — see HANDOFF)

import MidiAudio
import MidiCompat
import MidiEngineCore
import MidiSequencer
import Testing

// MARK: - Mini CompatEngine drivers (local: CompatEngineTests helpers are file-private)

private func p1Voice(
    _ kind: RawMIDIEvent.Kind, channel: UInt8, data1: UInt8, data2: UInt8 = 0, port: UInt8 = 0
) -> CompatInput {
    .voice(
        RawMIDIEvent(
            tick: 0, kind: kind, channel: channel, port: port, data1: data1, data2: data2,
            payload: .inlineValue(value: 0, length: 0)
        ))
}

private func p1CC(_ channel: UInt8, _ controller: UInt8, _ value: UInt8, port: UInt8 = 0)
    -> CompatInput
{
    p1Voice(.controlChange, channel: channel, data1: controller, data2: value, port: port)
}

private func p1Run(
    _ engine: inout CompatEngine, _ input: CompatInput,
    backend: RecordingBackend, output: inout CompatOutput
) {
    output.clear()
    engine.process(input, into: &output)
    for i in 0..<output.callCount {
        if let call = output.calls[i] {
            switch call {
            case .reset(let port, let standard):
                backend.reset(port: port, standard: standard)
            case .setMasterVolume(let port, let gain):
                backend.setMasterVolume(port: port, gain)
            case .setMasterTuning(let port, let coarse, let fine):
                backend.setMasterTuning(port: port, coarseSemitones: coarse, fineCents: fine)
            case .setInsertion(let port, let slot, let state):
                backend.setInsertion(port: port, slot: slot, state: state)
            case .setEffectParameters(let port, let params):
                backend.setEffectParameters(port: port, params)
            case .setOctaveTuning(let port, let channel, let tuning):
                backend.setOctaveTuning(port: port, channel: channel, tuning)
            case .clearDrumKeyParameters(let port):
                backend.clearDrumKeyParameters(port: port)
            case .setTuningTable(let port, let bank, let program, let cents):
                backend.setTuningTable(port: port, bank: bank, program: program, cents: cents)
            }
        }
    }
    if output.eventCount > 0 {
        var evs: [TimedBackendEvent] = []
        for i in 0..<output.eventCount {
            if let cev = output.events[i] {
                evs.append(
                    TimedBackendEvent(
                        sampleOffset: 0, port: cev.port, channel: cev.channel, event: cev.event
                    ))
            }
        }
        evs.withUnsafeBufferPointer { backend.send($0) }
    }
}

@Suite(.serialized) struct Phase1AcceptanceTests {
    @Test func tempoScaleKeepsSongSeconds() throws {
        // §9.2 v1.6 position bullet, engine level: at 2x, song time runs 2x
        // per output frame while SongPosition stays in 1.0x song seconds.
        // (Facade passthrough separately covered by queriesReturnSongData.)
        let rig = HWRig(routing: makeRouting())
        rig.engine.applyTempoScale(2.0)
        try rig.load(
            song: makeSong(endTick: 100_000),
            streams: [
                [
                    ScheduledEvent(
                        tick: 0,
                        input: .voice(voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90))
                    ),
                    ScheduledEvent(
                        tick: 96000,  // 2.0 s of song time
                        input: .voice(voice(.noteOff, tick: 96000, channel: 0, data1: 60))
                    ),
                ]
            ]
        )
        let first = rig.advance(48_000)  // 1.0 s of output = 2.0 s of song
        #expect(rig.scheduledFrames() == [0])  // 96000 sits on the right edge
        #expect(abs(first.position.songSeconds - 2.0) < 1e-6)
        _ = rig.advance(48_000)
        #expect(rig.scheduledFrames() == [0, 48_000])  // edge event lands next cut
        #expect(rig.backend.plainSends.isEmpty)
        print("E25 acceptance 2x songSeconds=\(first.position.songSeconds)")
    }

    @Test func sameTickBankPCPairsSelectInOrder() {
        // §9.2 order bullet: two same-tick Bank/PC pairs select (A,1),(B,2)
        // in order (catalog: two sourced selects; native: two raw PCs).
        let abCatalog = PresetCatalog(entries: [
            PresetEntry(source: PresetSourceID(rawValue: 7), bank: 9, program: 1, name: "A1"),
            PresetEntry(source: PresetSourceID(rawValue: 7), bank: 3, program: 2, name: "B2"),
        ])
        var catalog = CompatEngine(
            profiles: [(standard: .gs, caps: fullCaps, catalogs: [.gs: abCatalog])]
        )
        let catBackend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
        var output = CompatOutput()
        for input in [
            p1CC(0, 0, 9), p1Voice(.programChange, channel: 0, data1: 1),
            p1CC(0, 0, 3), p1Voice(.programChange, channel: 0, data1: 2),
        ] as [CompatInput] {
            p1Run(&catalog, input, backend: catBackend, output: &output)
        }
        #expect(catBackend.events.count == 2)  // no CC0/32 resend, two selects
        if case .selectPreset(let s0, let b0, let p0) = catBackend.events[0].event,
            case .selectPreset(let s1, let b1, let p1) = catBackend.events[1].event
        {
            #expect((s0.rawValue, b0, p0) == (7, 9, 1))
            #expect((s1.rawValue, b1, p1) == (7, 3, 2))
        } else {
            Issue.record("expected two sourced selectPreset in order, got \(catBackend.events)")
        }
        // Native half: no catalog -> both PCs forwarded raw, in order.
        var native = CompatEngine(
            profiles: [
                (
                    standard: .gs, caps: [.masterVolume, .rawSysEx], catalogs: [:]
                )
            ]
        )
        let natBackend = RecordingBackend(
            supportedPortCount: 4, capabilities: [.masterVolume, .rawSysEx]
        )
        for input in [
            p1Voice(.programChange, channel: 0, data1: 1),
            p1Voice(.programChange, channel: 0, data1: 2),
        ] as [CompatInput] {
            p1Run(&native, input, backend: natBackend, output: &output)
        }
        #expect(
            natBackend.events.map(\.event) == [.programChange(1), .programChange(2)])
        print("E25 acceptance bankPC order ok")
    }

    @Test func rawSysExGatedByCapability() {
        // §9.2 standards bullet: an engine WITHOUT .rawSysEx (FluidSynth's
        // shape) must never see raw GS/XG bytes — the gate drops them.
        var engine = CompatEngine(profiles: [(standard: .gs, caps: fullCaps, catalogs: [:])])
        #expect(!fullCaps.contains(.rawSysEx))
        let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
        var output = CompatOutput()
        var arena = PayloadArena()
        let slice = arena.append([0xF0, 0x41, 0x10, 0x42, 0x12, 0xF7] as [UInt8])
        p1Run(
            &engine, .sysExRaw(port: 0, handle: SysExHandle(slice: slice)),
            backend: backend, output: &output
        )
        #expect(backend.events.isEmpty && backend.calls.isEmpty)
        print("E25 acceptance raw gate drops=\(backend.events.isEmpty)")
    }

    @Test func tuningStaysOnItsPort() {
        // §9.2 tuning bullet, port half: RPN coarse+fine on port 0 leaves
        // port 1 state at defaults and emits port-0 events only.
        var engine = CompatEngine(profiles: [
            (standard: .gm1, caps: fullCaps, catalogs: [:]),
            (standard: .gm1, caps: fullCaps, catalogs: [:]),
        ])
        let backend = RecordingBackend(supportedPortCount: 4, capabilities: fullCaps)
        var output = CompatOutput()
        for input in [
            p1CC(0, 101, 0), p1CC(0, 100, 1), p1CC(0, 6, 64), p1CC(0, 38, 0),
            p1CC(0, 100, 2), p1CC(0, 6, 70),
        ] as [CompatInput] {
            p1Run(&engine, input, backend: backend, output: &output)
        }
        #expect(engine.channelState(port: 0, channel: 0)!.fineTuning14 == 8192)
        #expect(engine.channelState(port: 0, channel: 0)!.coarseTuning == 6)
        #expect(engine.channelState(port: 1, channel: 0)!.fineTuning14 == 8192)
        #expect(engine.channelState(port: 1, channel: 0)!.coarseTuning == 0)
        #expect(!backend.events.isEmpty)
        #expect(backend.events.allSatisfy { $0.port == 0 })
        #expect(
            backend.events.contains(where: { $0.event == .channelCoarseTuning(semitones: 6) }))
        print("E25 acceptance tuning ports ok")
    }

    @Test func pauseReleasesNotesWithoutSoundOff() throws {
        // §7.4 pause mechanism: sounding notes get Offs (+ pedal parks), the
        // backend NEVER sees All Sound Off. (Audio tail SHAPE is Backlog B4:
        // the deterministic fixture has no release envelope by design.)
        let core = EngineRenderCore()
        let backend = RecordingBackend(supportedPortCount: 1, capabilities: fullCaps)
        var (payload, routing) = try commitPayload(noteKey: 60)
        payload.midiBackends = [backend]
        core.loadSongStopped(
            payload.song, backends: [backend], engines: payload.engines,
            tracker: payload.tracker, router: routing
        )
        #expect(run(core, .play) == .done)
        _ = renderBlock(core)
        #expect(
            backend.events.contains(where: {
                if case .noteOn(60, let vel) = $0.event { return vel > 0 }
                return false
            }))  // sanity: the note really sounded
        #expect(run(core, .pause) == .done)
        _ = renderBlock(core)
        #expect(
            backend.events.contains(where: {
                if case .noteOff(60, _) = $0.event { return true }
                if case .noteOn(60, 0) = $0.event { return true }
                return false
            }))  // released, not left hanging
        #expect(
            !backend.calls.contains(where: {
                if case .allSoundOff = $0 { return true }
                return false
            }))  // §7.4: never All Sound Off
        print("E25 acceptance pause offs ok")
    }

    @Test func naturalEndSilencesBackends() throws {
        // reachedEnd: after the sequencer's tail wait, backends get All
        // Sound Off so a stuck/last note cannot ring through the idle
        // renders into the next song.
        let core = EngineRenderCore()
        let backend = RecordingBackend(supportedPortCount: 1, capabilities: fullCaps)
        var (payload, routing) = try commitPayload(noteKey: 60)
        payload.midiBackends = [backend]
        core.loadSongStopped(
            payload.song, backends: [backend], engines: payload.engines,
            tracker: payload.tracker, router: routing
        )
        #expect(run(core, .play) == .done)
        var guards = 0
        while !core.currentTransportUpdate().reachedEnd, guards < 400 {
            _ = renderBlock(core)
            guards += 1
        }
        #expect(core.currentTransportUpdate().reachedEnd)
        #expect(
            backend.calls.contains(where: {
                if case .allSoundOff = $0 { return true }
                return false
            }))
    }

    @Test func dualPortResetDoesNotCutOtherPort() throws {
        // §9.2 isolation bullet: a GS reset on port 1 must not cut port 0's
        // long note; port-1 drum flags stay on port 1.
        let routing = PortRouting.build(
            sourcePortCount: 2, sourceStandards: [.gm1, .gm1],
            backends: [4], policy: .fold
        )
        let rig = HWRig(routing: routing)
        var arena = PayloadArena()
        let slice = arena.append([0xF0, 0xF7] as [UInt8])
        let p0Off = RawMIDIEvent(
            tick: 500, kind: .noteOff, channel: 0, port: 0, data1: 60, data2: 0,
            payload: .inlineValue(value: 0, length: 0)
        )
        try rig.load(
            song: makeSong(endTick: 1000),
            streams: [
                [
                    ScheduledEvent(
                        tick: 0,
                        input: .voice(voice(.noteOn, tick: 0, channel: 0, data1: 60, data2: 90))
                    ),
                    ScheduledEvent(
                        tick: 100,
                        input: .sysEx(
                            port: 1, decoded: .reset(.gs), handle: SysExHandle(slice: slice)
                        )
                    ),
                    ScheduledEvent(tick: 500, input: .voice(p0Off)),
                ]
            ]
        )
        var update = rig.advance(512)
        var guards = 0
        while !update.reachedEnd, guards < 60 {
            update = rig.advance(512)
            guards += 1
        }
        #expect(rig.backend.plainSends.isEmpty)
        let p0 = rig.backend.scheduled.flatMap(\.events).filter { $0.port == 0 }
        #expect(p0.count == 2)  // on + off only: the reset cut nothing
        #expect(p0[0].event == .noteOn(note: 60, velocity: 90))
        if case .noteOff(let note, _) = p0[1].event {
            #expect(note == 60)
        } else {
            Issue.record("port-0 second event must be its own off, got \(p0[1].event)")
        }
        #expect(rig.backend.resets.count == 1 && rig.backend.resets[0].port == 1)
        let p1 = rig.backend.scheduled.flatMap(\.events).filter { $0.port == 1 }
        #expect(
            p1.count == 16
                && p1.allSatisfy {
                    if case .setDrumChannel = $0.event { return true }
                    return false
                })
        print("E25 acceptance dual-port isolation ok")
    }
}
