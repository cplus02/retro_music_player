// SPDX-License-Identifier: GPL-3.0-or-later
// seek/loop state chase — replay to target, precise re-application.

import MidiCompat
import MidiEngineCore

/// Immutable chase result: full compat state at T plus the pacing SysEx
/// writes the backend folds into its shadow image and diffs (never a fixed
/// diff: the live shadow at foldback time decides what still needs sending).
public struct ChaseTargetState: Sendable, Equatable {
    public var ports: [PortState]
    public var pacingWrites: [(device: UInt8, address: UInt32, data: [UInt8])]
    /// 本段 MTS 碰過的調律表在 T 之前的最終音高（無 MTS 的曲目為空）。
    public var mtsTables: [MTSTuningFold.Table]

    public init(
        ports: [PortState], pacingWrites: [(device: UInt8, address: UInt32, data: [UInt8])],
        mtsTables: [MTSTuningFold.Table] = []
    ) {
        self.ports = ports
        self.pacingWrites = pacingWrites
        self.mtsTables = mtsTables
    }

    public static func == (lhs: ChaseTargetState, rhs: ChaseTargetState) -> Bool {
        guard lhs.ports == rhs.ports, lhs.mtsTables == rhs.mtsTables,
            lhs.pacingWrites.count == rhs.pacingWrites.count
        else {
            return false
        }
        for (left, right) in zip(lhs.pacingWrites, rhs.pacingWrites) {
            if left.device != right.device || left.address != right.address
                || left.data != right.data
            {
                return false
            }
        }
        return true
    }
}

public enum StateChaser {
    /// Feeds one merged event's state content into a scratch engine (notes,
    /// pressures, meta, escapes, MTS/display SysEx skipped: stateless).
    public static func feed(
        _ merged: MergedEvent,
        routing: PortRouting,
        arena: PayloadArena,
        engine: inout CompatEngine,
        dummyHandle: SysExHandle,
        output: inout CompatOutput
    ) {
        let event = merged.event
        switch event.kind {
        case .controlChange, .programChange, .pitchBend, .channelPressure:
            guard let dest = routing[event.port, event.channel] else { return }
            let rerouted = RawMIDIEvent(
                tick: event.tick, kind: event.kind, channel: dest.channel, port: dest.port,
                data1: event.data1, data2: event.data2, payload: event.payload
            )
            engine.process(.voice(rerouted), into: &output)
        case .sysEx:
            guard let slice = event.payloadSlice else { return }
            let bytes = arena[slice]
            if ResetMarker.isGSSysEx(bytes), bytes.count >= 11, ResetMarker.classify(bytes) == nil {
                for port in destPorts(ofSource: event.port, routing: routing) { engine.noteOriginalGS(port: port) }
            }
            for decoded in SysExDecoder().decode(bytes).events {
                switch decoded {
                case .mtsPassthrough:
                    // 調律表本身由 MTSTuningFold 另外折算；這裡只記「八度調律把頻道接回 0/0」。
                    if let slice = event.payloadSlice,
                        case .octaveTune(_, let mask)? = MTSTuningFold.parse(arena[slice])
                    {
                        engine.activateDefaultTuning(channelMask: mask)
                    }
                    continue
                case .hardwareDisplay:
                    continue  // UI-side only; no compat state.
                default:
                    break
                }
                for destPort in destPorts(ofSource: event.port, routing: routing) {
                    engine.process(
                        .sysEx(port: destPort, decoded: decoded, handle: dummyHandle),
                        into: &output
                    )
                }
            }
        case .noteOn:
            // Notes never replay, but the first one ends the setup window.
            if event.data2 > 0, let dest = routing[event.port, event.channel] {
                engine.closeSetupWindow(port: dest.port)
            }
        case .noteOff, .polyPressure, .escape, .meta:
            break
        }
    }

    /// Computes the chase target at tick T: nearest valid keyframe plus
    /// replay of pre-T state events. Control-side (allocates); MIDIPlayerEngine hands the
    /// result to the render loop, which applies without allocation.
    public static func computeTargetState(
        atTick tick: UInt32,
        events: [MergedEvent],
        keyframes: KeyframeIndex,
        routing: PortRouting,
        arena: PayloadArena,
        baseEngine: CompatEngine
    ) -> ChaseTargetState {
        var scratch = baseEngine
        var output = CompatOutput()
        var scratchArena = PayloadArena()
        let dummyHandle = SysExHandle(slice: scratchArena.append([0xF0, 0xF7] as [UInt8]))
        var startIndex = 0
        if let keyframe = keyframes.keyframeFor(
            tick: tick, eventCount: events.count, tickAt: { events[$0].event.tick }
        ) {
            scratch.adoptPorts(keyframe.snapshot.ports)
            startIndex = keyframe.nextEventIndex
        }
        var index = startIndex
        while index < events.count, events[index].event.tick < tick {
            feed(
                events[index], routing: routing, arena: arena, engine: &scratch,
                dummyHandle: dummyHandle, output: &output
            )
            index += 1
        }
        var ports: [PortState] = []
        ports.reserveCapacity(scratch.portCount)
        for port in 0..<scratch.portCount {
            ports.append(scratch.portState(port: UInt8(port))!)
        }
        // Pacing writes cover [0, T) regardless of the keyframe cursor.
        var end = 0
        while end < keyframes.pacingLog.count, keyframes.pacingLog[end].tick < tick {
            end += 1
        }
        let pacingWrites = keyframes.pacingLog[0..<end].map {
            (device: $0.device, address: $0.address, data: $0.data)
        }
        return ChaseTargetState(
            ports: ports, pacingWrites: pacingWrites,
            mtsTables: MTSTuningFold.tables(events: events, arena: arena, beforeTick: tick))
    }

    /// Collects one event's pacing-write framing (DT1, recognized or not)
    /// into the segment log, charging live bytes. Silent when not one.
    public static func collectPacingWrite(
        _ merged: MergedEvent, arena: PayloadArena,
        into log: inout [KeyframeIndex.PacingLogEntry],
        chargedTo budget: inout MemoryBudget
    ) throws {
        let event = merged.event
        guard event.kind == .sysEx, let slice = event.payloadSlice else { return }
        let bytes = Array(arena[slice])
        guard bytes.count >= 11, bytes[0] == 0xF0, bytes[1] == 0x41,
            bytes[3] == 0x16, bytes[4] == 0x12, bytes.last == 0xF7
        else { return }
        let address = UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
        let data = Array(bytes[8..<(bytes.count - 2)])
        // Content bytes are authoritative (checksum mismatches were already
        // leniently accepted at decode); command channel validates on send.
        try budget.reserve(data.count + 17, context: "KeyframeIndex.pacingLog")
        log.append(
            KeyframeIndex.PacingLogEntry(
                tick: event.tick, device: bytes[2], address: address, data: data
            ))
    }
    public static func prepareEngine(base: CompatEngine, target: ChaseTargetState) -> CompatEngine {
        var engine = base
        // A seek may share its target with a keyframe. Detach channel tables
        // here, never on the first control edit after playback resumes.
        var independent = target.ports
        for i in independent.indices { independent[i].channels = target.ports[i].channels.map { $0 } }
        engine.adoptPorts(independent)
        return engine
    }

    // MARK: - Application event construction (control-side)

    /// Builds the precise event/call list that establishes the target on
    /// backends: drums, selections, RPN, drum keys, all controllers,
    /// octave, volume, tuning, effects. Never touches notes. Backends missing
    /// a capability are silently skipped (first occurrences were diagnosed
    /// live; song-scoped dedup bits in the target state agree).
    ///
    /// - Parameter defaultSelection: control-side lookup of a catalog port's
    ///   default preset (Program 0 / drum kit 0), used when a channel's
    ///   target has never selected a voice (a backward seek must undo a later
    ///   Program Change). nil = leave such channels untouched.
    public static func applyEvents(
        target: ChaseTargetState, caps: [BackendCapabilities],
        defaultSelection: ((_ port: Int, _ isDrum: Bool) -> CatalogDefault?)? = nil
    ) -> (events: [CompatEvent], calls: [CompatBackendCall]) {
        precondition(target.ports.count == caps.count, "port/caps count mismatch")
        var events: [CompatEvent] = []
        var calls: [CompatBackendCall] = []
        // MTS 調律表是整個 synth 共用的：只對第一個宣告 mtsTuning 的埠送一次，
        // 且先於任何 tuningSelect，頻道才接得到還原後的表。順序由 SequencerEngine 保證：
        // applySeek／performFold 都是 calls 立即執行、events 先進 sendBuffers 之後才 flush。
        if let tablePort = caps.firstIndex(where: { $0.contains(.mtsTuning) }) {
            for table in target.mtsTables {
                calls.append(
                    .setTuningTable(
                        port: UInt8(tablePort), bank: table.bank, program: table.program,
                        cents: table.cents))
            }
        }
        for port in 0..<target.ports.count {
            let state = target.ports[port]
            // ymfmidi (original OPL3) driver profile only: restore the
            // target standard first so the bank/program replay below
            // selects banks under the mode that was in effect at the
            // target (route/CC0/CC32 meanings differ per mode). The
            // backend's reset(port:standard:) sets its midiType; calls
            // execute before any chase event is sent. Other backends
            // keep the existing chase (no reset call).
            if caps[port].contains(.ymfmidi) {
                calls.append(.reset(port: UInt8(port), standard: state.originalDriverGS ? .gs : state.activeStandard))
            }
            if caps[port].contains(.masterVolume) {
                calls.append(.setMasterVolume(port: UInt8(port), gain: state.masterVolume))
            }
            if caps[port].contains(.masterTuning) {
                calls.append(
                    .setMasterTuning(
                        port: UInt8(port), coarseSemitones: state.masterCoarseSemitones,
                        fineCents: state.masterFineCents
                    ))
            }
            if caps[port].contains(.drumKeyParameters) {
                // Overrides left by a later (or just-folded) part of the song
                // must not survive a seek; entries below re-establish the target.
                calls.append(.clearDrumKeyParameters(port: UInt8(port)))
            }
            let fxOK =
                caps[port].contains(.reverb) || caps[port].contains(.chorus)
                || caps[port].contains(.variationEffect) || caps[port].contains(.gsSystemEffects)
            if fxOK {
                var params = state.effectParams
                if caps[port].contains(.xgSystemEffects) { params.chaseStandard = state.activeStandard }
                calls.append(.setEffectParameters(port: UInt8(port), params: params))
            }
            for channel in 0..<16 {
                let channelState = state.channels[channel]
                applyChannel(
                    port: port, channel: channel, state: channelState, caps: caps[port],
                    defaultSelection: defaultSelection, events: &events, calls: &calls
                )
            }
        }
        return (events, calls)
    }

    /// A catalog default (source/bank/program) for never-selected channels.
    public typealias CatalogDefault = (source: PresetSourceID, bank: UInt16, program: UInt8)

    private static func applyChannel(
        port: Int, channel: Int, state: ChannelState, caps: BackendCapabilities,
        defaultSelection: ((_ port: Int, _ isDrum: Bool) -> CatalogDefault?)?,
        events: inout [CompatEvent], calls: inout [CompatBackendCall]
    ) {
        let port8 = UInt8(port)
        let channel8 = UInt8(channel)
        func emit(_ event: BackendEvent) {
            events.append(CompatEvent(port: port8, channel: channel8, event: event))
        }
        let catalog = caps.contains(.presetSelection)
        emit(.setDrumChannel(state.isDrum))
        // Native SF2/AWE32 NRPN effects left by a later passage are dropped first;
        // the target's own values are re-applied after the controller table below.
        if catalog, caps.contains(.nativeSynthParameters) {
            emit(.nativeParametersClear)
        }
        // Voice selection.
        switch state.selection {
        case .none:
            if catalog {
                // Never selected (a backward seek may be undoing a later PC):
                // back to the port's default preset. `unresolved` channels are
                // muted on purpose and stay as they are.
                if !state.unresolved, let fallback = defaultSelection?(port, state.isDrum) {
                    emit(
                        .selectPreset(
                            source: fallback.source, bank: fallback.bank,
                            program: fallback.program
                        ))
                }
            } else {
                // MT-32 (raw SysEx) keeps Setup-SysEx patch timbres: a
                // Program Change here would overwrite them. Others return to
                // bank 0 / program 0 (drum part: kit 0) before the pending
                // bank bytes are restored.
                if !caps.contains(.rawSysEx) {
                    emit(.controlChange(controller: 0, value: 0))
                    emit(.controlChange(controller: 32, value: 0))
                    emit(.programChange(0))
                }
                if let msb = state.bankMSB {
                    emit(.controlChange(controller: 0, value: msb))
                }
                if let lsb = state.bankLSB {
                    emit(.controlChange(controller: 32, value: lsb))
                }
            }
        case .native(let bankMSB, let bankLSB, let program):
            // Active first, then pending (spec order).
            if let msb = bankMSB { emit(.controlChange(controller: 0, value: msb)) }
            if let lsb = bankLSB { emit(.controlChange(controller: 32, value: lsb)) }
            emit(.programChange(program))
            if state.bankMSB != bankMSB, let pending = state.bankMSB {
                emit(.controlChange(controller: 0, value: pending))
            }
            if state.bankLSB != bankLSB, let pending = state.bankLSB {
                emit(.controlChange(controller: 32, value: pending))
            }
        case .catalog(let source, let bank, let program):
            emit(.selectPreset(source: source, bank: bank, program: program))
        }
        // ymfmidi only: re-select the selector actually in effect at the
        // target. Its single RPN register is nulled by any CC98/99 write,
        // so the unconditional four-register replay would erase a live
        // RPN 0/0 selection and later CC6 data entry would be ignored.
        func emitSelectorRestore() {
            switch state.selectorMode {
            case .rpn:
                emit(.controlChange(controller: 101, value: state.rpnMSB))
                emit(.controlChange(controller: 100, value: state.rpnLSB))
            case .nrpn:
                emit(.controlChange(controller: 99, value: state.nrpnMSB))
                emit(.controlChange(controller: 98, value: state.nrpnLSB))
            case .none:
                emit(.controlChange(controller: 101, value: 0x7F))
                emit(.controlChange(controller: 100, value: 0x7F))
            }
        }
        // RPN values.
        if catalog {
            emit(
                .pitchBendRange(
                    semitones: state.bendRangeSemitones, cents: state.bendRangeCents
                ))
            emit(
                .channelFineTuning(
                    cents: Float(Int(state.fineTuning14) - 8192) * 100 / 8192
                ))
            emit(.channelCoarseTuning(semitones: state.effectiveCoarseTuning))
            emit(
                .modDepthRange(
                    semitones: state.modDepthSemitones, cents: state.modDepthCents
                ))
        } else {
            emitRPN(
                port: port8, channel: channel8, msb: 0, lsb: 0,
                dataMSB: state.bendRangeSemitones, dataLSB: state.bendRangeCents,
                events: &events
            )
            emitRPN(
                port: port8, channel: channel8, msb: 0, lsb: 1,
                dataMSB: UInt8(state.fineTuning14 >> 7), dataLSB: UInt8(state.fineTuning14 & 0x7F),
                events: &events
            )
            emitRPN(
                port: port8, channel: channel8, msb: 0, lsb: 2,
                dataMSB: UInt8(Int(state.coarseTuning) + 64), dataLSB: nil,
                events: &events
            )
            emitRPN(
                port: port8, channel: channel8, msb: 0, lsb: 5,
                dataMSB: state.modDepthSemitones, dataLSB: state.modDepthCents,
                events: &events
            )
            if caps.contains(.ymfmidi) {
                emitSelectorRestore()
            } else {
                emit(.controlChange(controller: 101, value: state.rpnMSB))
                emit(.controlChange(controller: 100, value: state.rpnLSB))
                emit(.controlChange(controller: 99, value: state.nrpnMSB))
                emit(.controlChange(controller: 98, value: state.nrpnLSB))
            }
        }
        // Drum table (catalog: translated; native: raw NRPN replay).
        let drumEntries = state.isPercussion ? state.drumEntries : []
        for entry in drumEntries {
            if catalog {
                if caps.contains(.drumKeyParameters) {
                    emit(
                        .drumKeyParameter(
                            key: entry.key, parameter: entry.parameter, value: entry.value
                        ))
                }
            } else {
                let msb: UInt8 =
                    switch entry.parameter {
                    case .cutoff: 0x14
                    case .resonance: 0x15
                    case .attack: 0x16
                    case .decay: 0x17
                    case .pitchCoarse: 0x18
                    case .pitchFine: 0x19
                    case .level: 0x1A
                    case .pan: 0x1C
                    case .reverbSend: 0x1D
                    case .chorusSend: 0x1E
                    case .delaySend: 0x1F
                    }
                emit(.controlChange(controller: 99, value: msb))
                emit(.controlChange(controller: 98, value: entry.key))
                emit(.controlChange(controller: 6, value: entry.value))
            }
        }
        if !catalog, caps.contains(.ymfmidi), !drumEntries.isEmpty {
            // Drum NRPN replay above re-selects CC99/98 per entry; restore
            // the target selector last so following data entry lands right.
            emitSelectorRestore()
        }
        // Controllers (all except path-consumed/routed ones).
        for controller in 0..<128 {
            let value = state.controllers[controller]
            switch controller {
            case 0, 32, 6, 38, 96, 97, 98, 99, 100, 101:
                break  // Bank/RPN/NRPN handled above on both paths.
            case 120...127:
                // Channel-mode messages are not state: CC121 would wash out
                // CC1/CC11/CC64-69/RPN (and FluidSynth generator overrides),
                // 120/123-127 would cut notes. Reset-style effects are
                // already in the tracked values above.
                break
            case 91...94 where caps.contains(.firmwareSysEx):
                // Never overwrite a firmware DT1 with a synthetic CC default.
                if state.firmwareSendCCs & (1 << (controller - 91)) != 0 {
                    emit(.controlChange(controller: UInt8(controller), value: value))
                }
            case 91 where caps.contains(.nativeSynthParameters):
                // Restore the effective send even before the first CC91: GS starts at 40, others at 0.
                emit(.controlChange(controller: 91, value: state.effectiveReverbSend))
            case 84:
                // Portamento Control is a one-shot "source note" for the next
                // Note-On, not persistent state: replaying 0 would make
                // FluidSynth glide from C-1 instead of INVALID_NOTE.
                break
            case 37 where value == 0:
                // Untouched Portamento Time LSB: sending 0 flips FluidSynth
                // from AUTO to 14-bit time mode. A song-written non-zero
                // value is still replayed.
                break
            default:
                emit(.controlChange(controller: UInt8(controller), value: value))
            }
        }
        // Pitch wheel position (never part of the controller table).
        emit(.pitchBend(value: state.pitchBend))
        if catalog, caps.contains(.nativeSynthParameters) {
            // Always re-select: a backward seek must undo a later RPN 00 03 ((0,0) = default).
            emit(.tuningSelect(bank: state.tuningBank, program: state.tuningProgram))
            for gen in 0..<64 where state.sf2Set & (1 << UInt64(gen)) != 0 {
                emit(.sf2Generator(gen: UInt8(gen), data: state.sf2Generators[gen]))
            }
            for gen in 0..<32 where state.aweSet & (1 << UInt32(gen)) != 0 {
                emit(.awe32Parameter(gen: UInt8(gen), data: state.aweData[gen]))
            }
        }
        // Octave tuning.
        if caps.contains(.octaveTuning) {
            calls.append(
                .setOctaveTuning(
                    port: port8, channel: channel8, tuning: state.octaveTuning
                ))
        }
    }

    private static func emitRPN(
        port: UInt8, channel: UInt8, msb: UInt8, lsb: UInt8,
        dataMSB: UInt8, dataLSB: UInt8?, events: inout [CompatEvent]
    ) {
        events.append(
            CompatEvent(
                port: port, channel: channel, event: .controlChange(controller: 101, value: msb)
            ))
        events.append(
            CompatEvent(
                port: port, channel: channel, event: .controlChange(controller: 100, value: lsb)
            ))
        events.append(
            CompatEvent(
                port: port, channel: channel, event: .controlChange(controller: 6, value: dataMSB)
            ))
        if let dataLSB {
            events.append(
                CompatEvent(
                    port: port, channel: channel,
                    event: .controlChange(controller: 38, value: dataLSB)
                ))
        }
    }

    private static func destPorts(ofSource sourcePort: UInt8, routing: PortRouting) -> [UInt8] {
        var seen = Set<UInt8>()
        var out: [UInt8] = []
        for channel in 0..<16 {
            if let dest = routing[sourcePort, UInt8(channel)], !seen.contains(dest.port) {
                seen.insert(dest.port)
                out.append(dest.port)
            }
        }
        return out
    }
}
