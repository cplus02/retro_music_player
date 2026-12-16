// SPDX-License-Identifier: GPL-3.0-or-later
// E09: real-time-safe compatibility engine (ENGINE_SPEC §5.4.3-5.6).
//
// Data flow: E10 merges + routes + pre-decodes SysEx (control side) into
// `CompatInput`; the render loop calls `process` per input (zero heap
// allocation: fixed InlineArray state, scalar outputs, diagnostic codes
// instead of messages); E13 stamps sample offsets, executes backend calls,
// and routes display/diagnostic codes.
//
// RT contracts (E13/E19 must honor):
// - Input port/channel are DESTINATION (E10 routes first).
// - Within one output, E13 executes calls before sending events (reset must
//   land before the re-establishing drum selections).
// - `backend.reset(port:standard:)` is a FULL port factory reset (§5.5 table
//   for that standard, incl. PBS ±12 for MT-32, vol/tuning/effects/octave,
//   all melodic, sound off). E09 only re-sends drum selections after it.
// - Engine instances are never shared across threads; §7.4 handoff uses
//   `exchangeStorage` (pointer swaps, no allocation), never plain assignment
//   across the render boundary (that would copy-on-write on the audio thread).

import MidiEngineCore

/// One translator input: a voice event (destination port/channel) or a
/// load-side pre-decoded SysEx (plus its arena handle for MTS/raw delivery).
public enum CompatInput: Sendable, Equatable {
    case voice(RawMIDIEvent)
    case sysEx(port: UInt8, decoded: DecodedSysEx, handle: SysExHandle)
    /// Undecodable SysEx E10 kept for raw-capable backends (MT-32 DT1 only).
    case sysExRaw(port: UInt8, handle: SysExHandle)
}

/// One translated event (untimed; E13 stamps the sample offset).
public struct CompatEvent: Sendable, Equatable {
    public var port: UInt8
    public var channel: UInt8
    public var event: BackendEvent

    public init(port: UInt8, channel: UInt8, event: BackendEvent) {
        self.port = port
        self.channel = channel
        self.event = event
    }
}

/// Backend control call (E13 executes these before sending the events).
public enum CompatBackendCall: Sendable, Equatable {
    case reset(port: UInt8, standard: MIDIStandard)
    case setMasterVolume(port: UInt8, gain: Float)
    case setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float)
    case setInsertion(port: UInt8, slot: UInt8, state: InsertionState)
    case setEffectParameters(port: UInt8, params: EffectParameters)
    case setOctaveTuning(port: UInt8, channel: UInt8, tuning: OctaveTuning)
    /// Seek/fold Chase: forget every per-key drum override the backend still
    /// holds for the port (Chase then re-applies the target's own entries).
    /// Touches no voice, reverb or sound; backends without drum-key state
    /// ignore it.
    case clearDrumKeyParameters(port: UInt8)
    /// Seek/fold Chase（僅 mtsTuning 後端）：把整個 synth 共用的 MTS 調律表
    /// 一次寫成指定音高（128 個音鍵的 cents）。不存在的表由後端建立；其餘後端忽略。
    case setTuningTable(port: UInt8, bank: UInt8, program: UInt8, cents: [Double])
}

/// Fixed-size translation output. Worst cases: reset = 16 drum selections;
/// RP-015 CC121 = 10 controller events + up to 128 per-key poly-pressure zeroes.
public struct CompatOutput: Sendable, Equatable {
    public static let maxEvents = 144
    public static let maxCalls = 2

    public var events: InlineArray<144, CompatEvent?>
    public var eventCount: Int
    public var calls: InlineArray<2, CompatBackendCall?>
    public var callCount: Int
    public var diagnostic: DiagnosticCode?
    public var display: HardwareDisplayEvent?

    public init() {
        events = InlineArray(repeating: nil)
        eventCount = 0
        calls = InlineArray(repeating: nil)
        callCount = 0
        diagnostic = nil
        display = nil
    }

    public mutating func clear() {
        // Stale slots hold no heap references (all outputs are scalars or
        // load-owned references), so resetting counts is a complete clear.
        eventCount = 0
        callCount = 0
        diagnostic = nil
        display = nil
    }

    public mutating func appendEvent(port: UInt8, channel: UInt8, event: BackendEvent) {
        precondition(eventCount < Self.maxEvents, "CompatOutput event overflow (E09 bug)")
        events[eventCount] = CompatEvent(port: port, channel: channel, event: event)
        eventCount += 1
    }

    public mutating func appendCall(_ call: CompatBackendCall) {
        precondition(callCount < Self.maxCalls, "CompatOutput call overflow (E09 bug)")
        calls[callCount] = call
        callCount += 1
    }

    public static func == (lhs: CompatOutput, rhs: CompatOutput) -> Bool {
        guard lhs.eventCount == rhs.eventCount, lhs.callCount == rhs.callCount,
            lhs.diagnostic == rhs.diagnostic, lhs.display == rhs.display
        else { return false }
        for i in 0..<lhs.eventCount {
            if lhs.events[i] != rhs.events[i] { return false }
        }
        for i in 0..<lhs.callCount {
            if lhs.calls[i] != rhs.calls[i] { return false }
        }
        return true
    }
}

public struct CompatEngine: Sendable {
    /// Per-port backend wiring (caps + per-standard catalogs for the path).
    public struct PortConfig: Sendable {
        public var caps: BackendCapabilities
        public var catalogs: [MIDIStandard: PresetCatalog]

        public init(caps: BackendCapabilities, catalogs: [MIDIStandard: PresetCatalog] = [:]) {
            self.caps = caps
            self.catalogs = catalogs
        }
    }

    // diagnosedCaps bits (song-scoped per-port dedup).
    private static let diagReverb: UInt8 = 0x01
    private static let diagChorus: UInt8 = 0x02
    private static let diagVariation: UInt8 = 0x04
    private static let diagOctave: UInt8 = 0x08
    private static let diagMTS: UInt8 = 0x10
    private static let diagTuning: UInt8 = 0x20
    private static let diagInsertion: UInt8 = 0x80
    private static let diagDrum: UInt8 = 0x40

    /// XG drum NRPN MSBs defined but out of Phase 1 scope (per-key
    /// send levels): diagnose once, never reinterpret as channel shaping.
    private static let unsupportedDrumMSBs: Set<UInt8> = [0x1D, 0x1E, 0x1F]

    private var ports: [PortState]
    private var configs: [PortConfig]
    private let resolver = PresetResolver()
    private let fxMapper = EffectMacroMapper()
    private let mt32Mapper = MT32FallbackMapper()

    public var portCount: Int { ports.count }

    /// Control-side init: profiles per port + static-table warm-up so the
    /// first render-loop call never lazily initializes shared tables.
    public init(
        profiles: [(
            standard: MIDIStandard, caps: BackendCapabilities,
            catalogs: [MIDIStandard: PresetCatalog]
        )]
    ) {
        precondition(!profiles.isEmpty, "CompatEngine needs at least one port")
        PresetTables.warm()
        ports = profiles.map { PortState(standard: $0.standard) }
        configs = profiles.map { PortConfig(caps: $0.caps, catalogs: $0.catalogs) }
    }

    /// RT-safe §7.4 handoff primitive: exchanges full state with another
    /// engine (pointer swaps only). See the file header for the contract.
    public mutating func exchangeStorage(with other: inout CompatEngine) {
        precondition(ports.count == other.ports.count, "port count mismatch")
        swap(&ports, &other.ports)
        swap(&configs, &other.configs)
    }

    // MARK: - RT path

    /// Translates one input. Zero heap allocation (fixed state + outputs).
    public mutating func process(_ input: CompatInput, into output: inout CompatOutput) {
        output.clear()
        switch input {
        case .voice(let event):
            guard Int(event.port) < ports.count else { return }
            processVoice(event, into: &output)
        case .sysEx(let port, let decoded, let handle):
            guard Int(port) < ports.count else { return }
            processSysEx(port: Int(port), decoded: decoded, handle: handle, into: &output)
        case .sysExRaw(let port, let handle):
            guard Int(port) < ports.count else { return }
            if configs[Int(port)].caps.contains(.rawSysEx) {
                output.appendEvent(port: port, channel: 0, event: .sysEx(handle))
            }
        }
    }

    // MARK: - Voice events

    private mutating func processVoice(_ event: RawMIDIEvent, into output: inout CompatOutput) {
        let port = Int(event.port)
        let channel = Int(event.channel)
        switch event.kind {
        case .noteOn:
            processNoteOn(
                port: port, channel: channel, note: event.data1, velocity: event.data2,
                into: &output
            )
        case .noteOff:
            processNoteOff(
                port: port, channel: channel, note: event.data1, velocity: event.data2,
                into: &output
            )
        case .polyPressure:
            ports[port].channels[channel].notePolyPressure(
                key: event.data1, pressure: event.data2)
            output.appendEvent(
                port: event.port, channel: event.channel,
                event: .polyPressure(note: event.data1, pressure: event.data2)
            )
        case .controlChange:
            processCC(
                port: port, channel: channel, controller: event.data1, value: event.data2,
                into: &output
            )
        case .programChange:
            processPC(port: port, channel: channel, program: event.data1, into: &output)
        case .channelPressure:
            ports[port].channels[channel].channelPressure = event.data1
            refreshInserts(port: port, channel: channel, sources: 4, into: &output)
            output.appendEvent(
                port: event.port, channel: event.channel, event: .channelPressure(event.data1)
            )
        case .pitchBend:
            let value = UInt16(event.data1) | UInt16(event.data2) << 7
            ports[port].channels[channel].pitchBend = value
            refreshInserts(port: port, channel: channel, sources: 2, into: &output)
            output.appendEvent(
                port: event.port, channel: event.channel, event: .pitchBend(value: value)
            )
        case .sysEx, .escape, .meta:
            break  // E10 routes SysEx as .sysEx inputs; meta/escape never reach us.
        }
    }

    private func isMT32Degraded(port: Int) -> Bool {
        ports[port].activeStandard == .mt32 && configs[port].caps.contains(.presetSelection)
    }

    private mutating func processNoteOn(
        port: Int, channel: Int, note: UInt8, velocity: UInt8, into output: inout CompatOutput
    ) {
        if velocity == 0 {
            processNoteOff(
                port: port, channel: channel, note: note, velocity: velocity, into: &output)
            return
        }
        ports[port].setupStandard = nil  // setup window closes at the first Note On
        if isMT32Degraded(port: port) {
            let part = ports[port].mt32PartForChannel[channel]
            if part < 0 { return }  // Unassigned channel: silent like hardware.
            let key = part == 8 ? mt32Mapper.gmDrumNote(mt32Key: note) : note
            if ports[port].channels[channel].unresolved { return }
            output.appendEvent(
                port: UInt8(port), channel: UInt8(channel),
                event: .noteOn(note: key, velocity: velocity)
            )
            return
        }
        if configs[port].caps.contains(.presetSelection),
            ports[port].channels[channel].unresolved
        {
            return
        }
        output.appendEvent(
            port: UInt8(port), channel: UInt8(channel),
            event: .noteOn(note: note, velocity: velocity)
        )
    }

    private mutating func processNoteOff(
        port: Int, channel: Int, note: UInt8, velocity: UInt8, into output: inout CompatOutput
    ) {
        // Note Off is never suppressed (unresolved/unassigned channels alike).
        var key = note
        if isMT32Degraded(port: port), ports[port].mt32PartForChannel[channel] == 8 {
            key = mt32Mapper.gmDrumNote(mt32Key: note)
        }
        output.appendEvent(
            port: UInt8(port), channel: UInt8(channel),
            event: .noteOff(note: key, velocity: velocity)
        )
    }

    // MARK: - Controllers

    private mutating func processCC(
        port: Int, channel: Int, controller: UInt8, value: UInt8, into output: inout CompatOutput
    ) {
        if controller == 94 && ports[port].activeStandard == .xg && !ports[port].variationSystem { return }
        ports[port].channels[channel].controllers[Int(controller)] = value
        // AC assignments may overlap each other, MW or an ordinary voice CC.
        var sources: UInt8 = controller == 1 ? 1 : 0
        if controller == ports[port].channels[channel].ac1Controller {
            ports[port].channels[channel].ac1Value = value
            sources |= 8
        }
        if controller == ports[port].channels[channel].ac2Controller {
            ports[port].channels[channel].ac2Value = value
            sources |= 16
        }
        if sources != 0 {
            refreshInserts(port: port, channel: channel, sources: sources, into: &output)
        }
        let catalog = configs[port].caps.contains(.presetSelection)
        switch controller {
        case 0:
            ports[port].channels[channel].bankMSB = value
            if !catalog {
                forwardCC(port: port, channel: channel, controller: 0, value: value, into: &output)
            }
        case 32:
            ports[port].channels[channel].bankLSB = value
            if !catalog {
                forwardCC(port: port, channel: channel, controller: 32, value: value, into: &output)
            }
        case 6:
            processDataEntry(port: port, channel: channel, msb: true, value: value, into: &output)
        case 38:
            processDataEntry(port: port, channel: channel, msb: false, value: value, into: &output)
        case 96:
            processDataAdjust(port: port, channel: channel, delta: 1, into: &output)
        case 97:
            processDataAdjust(port: port, channel: channel, delta: -1, into: &output)
        case 98, 99, 100, 101:
            processSelector(
                port: port, channel: channel, controller: controller, value: value, into: &output)
        case 121:
            processCC121(port: port, channel: channel, into: &output)
        default:
            // 120/123 (sound/note off), 126/127 (mono/poly), pedals, sends,
            // volume/pan/expression, CC70–79 (含 CC71–78，原樣交給後端；FluidSynth 後端把 CC71–75 換成 generator) and all the rest: forward + store.
            forwardCC(
                port: port, channel: channel, controller: controller, value: value, into: &output)
        }
    }

    private mutating func forwardCC(
        port: Int, channel: Int, controller: UInt8, value: UInt8, into output: inout CompatOutput
    ) {
        output.appendEvent(
            port: UInt8(port), channel: UInt8(channel),
            event: .controlChange(controller: controller, value: value)
        )
    }

    /// CC121: RP-015 state reset + forwarded raw (native only) + compensation
    /// events (both paths). Compensation is required on the catalog path:
    /// FluidSynth's CC121 handler wipes generator overrides (verified in
    /// `fluid_chan.c`), which §5.5/§7.2 forbid, so the raw message is consumed
    /// and the RP-015 set is delivered explicitly instead.
    private mutating func processCC121(port: Int, channel: Int, into output: inout CompatOutput) {
        let selectorBeforeReset = ports[port].channels[channel].selectorMode
        // RP-015: Polyphonic Key Pressure -> 0, only for keys that hold a
        // non-zero value (bitmask; no 128-event burst).
        emitPolyPressureZeroing(port: port, channel: channel, into: &output)
        ports[port].channels[channel].resetControllersRP015()
        refreshInserts(port: port, channel: channel, sources: 31, into: &output)
        if configs[port].caps.contains(.adlParameterSemantics) {
            // Upstream CC121 resets bend range, vibrato and portamento but
            // not the shared parameter address or its mode.
            ports[port].channels[channel].selectorMode = selectorBeforeReset
            ports[port].channels[channel].bendRangeSemitones = 2
            ports[port].channels[channel].bendRangeCents = 0
            ports[port].channels[channel].adlVibrato = [nil, nil, nil]
            ports[port].channels[channel].controllers[5] = 0
            ports[port].channels[channel].controllers[37] = 0
        }
        let catalog = configs[port].caps.contains(.presetSelection)
        if !catalog {
            forwardCC(port: port, channel: channel, controller: 121, value: 0, into: &output)
        }
        output.appendEvent(
            port: UInt8(port), channel: UInt8(channel), event: .pitchBend(value: 8192))
        output.appendEvent(port: UInt8(port), channel: UInt8(channel), event: .channelPressure(0))
        for (controller, value) in [(1, 0), (11, 127), (64, 0), (66, 0), (67, 0), (69, 0), (65, 0)]
        {
            forwardCC(
                port: port, channel: channel, controller: UInt8(controller), value: UInt8(value),
                into: &output
            )
        }
    }

    private mutating func emitPolyPressureZeroing(
        port: Int, channel: Int, into output: inout CompatOutput
    ) {
        for half in 0..<2 {
            var bits =
                half == 0
                ? ports[port].channels[channel].polyPressureMaskLo
                : ports[port].channels[channel].polyPressureMaskHi
            while bits != 0 {
                let key = UInt8(half * 64 + bits.trailingZeroBitCount)
                output.appendEvent(
                    port: UInt8(port), channel: UInt8(channel),
                    event: .polyPressure(note: key, pressure: 0))
                bits &= bits - 1
            }
        }
    }

    // MARK: - RPN/NRPN selector

    private mutating func processSelector(
        port: Int, channel: Int, controller: UInt8, value: UInt8, into output: inout CompatOutput
    ) {
        if configs[port].caps.contains(.nativeSynthParameters) {
            // Upstream FluidSynth: every selector write clears the Data Entry registers;
            // NRPN MSB also restarts the SF2 NRPN accumulator (and zeroes the LSB register)
            // and an MSB-120 NRPN LSB adds to it. Gated: other backends are untouched.
            ports[port].channels[channel].controllers[6] = 0
            ports[port].channels[channel].controllers[38] = 0
            if controller == 99 {
                ports[port].channels[channel].sf2Select = 0
                ports[port].channels[channel].nrpnLSB = 0
            } else if controller == 98, ports[port].channels[channel].nrpnMSB == 120 {
                let add: Int =
                    switch value {
                    case 100: 100
                    case 101: 1000
                    case 102: 10000
                    default: value < 100 ? Int(value) : 0
                    }
                ports[port].channels[channel].sf2Select = UInt16(
                    min(Int(ports[port].channels[channel].sf2Select) + add, 60000))
            }
        }
        switch controller {
        case 101:
            ports[port].channels[channel].rpnMSB = value
            ports[port].channels[channel].selectorMode =
                (value == 0x7F && ports[port].channels[channel].rpnLSB == 0x7F) ? .none : .rpn
        case 100:
            ports[port].channels[channel].rpnLSB = value
            ports[port].channels[channel].selectorMode =
                (ports[port].channels[channel].rpnMSB == 0x7F && value == 0x7F) ? .none : .rpn
        case 99:
            ports[port].channels[channel].nrpnMSB = value
            ports[port].channels[channel].selectorMode =
                (value == 0x7F && ports[port].channels[channel].nrpnLSB == 0x7F) ? .none : .nrpn
        default:  // 98
            ports[port].channels[channel].nrpnLSB = value
            ports[port].channels[channel].selectorMode =
                (ports[port].channels[channel].nrpnMSB == 0x7F && value == 0x7F) ? .none : .nrpn
        }
        if configs[port].caps.contains(.adlParameterSemantics) {
            // Either kind of selector updates the same address in libADLMIDI.
            switch controller {
            case 101: ports[port].channels[channel].nrpnMSB = value
            case 100: ports[port].channels[channel].nrpnLSB = value
            case 99: ports[port].channels[channel].rpnMSB = value
            default: ports[port].channels[channel].rpnLSB = value
            }
        }
        if !configs[port].caps.contains(.presetSelection) {
            forwardCC(
                port: port, channel: channel, controller: controller, value: value, into: &output)
        }
    }

    // MARK: - Data entry

    private mutating func processDataEntry(
        port: Int, channel: Int, msb: Bool, value: UInt8, into output: inout CompatOutput
    ) {
        let catalog = configs[port].caps.contains(.presetSelection)
        switch ports[port].channels[channel].selectorMode {
        case .none:
            if !catalog {
                forwardCC(
                    port: port, channel: channel, controller: msb ? 6 : 38, value: value,
                    into: &output
                )
            }
        case .rpn:
            let msbReg = ports[port].channels[channel].rpnMSB
            let lsbReg = ports[port].channels[channel].rpnLSB
            if let translated = applyRPNValue(
                port: port, channel: channel, msb: msbReg, lsb: lsbReg, isMSB: msb, value: value
            ) {
                if catalog {
                    output.appendEvent(
                        port: UInt8(port), channel: UInt8(channel), event: translated)
                } else {
                    forwardCC(
                        port: port, channel: channel, controller: msb ? 6 : 38, value: value,
                        into: &output
                    )
                }
            } else if !catalog {
                forwardCC(
                    port: port, channel: channel, controller: msb ? 6 : 38, value: value,
                    into: &output
                )
            }
        // Catalog + unknown RPN number: consumed silently.
        case .nrpn:
            processNRPNData(
                port: port, channel: channel, msb: msb, value: value, delta: nil, into: &output
            )
        }
    }

    private mutating func processDataAdjust(
        port: Int, channel: Int, delta: Int, into output: inout CompatOutput
    ) {
        let catalog = configs[port].caps.contains(.presetSelection)
        // libADLMIDI has no Data Increment/Decrement handlers.
        if configs[port].caps.contains(.adlParameterSemantics) {
            forwardCC(
                port: port, channel: channel, controller: delta > 0 ? 96 : 97, value: 0,
                into: &output)
            return
        }
        switch ports[port].channels[channel].selectorMode {
        case .none:
            if !catalog {
                forwardCC(
                    port: port, channel: channel, controller: delta > 0 ? 96 : 97, value: 0,
                    into: &output
                )
            }
        case .rpn:
            let msbReg = ports[port].channels[channel].rpnMSB
            let lsbReg = ports[port].channels[channel].rpnLSB
            if let translated = adjustRPNValue(
                port: port, channel: channel, msb: msbReg, lsb: lsbReg, delta: delta
            ) {
                if catalog {
                    output.appendEvent(
                        port: UInt8(port), channel: UInt8(channel), event: translated)
                } else {
                    forwardCC(
                        port: port, channel: channel, controller: delta > 0 ? 96 : 97, value: 0,
                        into: &output
                    )
                }
            } else if !catalog {
                forwardCC(
                    port: port, channel: channel, controller: delta > 0 ? 96 : 97, value: 0,
                    into: &output
                )
            }
        case .nrpn:
            processNRPNData(
                port: port, channel: channel, msb: true, value: 0, delta: delta, into: &output
            )
        }
    }

    /// Applies an RPN data value to stored state; returns the translated
    /// catalog event, or nil for RPN numbers Phase 1 does not translate.
    private mutating func applyRPNValue(
        port: Int, channel: Int, msb: UInt8, lsb: UInt8, isMSB: Bool, value: UInt8
    ) -> BackendEvent? {
        switch (msb, lsb) {
        case (0, 0):
            if isMSB {
                ports[port].channels[channel].bendRangeSemitones = value
            } else {
                ports[port].channels[channel].bendRangeCents = value
            }
            return .pitchBendRange(
                semitones: ports[port].channels[channel].bendRangeSemitones,
                cents: ports[port].channels[channel].bendRangeCents
            )
        case (0, 1):
            let current = ports[port].channels[channel].fineTuning14
            ports[port].channels[channel].fineTuning14 =
                isMSB ? (current & 0x7F) | UInt16(value) << 7 : (current & 0x3F80) | UInt16(value)
            let updated = ports[port].channels[channel].fineTuning14
            return .channelFineTuning(cents: Float(Int(updated) - 8192) * 100 / 8192)
        case (0, 2):
            if isMSB {
                ports[port].channels[channel].coarseTuning = Int8(Int(value) - 64)
            }
            return .channelCoarseTuning(
                semitones: ports[port].channels[channel].effectiveCoarseTuning)
        case (0, 3) where configs[port].caps.contains(.nativeSynthParameters):
            // MIDI tuning program (data MSB only); activates the pending bank's tuning.
            guard isMSB else { return nil }
            ports[port].channels[channel].tuningBank =
                ports[port].channels[channel].tuningPendingBank
            ports[port].channels[channel].tuningProgram = min(value, 127)
            return .tuningSelect(
                bank: ports[port].channels[channel].tuningBank,
                program: ports[port].channels[channel].tuningProgram)
        case (0, 4) where configs[port].caps.contains(.nativeSynthParameters):
            if isMSB { ports[port].channels[channel].tuningPendingBank = min(value, 127) }
            return nil  // Bank only latches; RPN 00 03 activates (upstream).
        case (0, 5):
            if isMSB {
                ports[port].channels[channel].modDepthSemitones = value
            } else {
                ports[port].channels[channel].modDepthCents = value
            }
            return .modDepthRange(
                semitones: ports[port].channels[channel].modDepthSemitones,
                cents: ports[port].channels[channel].modDepthCents
            )
        default:
            return nil
        }
    }

    private mutating func adjustRPNValue(
        port: Int, channel: Int, msb: UInt8, lsb: UInt8, delta: Int
    ) -> BackendEvent? {
        switch (msb, lsb) {
        case (0, 0):
            let next = clamp7(Int(ports[port].channels[channel].bendRangeSemitones) + delta)
            ports[port].channels[channel].bendRangeSemitones = next
            return .pitchBendRange(
                semitones: next, cents: ports[port].channels[channel].bendRangeCents
            )
        case (0, 1):
            let next = min(max(Int(ports[port].channels[channel].fineTuning14) + delta, 0), 16383)
            ports[port].channels[channel].fineTuning14 = UInt16(next)
            return .channelFineTuning(cents: Float(next - 8192) * 100 / 8192)
        case (0, 2):
            let raw = clamp7(Int(ports[port].channels[channel].coarseTuning) + 64 + delta)
            ports[port].channels[channel].coarseTuning = Int8(Int(raw) - 64)
            return .channelCoarseTuning(
                semitones: ports[port].channels[channel].effectiveCoarseTuning)
        case (0, 5):
            let next = clamp7(Int(ports[port].channels[channel].modDepthSemitones) + delta)
            ports[port].channels[channel].modDepthSemitones = next
            return .modDepthRange(
                semitones: next, cents: ports[port].channels[channel].modDepthCents
            )
        default:
            return nil
        }
    }

    private func clamp7(_ value: Int) -> UInt8 {
        UInt8(min(max(value, 0), 127))
    }

    // MARK: - NRPN data (shaping + drum keys)

    private mutating func processNRPNData(
        port: Int, channel: Int, msb: Bool, value: UInt8, delta: Int?,
        into output: inout CompatOutput
    ) {
        let catalog = configs[port].caps.contains(.presetSelection)
        let msbReg = ports[port].channels[channel].nrpnMSB
        let lsbReg = ports[port].channels[channel].nrpnLSB
        if configs[port].caps.contains(.adlParameterSemantics),
            ports[port].activeStandard == .xg,
            msb, delta == nil, msbReg == 1, (8...10).contains(lsbReg)
        {
            ports[port].channels[channel].adlVibrato[Int(lsbReg - 8)] = value
        }
        let rawController: UInt8 =
            if let delta { delta > 0 ? 96 : 97 } else { msb ? 6 : 38 }
        if catalog, delta == nil, configs[port].caps.contains(.nativeSynthParameters) {
            let data =
                UInt16(ports[port].channels[channel].controllers[6]) << 7
                | UInt16(ports[port].channels[channel].controllers[38])
            if msbReg == 120, lsbReg < 100 {
                // SF2 NRPN: Data LSB alone does nothing; Data MSB (after LSB) applies.
                if msb {
                    let gen = ports[port].channels[channel].sf2Select
                    if gen < 60 {
                        ports[port].channels[channel].sf2Generators[Int(gen)] = data
                        ports[port].channels[channel].sf2Set |= 1 << UInt64(gen)
                        output.appendEvent(
                            port: UInt8(port), channel: UInt8(channel),
                            event: .sf2Generator(gen: UInt8(gen), data: data))
                    }
                    ports[port].channels[channel].sf2Select = 0
                }
                return
            }
            if msbReg == 127 {
                // AWE32 NRPN: either data byte triggers it (LSB-only files exist).
                if lsbReg <= 26 {
                    ports[port].channels[channel].aweData[Int(lsbReg)] = data
                    ports[port].channels[channel].aweSet |= 1 << UInt32(lsbReg)
                    output.appendEvent(
                        port: UInt8(port), channel: UInt8(channel),
                        event: .awe32Parameter(gen: lsbReg, data: data))
                }
                return
            }
        }
        // Melodic NRPN 01 xx (catalog)：GS 顫音 01 08/09/0A 轉 CC76/77/78（上游
        // fluid_synth.c，synth.midi-bank-select 預設 gs）；GS 濾波／包絡
        // 01 20/21/63/64/66 轉成同義的 CC74/71/73/75/72（Data MSB 同為 64＝中心），
        // 由後端換成 generator 偏移。其餘 01 xx 忽略。寫入 controllers[] 讓 Chase
        // 以一般 CC 還原。
        if msbReg == 0x01, catalog {
            if delta == nil, msb, let cc = gsMelodicNRPNCC(lsbReg) {
                ports[port].channels[channel].controllers[Int(cc)] = value
                forwardCC(port: port, channel: channel, controller: cc, value: value, into: &output)
            }
            return
        }
        // Drum NRPN (MSB 14-1F per XG; GS uses the 18/19/1A/1C subset).
        if msbReg >= 0x14, msbReg <= 0x1F {
            // Real devices ignore drum NRPN on melodic parts; mirror that.
            guard ports[port].channels[channel].isPercussion else {
                if !catalog {
                    forwardCC(
                        port: port, channel: channel, controller: rawController,
                        value: delta == nil ? value : 0, into: &output
                    )
                }
                return
            }
            processDrumNRPN(
                port: port, channel: channel, msb: msbReg, key: lsbReg, dataMSB: msb, value: value,
                delta: delta, into: &output
            )
            return
        }
        // Anything else: catalog consumes, native forwards.
        if !catalog {
            forwardCC(
                port: port, channel: channel, controller: rawController,
                value: delta == nil ? value : 0, into: &output
            )
        }
    }

    private mutating func processDrumNRPN(
        port: Int, channel: Int, msb: UInt8, key: UInt8, dataMSB: Bool, value: UInt8, delta: Int?,
        into output: inout CompatOutput
    ) {
        let catalog = configs[port].caps.contains(.presetSelection)
        let rawController: UInt8 =
            if let delta { delta > 0 ? 96 : 97 } else { dataMSB ? 6 : 38 }
        guard let param = drumParameter(msb) else {
            // Defined-but-unsupported (1D/1E/1F): diagnose once.
            if catalog, Self.unsupportedDrumMSBs.contains(msb) {
                dedupEmit(
                    port: port, bit: Self.diagDrum, code: .unsupportedDrumKeyParameter,
                    into: &output)
            } else if !catalog {
                forwardCC(
                    port: port, channel: channel, controller: rawController,
                    value: delta == nil ? value : 0, into: &output
                )
            }
            return
        }
        // CC38 carries no drum value (value = CC6 only, §5.5).
        if delta == nil, !dataMSB {
            if !catalog {
                forwardCC(port: port, channel: channel, controller: 38, value: value, into: &output)
            }
            return
        }
        let resolved: UInt8 =
            if let delta {
                clamp7(
                    Int(ports[port].channels[channel].drumValue(key: key, parameter: param) ?? 64)
                        + delta)
            } else {
                value
            }
        ports[port].channels[channel].setDrumValue(key: key, parameter: param, value: resolved)
        if !catalog {
            forwardCC(
                port: port, channel: channel, controller: rawController,
                value: delta == nil ? value : 0, into: &output
            )
            return
        }
        // Pan value 0 (XG Random) is unsupported: keep default + diagnose.
        if param == .pan, resolved == 0 {
            dedupEmit(
                port: port, bit: Self.diagDrum, code: .unsupportedDrumKeyParameter, into: &output)
            return
        }
        if configs[port].caps.contains(.drumKeyParameters) {
            output.appendEvent(
                port: UInt8(port), channel: UInt8(channel),
                event: .drumKeyParameter(key: key, parameter: param, value: resolved)
            )
        } else {
            dedupEmit(
                port: port, bit: Self.diagDrum, code: .unsupportedDrumKeyParameter, into: &output)
        }
    }

    /// GS NRPN 01 xx → 同義 CC：顫音 08/09/0A → CC76/77/78（上游 fluid_synth.c 的
    /// nrpn2cc 對照）；濾波／包絡 20/21/63/64/66 → CC74/71/73/75/72。
    private func gsMelodicNRPNCC(_ lsb: UInt8) -> UInt8? {
        switch lsb {
        case 0x08: 76
        case 0x09: 77
        case 0x0A: 78
        case 0x20: 74
        case 0x21: 71
        case 0x63: 73
        case 0x64: 75
        case 0x66: 72
        default: nil
        }
    }

    private func drumParameter(_ msb: UInt8) -> DrumKeyParameter? {
        switch msb {
        case 0x14: .cutoff
        case 0x15: .resonance
        case 0x16: .attack
        case 0x17: .decay
        case 0x18: .pitchCoarse
        case 0x19: .pitchFine
        case 0x1A: .level
        case 0x1C: .pan
        default: nil
        }
    }

    // MARK: - Program change (catalog vs native split, §5.4.3)

    private mutating func processPC(
        port: Int, channel: Int, program: UInt8, into output: inout CompatOutput
    ) {
        ports[port].channels[channel].program = program
        if configs[port].caps.contains(.presetSelection) {
            processCatalogPC(port: port, channel: channel, program: program, into: &output)
            return
        }
        commitXGKitBank(port: port, channel: channel)
        ports[port].channels[channel].selection = .native(
            bankMSB: ports[port].channels[channel].bankMSB,
            bankLSB: ports[port].channels[channel].bankLSB,
            program: program
        )
        ports[port].channels[channel].lastFallback = nil
        output.appendEvent(
            port: UInt8(port), channel: UInt8(channel), event: .programChange(program)
        )
    }

    private mutating func commitXGKitBank(port: Int, channel: Int) {
        let msb = ports[port].channels[channel].bankMSB
        ports[port].channels[channel].xgKitBank =
            ports[port].activeStandard == .xg && (msb == 126 || msb == 127) ? msb : nil
    }

    private mutating func processCatalogPC(
        port: Int, channel: Int, program: UInt8, into output: inout CompatOutput
    ) {
        commitXGKitBank(port: port, channel: channel)
        let standard = ports[port].activeStandard
        let isDrum = ports[port].channels[channel].isDrum
        var queryProgram = program
        if standard == .mt32 {
            // Patch changes on the rhythm channel do nothing on an MT-32
            // (ScummVM-confirmed hardware behavior).
            if isDrum { return }
            queryProgram = mt32Mapper.gmProgram(mt32Program: program)
        }
        guard let catalog = configs[port].catalogs[standard] else {
            // Missing catalog (E19 guards with noSoundFont; unreachable in
            // practice): degrade to unresolved, never to piano.
            markUnresolved(
                port: port, channel: channel,
                reason: ports[port].channels[channel].isPercussion
                    ? .missingDrumPreset : .missingMelodicPreset,
                into: &output
            )
            return
        }
        let query = PresetQuery(
            standard: standard, cc0: ports[port].channels[channel].bankMSB,
            cc32: ports[port].channels[channel].bankLSB, program: queryProgram, isDrumPart: isDrum
        )
        let selection = resolver.select(query, in: catalog)
        if let reason = selection.unresolved {
            markUnresolved(port: port, channel: channel, reason: reason, into: &output)
            return
        }
        ports[port].channels[channel].unresolved = false
        ports[port].channels[channel].selection = .catalog(
            source: selection.source, bank: UInt16(selection.bank), program: selection.program
        )
        if let kind = selection.fallbackKind {
            ports[port].channels[channel].lastFallback = PresetFallbackInfo(
                kind: kind, requestedCC0: selection.requestedCC0,
                requestedCC32: selection.requestedCC32,
                requestedProgram: selection.requestedProgram,
                appliedBank: selection.bank, appliedProgram: selection.program
            )
        } else {
            ports[port].channels[channel].lastFallback = nil
        }
        output.appendEvent(
            port: UInt8(port), channel: UInt8(channel),
            event: .selectPreset(
                source: selection.source, bank: UInt16(selection.bank), program: selection.program
            )
        )
    }

    /// Edge-triggered unresolved: reports only on the resolved -> muted
    /// transition (staying muted is silent; the next success resumes).
    private mutating func markUnresolved(
        port: Int, channel: Int, reason: MissingPresetReason, into output: inout CompatOutput
    ) {
        ports[port].channels[channel].selection = .none
        ports[port].channels[channel].lastFallback = nil
        if !ports[port].channels[channel].unresolved {
            ports[port].channels[channel].unresolved = true
            output.diagnostic = reason.code
        }
    }

    // MARK: - SysEx (pre-decoded at load; RT applies)

    private mutating func processSysEx(
        port: Int, decoded: DecodedSysEx, handle: SysExHandle, into output: inout CompatOutput
    ) {
        switch decoded {
        case .reset(let marker):
            var effective = ports[port].lockedStandard ?? marker.standard
            if ports[port].lockedStandard == nil, let protected = ports[port].setupStandard,
                marker.standard != protected
            {
                effective = protected  // setup-window conflict: keep the pre-scan verdict
            }
            resetState(port: port, standard: effective, into: &output)
        case .gsRhythmPart(let channel, let isDrum, let map):
            ports[port].channels[Int(channel)].gsDrumMap = isDrum ? map : 0
            setDrum(
                port: port, channel: Int(channel), isDrum: isDrum, reselect: true, into: &output)
        case .xgPartMode(let channel, let mode):
            ports[port].channels[Int(channel)].xgPartMode = mode
            setDrum(
                port: port, channel: Int(channel), isDrum: mode.isDrum, reselect: true,
                into: &output)
        case .xgAssignableController(let channel, let second, let controller):
            let c = Int(channel)
            guard c < 16, controller <= 95 else { return }
            // A new assignment starts neutral until the new CC arrives. Keep
            // the ordinary CC state (e.g. volume) independent from AC reset.
            if second {
                guard ports[port].channels[c].ac2Controller != controller else { return }
                ports[port].channels[c].ac2Controller = controller
                ports[port].channels[c].ac2Value = 0
            } else {
                guard ports[port].channels[c].ac1Controller != controller else { return }
                ports[port].channels[c].ac1Controller = controller
                ports[port].channels[c].ac1Value = 0
            }
            refreshInserts(port: port, channel: c, sources: second ? 16 : 8, into: &output)
        case .xgPartPan(let channel, let value):
            processCC(port: port, channel: Int(channel), controller: 10, value: value, into: &output)
        case .partCoarseTuning(let channel, let semitones):
            ports[port].channels[Int(channel)].partKeyShift = semitones
            if configs[port].caps.contains(.presetSelection) {
                output.appendEvent(
                    port: UInt8(port), channel: channel,
                    event: .channelCoarseTuning(
                        semitones: ports[port].channels[Int(channel)].effectiveCoarseTuning))
            }
        case .masterVolume(let level):
            ports[port].masterVolume = level
            if configs[port].caps.contains(.masterVolume) {
                output.appendCall(.setMasterVolume(port: UInt8(port), gain: level))
            }
        // All Phase 1 backends declare masterVolume; missing = silent skip.
        case .masterFineTuning(let cents):
            ports[port].masterFineCents = cents
            emitMasterTuning(port: port, into: &output)
        case .masterCoarseTuning(let semitones):
            ports[port].masterCoarseSemitones = semitones
            emitMasterTuning(port: port, into: &output)
        case .insertion(let slot, let address, let value):
            guard slot < 5 else { return }
            ports[port].insertions[Int(slot)].apply(
                address: address, value: value, variation: slot == 2)
            if slot == 2 && (address < 0x56 || address >= 0x70) {
                syncVariation(port: port, into: &output)
            }
            publishInsertion(port: port, slot: slot, into: &output)
        case .effect(let macro):
            if case .xgVariationType(let msb, let lsb) = macro {
                let id = UInt16(msb) << 8 | UInt16(lsb ?? 0)
                if ports[port].insertions[2].type != id {
                    ports[port].insertions[2].apply(address: 0x40, value: msb, variation: true)
                    if let lsb {
                        ports[port].insertions[2].apply(address: 0x41, value: lsb, variation: true)
                    }
                }
                publishInsertion(port: port, slot: 2, into: &output)
            } else if case .xgWrite(0x41, let lsb) = macro {
                ports[port].insertions[2].apply(address: 0x41, value: lsb, variation: true)
                publishInsertion(port: port, slot: 2, into: &output)
            }
            processEffectMacro(port: port, macro: macro, into: &output)
        case .mtsPassthrough:
            if configs[port].caps.contains(.mtsTuning) {
                output.appendEvent(port: UInt8(port), channel: 0, event: .sysEx(handle))
            } else {
                dedupEmit(port: port, bit: Self.diagMTS, code: .mtsTuningUnsupported, into: &output)
            }
        case .scaleTuning(let channel, let tuning):
            ports[port].channels[Int(channel)].octaveTuning = tuning
            if configs[port].caps.contains(.octaveTuning) {
                output.appendCall(
                    .setOctaveTuning(
                        port: UInt8(port), channel: channel, tuning: tuning
                    ))
            } else {
                dedupEmit(
                    port: port, bit: Self.diagOctave, code: .octaveTuningUnsupported, into: &output)
            }
        case .hardwareDisplay(let display):
            output.display = display
            if configs[port].caps.contains(.rawSysEx), display.source == .mt32 {
                output.appendEvent(port: UInt8(port), channel: 0, event: .sysEx(handle))
            }
        case .mt32ChannelAssignment(let assignment):
            ports[port].mt32Assignment = assignment
            ports[port].mt32PartForChannel = mt32Mapper.partMap(assignment: assignment)
            // The device needs the actual DT1 (its own channel map), so raw
            // backends get the original bytes too (mirrors hardwareDisplay).
            if configs[port].caps.contains(.rawSysEx) {
                output.appendEvent(port: UInt8(port), channel: 0, event: .sysEx(handle))
            }
            if ports[port].activeStandard == .mt32 {
                for c in 0..<16 {
                    setDrum(
                        port: port, channel: c,
                        isDrum: ports[port].mt32PartForChannel[c] == 8, into: &output
                    )
                }
            }
        case .xgVariationConnection(let system):
            ports[port].variationSystem = system
            ports[port].effectParams.xg.system = system
            if system { ports[port].effectParams.xg.active = true }
            syncVariation(port: port, force: true, into: &output)
            ports[port].insertions[2].enabled = !system
            publishInsertion(port: port, slot: 2, into: &output)
        }
    }

    /// - Parameter reselect: GS Use For Rhythm Part／XG Part Mode 旗標實際翻轉時，
    ///   Catalog 後端依新旗標重跑已存的 Program（沒有則 0）的選音。對齊上游
    ///   fluid_synth.c（GS rhythm part 之後重選音色，否則舊的 bank/preset 會殘留）。
    ///   MT-32 頻道指派不走這條（上游沒有對應行為）。
    private mutating func setDrum(
        port: Int, channel: Int, isDrum: Bool, reselect: Bool = false,
        into output: inout CompatOutput
    ) {
        if ports[port].channels[channel].isDrum != isDrum {
            ports[port].channels[channel].isDrum = isDrum
            output.appendEvent(
                port: UInt8(port), channel: UInt8(channel), event: .setDrumChannel(isDrum)
            )
            if ports[port].channels[channel].partKeyShift != 0,
                configs[port].caps.contains(.presetSelection)
            {
                // Rhythm parts ignore Key Shift: re-evaluate on a part-type flip.
                output.appendEvent(
                    port: UInt8(port), channel: UInt8(channel),
                    event: .channelCoarseTuning(
                        semitones: ports[port].channels[channel].effectiveCoarseTuning))
            }
            if reselect, configs[port].caps.contains(.presetSelection) {
                processCatalogPC(
                    port: port, channel: channel,
                    program: ports[port].channels[channel].program ?? 0, into: &output
                )
            }
        }
    }

    private mutating func emitMasterTuning(port: Int, into output: inout CompatOutput) {
        if configs[port].caps.contains(.masterTuning) {
            output.appendCall(
                .setMasterTuning(
                    port: UInt8(port), coarseSemitones: ports[port].masterCoarseSemitones,
                    fineCents: ports[port].masterFineCents
                ))
        } else {
            dedupEmit(
                port: port, bit: Self.diagTuning, code: .masterTuningUnsupported, into: &output)
        }
    }

    /// One call per affected slot at most, even when a CC drives multiple sources.
    private mutating func refreshInserts(
        port: Int, channel: Int, sources: UInt8, into output: inout CompatOutput
    ) {
        guard configs[port].caps.contains(.insertionEffects) else { return }
        for slot in 0..<5 where slot != 2 {
            let state = ports[port].insertions[slot]
            guard state.part == channel, state.controlledParameterIndex != nil else { continue }
            for i in 0..<5 where sources & (1 << i) != 0 && state.depths[i] != 64 {
                publishInsertion(port: port, slot: UInt8(slot), into: &output)
                break
            }
        }
    }

    private mutating func publishInsertion(
        port: Int, slot: UInt8, into output: inout CompatOutput
    ) {
        let state = ports[port].insertionForDelivery(Int(slot))
        let supported = configs[port].caps.contains(.insertionEffects)
        // Always deliver OFF and unsupported changes to remove the previous DSP.
        if supported {
            output.appendCall(.setInsertion(port: UInt8(port), slot: slot, state: state))
        }
        let implemented = slot == 2 ? XGEffectTable.hasVariationDSP(state.type) : state.supportsDSP
        if !supported || (state.enabled && state.part < 16 && !implemented) {
            dedupEmit(port: port, bit: Self.diagInsertion, code: .unsupportedEffect, into: &output)
        }
    }

    private mutating func syncVariation(port: Int, force: Bool = false, into output: inout CompatOutput) {
        let state = ports[port].insertions[2]
        for i in 0..<16 { ports[port].effectParams.xg.variation.values[i] = state.parameters[i] }
        if (force || ports[port].variationSystem) && configs[port].caps.contains(.variationEffect) {
            output.appendCall(.setEffectParameters(port: UInt8(port), params: ports[port].effectParams))
        }
    }

    private mutating func processEffectMacro(
        port: Int, macro: EffectMacroEvent, into output: inout CompatOutput
    ) {
        let required: BackendCapabilities =
            switch macro {
            case .gsReverbMacro(let m), .gsReverbCharacter(let m):
                (m == 6 || m == 7) ? .variationEffect : .reverb
            case .gsReverbLevel:
                ports[port].effectParams.reverbType == .delay ? .variationEffect : .reverb
            case .gsReverbTime, .gsReverbDelayFeedback:
                .reverb
            case .gsChorusMacro(let m):
                (m == 6 || m == 7) ? .variationEffect : .chorus
            case .gsChorusLevel:
                .chorus
            case .xgEQ: .reverb
            case .xgWrite(let a, _): a < 32 ? .reverb : a < 64 ? .chorus : .variationEffect
            case .xgReverbType, .xgReverbReturn, .gm2ReverbType, .gm2ReverbTime:
                .reverb
            case .xgChorusType, .xgChorusReturn, .gm2ChorusType, .gm2ChorusModRate,
                .gm2ChorusModDepth:
                .chorus
            case .xgVariationType, .xgVariationReturn:
                .variationEffect
            }
        // Keep the preset even when the connection byte follows the parameters.
        if required == .variationEffect, macroNeedsSystem(macro),
            !ports[port].variationSystem
        {
            let (pending, diagnostic) = fxMapper.apply(macro, onto: ports[port].effectParams)
            // Keep incoming writes for the later system connection without
            // enabling the legacy CC94 bus during insertion or chase.
            ports[port].effectParams.xg = pending.xg
            if diagnostic == .xgVariationNotImplemented {
                reportPendingVariation(port, into: &output)
                return
            }
            if !configs[port].caps.contains(.insertionEffects) {
                dedupEmit(port: port, bit: Self.diagVariation, code: .unsupportedEffect, into: &output)
            }
            return
        }
        guard configs[port].caps.contains(required) else {
            dedupEmit(
                port: port, bit: diagBit(for: required), code: .unsupportedEffect, into: &output)
            return
        }
        let (params, code) = fxMapper.apply(macro, onto: ports[port].effectParams)
        ports[port].effectParams = params
        output.appendCall(.setEffectParameters(port: UInt8(port), params: params))
        if code == .xgVariationNotImplemented {
            reportPendingVariation(port, into: &output)
        } else if let code {
            dedupEmit(port: port, bit: diagBit(for: required), code: code, into: &output)
        }
    }

    private mutating func reportPendingVariation(_ port: Int, into output: inout CompatOutput) {
        if !ports[port].diagnosedPendingVariation {
            ports[port].diagnosedPendingVariation = true
            output.diagnostic = .xgVariationNotImplemented
        }
    }

    private func macroNeedsSystem(_ macro: EffectMacroEvent) -> Bool {
        switch macro {
        case .xgWrite(let a, _): a >= 64
        case .xgVariationType, .xgVariationReturn: true
        default: false
        }
    }

    private func diagBit(for caps: BackendCapabilities) -> UInt8 {
        if caps == .reverb { return Self.diagReverb }
        if caps == .chorus { return Self.diagChorus }
        return Self.diagVariation
    }

    private mutating func dedupEmit(
        port: Int, bit: UInt8, code: DiagnosticCode, into output: inout CompatOutput
    ) {
        if ports[port].diagnosedCaps & bit == 0 {
            ports[port].diagnosedCaps |= bit
            output.diagnostic = code
        }
    }

    // MARK: - Reset (event-stream + load share one core)

    private mutating func resetState(
        port: Int, standard: MIDIStandard, into output: inout CompatOutput
    ) {
        ports[port].systemReset(standard: standard)
        output.appendCall(.reset(port: UInt8(port), standard: standard))
        for c in 0..<16 {
            output.appendEvent(
                port: UInt8(port), channel: UInt8(c),
                event: .setDrumChannel(ports[port].channels[c].isDrum)
            )
        }
    }

    /// Control-side reset (E19 load): same core as event-stream resets.
    public mutating func reset(port: UInt8, standard: MIDIStandard, into output: inout CompatOutput)
    {
        output.clear()
        guard Int(port) < ports.count else { return }
        resetState(port: Int(port), standard: standard, into: &output)
    }

    // MARK: - Control-side access

    /// Catalog preset a channel falls back to when no Program Change has
    /// happened (Program 0 of the locked standard, drum kit 0 on drum parts).
    /// Control-side only (Chase seek/fold); nil when the port has no catalog
    /// or the SoundFont lacks the preset (caller skips, never guesses).
    public func defaultCatalogSelection(
        port: UInt8, isDrum: Bool
    ) -> (source: PresetSourceID, bank: UInt16, program: UInt8)? {
        let index = Int(port)
        guard index < ports.count, configs[index].caps.contains(.presetSelection) else {
            return nil
        }
        let standard = ports[index].activeStandard
        guard let catalog = configs[index].catalogs[standard] else { return nil }
        let selection = resolver.select(
            PresetQuery(standard: standard, program: 0, isDrumPart: isDrum), in: catalog
        )
        guard selection.unresolved == nil else { return nil }
        return (selection.source, UInt16(selection.bank), selection.program)
    }

    public func channelState(port: UInt8, channel: UInt8) -> ChannelState? {
        guard Int(port) < ports.count, channel < 16 else { return nil }
        return ports[Int(port)].channels[Int(channel)]
    }

    /// nil leaves the note alone. 255 reserves a skipped slot in the sequencer.
    package func generalUserDrumKey(port: UInt8, channel: UInt8, note: UInt8) -> UInt8? {
        let i = Int(port), j = Int(channel)
        guard i < ports.count, j < 16, note < 128, ports[i].activeStandard == .xg,
            ports[i].channels[j].isPercussion, configs[i].caps.contains(.presetSelection),
            case .catalog(_, 128, _) = ports[i].channels[j].selection,
            configs[i].catalogs[.xg]?.generalUserOnly == true,
            let kit = GeneralUserMap.kit(
                ports[i].channels[j].xgKitBank, ports[i].channels[j].program ?? 0)
        else { return nil }
        return GeneralUserMap.notes[kit * 128 + Int(note)]
    }

    public func portState(port: UInt8) -> PortState? {
        guard Int(port) < ports.count else { return nil }
        return ports[Int(port)]
    }

    /// Rewires a port's backend (E19 `setBackend` support): swaps caps and
    /// catalogs, re-arms capability diagnostics for the new backend.
    public mutating func setBackendCaps(
        port: UInt8, caps: BackendCapabilities, catalogs: [MIDIStandard: PresetCatalog]
    ) {
        guard Int(port) < ports.count else { return }
        configs[Int(port)].caps = caps
        configs[Int(port)].catalogs = catalogs
        ports[Int(port)].diagnosedCaps = 0
    }

    /// Chase：MTS 八度調律（08 08/09）會把遮罩內頻道接回 0/0 表（FluidSynth 行為，
    /// 頻道 0–15 即 Port 0）。只更新狀態；之後的 RPN 0/3 選表仍依序覆寫。
    public mutating func activateDefaultTuning(channelMask: UInt16) {
        guard let first = configs.first, first.caps.contains(.nativeSynthParameters),
            !ports.isEmpty
        else { return }
        for channel in 0..<16 where channelMask & (1 << channel) != 0 {
            ports[0].channels[channel].tuningBank = 0
            ports[0].channels[channel].tuningProgram = 0
        }
    }

    /// Chase: a Note On before the target closed this port's setup window
    /// (Chase replay skips notes, so it signals the window end explicitly).
    public mutating func closeSetupWindow(port: UInt8) {
        guard Int(port) < ports.count else { return }
        ports[Int(port)].setupStandard = nil
    }

    /// Locks a port to a standard (E19 override): event-stream resets clear
    /// sound but keep this profile.
    public mutating func setLockedStandard(port: UInt8, standard: MIDIStandard?) {
        guard Int(port) < ports.count else { return }
        ports[Int(port)].lockedStandard = standard
    }

    /// Control-side state adoption (seek/Chase preparation): E19 calls this
    /// on a scratch engine, then `exchangeStorage` to go live (never adopt
    /// directly on the render loop: the struct assign would share buffers
    /// and copy-on-write on the audio thread).
    public mutating func adoptPorts(_ ports: [PortState]) {
        precondition(ports.count == self.ports.count, "port count mismatch")
        self.ports = ports
    }
}
