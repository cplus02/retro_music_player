// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import MidiCompat
import MidiEngineCore
import MidiSequencer

/// GS/GM Sound Canvas devices only. LA uses its own pacer; XG stays on MU-2000.
public enum RolandROMs {
    public static let models = [
        "sc88pro", "sc8850", "sc8820", "sc880", "sc88", "sc88vl",
        "sc55mkii", "sc55", "sc55st", "sc155", "sc155mkii", "scb55", "cm300scc1", "scc1a",
        "sk88pro", "vegspro",
    ]
    public static func name(_ key: String) -> String { Emu88Synth.modelName(key) ?? key }
    public static func scan(_ directory: URL) -> [String] {
        Emu88Synth.available(in: directory, keys: models)
    }
    static var directory: URL? {
        let path =
            ProcessInfo.processInfo.environment["MIDI_PLAYER_ROLAND_ROM"]
            ?? UserDefaults.standard.string(forKey: "RolandROMDirectory")
        guard let path, path.hasPrefix("/"), path != "/" else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    /// Models able to render a GM2 song (the gm2 filter in `resolve`).
    package static func supportsGM2(_ key: String) -> Bool {
        key == "sc8850" || key == "sc8820"
    }

    static func resolve(_ keys: [String], preferred: String, gm2: Bool) -> String? {
        models.first { key in
            keys.contains(key) && (preferred.isEmpty || preferred == key)
                && (!gm2 || supportsGM2(key))
        }
    }
    static func selected(_ directory: URL, gm2: Bool) -> String? {
        let preferred =
            ProcessInfo.processInfo.environment["MIDI_PLAYER_ROLAND_MODEL"] ?? UserDefaults.standard
            .string(forKey: "RolandROMModel") ?? ""
        return resolve(scan(directory), preferred: preferred, gm2: gm2)
    }
}

public final class Emu88Backend: AudioSynthBackend, ArenaConsumingBackend, @unchecked Sendable {
    public static var available: Bool {
        RolandROMs.directory.flatMap { RolandROMs.selected($0, gm2: false) } != nil
    }
    public static var supportsGM2: Bool {
        RolandROMs.directory.flatMap { RolandROMs.selected($0, gm2: true) } != nil
    }
    public let id = "emu88"
    public var displayName: String { synth?.name ?? "Roland Sound Canvas" }
    public var supportedPortCount: Int { synth?.portCount ?? 1 }
    public let capabilities: BackendCapabilities = [.rawSysEx, .nativeSustainPedal, .firmwareSysEx]
    public private(set) var sampleRate: Double = 48000
    public private(set) var listeningTrimDB: Float = 0
    private let requiresGM2: Bool
    /// Per-song exact model (LoadOptions.playbackSource "emu88:<key>");
    /// nil follows the user's global RolandROMModel selection.
    private let fixedModelID: String?
    private var synth: Emu88Synth?
    /// The device key actually booted (nil before `configure`).
    package var modelID: String? { synth?.deviceKey }
    private var arena: PayloadArena?
    private let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
    public init(requiresGM2: Bool = false, fixedModelID: String? = nil) {
        self.requiresGM2 = requiresGM2
        self.fixedModelID = fixedModelID
    }
    deinit { buffer.deallocate() }
    public func setActiveArena(_ arena: PayloadArena?) { self.arena = arena }
    public func configure(sampleRate: Double) throws {
        // An exact per-song model is never traded for another available
        // model: unavailable (or GM2-incompatible) throws romUnavailable.
        if let fixedModelID {
            guard let directory = RolandROMs.directory,
                let key = RolandROMs.resolve(
                    RolandROMs.scan(directory), preferred: fixedModelID, gm2: requiresGM2)
            else { throw EngineError.romUnavailable }
            try configure(directory: directory, key: key, sampleRate: sampleRate)
            return
        }
        guard let directory = RolandROMs.directory,
            let key = RolandROMs.selected(directory, gm2: requiresGM2)
        else { throw EngineError.romUnavailable }
        try configure(directory: directory, key: key, sampleRate: sampleRate)
    }

    /// Boot a clean context without re-reading the user's current model selection.
    package func freshCandidate() throws -> Emu88Backend {
        guard let synth else { throw EngineError.romUnavailable }
        let candidate = Emu88Backend(requiresGM2: requiresGM2, fixedModelID: fixedModelID)
        try candidate.configure(directory: synth.directory, key: synth.deviceKey, sampleRate: sampleRate)
        return candidate
    }

    private func configure(directory: URL, key: String, sampleRate: Double) throws {
        synth = try Emu88Synth(directory: directory, deviceKey: key, sampleRate: sampleRate)
        self.sampleRate = sampleRate
        // Fixed listening-only trims from output_level.mid. Unmeasured devices stay at unity.
        listeningTrimDB =
            switch key {
            case "sc88pro": 2.7
            case "sc88": 3.5
            case "sc88vl": 3.4
            case "sc55mkii": 4.8
            case "sc155mkii": 4.9
            case "sc8850": 4.4
            default: 0
            }
    }

    /// Only the leading SysEx run is movable. Never move a write ahead of a program or CC.
    public static func setupOffsets(_ song: PreparedSong) -> Set<UInt32> {
        var offsets = Set<UInt32>()
        guard let segment = song.segments.first else { return offsets }
        for item in segment.events {
            let event = item.event
            if event.kind == .meta { continue }
            guard event.kind == .sysEx, let slice = event.payloadSlice else { break }
            offsets.insert(slice.offset)
        }
        return offsets
    }
    /// Initial auto-selection limits the total setup cost so it can fall back.
    /// Once SC is selected, rewind must accept a long setup one packet at a time.
    public func preload(song: PreparedSong, arena: PayloadArena, forRestore: Bool = false) throws {
        guard synth != nil, let segment = song.segments.first else { return }
        let offsets = Self.setupOffsets(song)
        var remaining = Int(sampleRate * 30)
        for item in segment.events {
            let event = item.event
            if event.kind == .meta { continue }
            guard let slice = event.payloadSlice, offsets.contains(slice.offset) else { break }
            let used = try sendSetup(SysExHandle(slice: slice), port: event.port, arena: arena,
                                     frameLimit: remaining)
            if !forRestore { remaining -= used }
        }
    }

    /// Stream directly from the original schedule. firmwarePacket is present only
    /// once per physical packet and excludes synthetic resets and preloaded writes.
    package static func visitRestoreMessages(
        _ stream: [ScheduledEvent], before tick: UInt32,
        short: (UInt32, UInt8, Int) throws -> Void,
        packet: (SysExHandle, UInt8) throws -> Void
    ) throws {
        for (index, item) in stream.enumerated() {
            if item.tick >= tick { break }
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            switch item.input {
            case .sysEx(let port, _, _), .sysExRaw(let port, _):
                if let handle = item.firmwarePacket { try packet(handle, port) }
            case .voice(let event):
                let status: UInt8
                switch event.kind {
                case .polyPressure: status = 0xa0
                case .controlChange: status = 0xb0
                case .programChange: status = 0xc0
                case .channelPressure: status = 0xd0
                case .pitchBend: status = 0xe0
                default: continue
                }
                let length = status == 0xc0 || status == 0xd0 ? 2 : 3
                let packed = UInt32(status | event.channel) | UInt32(event.data1) << 8
                    | (length == 3 ? UInt32(event.data2) << 16 : 0)
                try short(packed, event.port, length)
            }
        }
    }

    /// Exclusive control-side candidate only. Drain each write before the next.
    /// Bound an individual packet, not the entire history of a long performance.
    package func restorePackets(_ stream: [ScheduledEvent], before tick: UInt32, arena: PayloadArena) throws {
        guard let synth else { throw EngineError.romUnavailable }
        try Self.visitRestoreMessages(stream, before: tick) { packed, port, length in
            let frames = Int(ceil(Double(length) * sampleRate / 3125))
            guard Int(port) < synth.portCount else {
                throw EngineError.backendInitFailed("88emu restore exceeds device limits")
            }
            synth.message(packed, port: port)
            synth.discard(frames: frames)
        } packet: { handle, port in
            _ = try sendSetup(handle, port: port, arena: arena, frameLimit: Int(sampleRate * 30))
        }
    }

    private func sendSetup(_ handle: SysExHandle, port: UInt8, arena: PayloadArena,
                           frameLimit: Int) throws -> Int {
        guard let synth else { throw EngineError.romUnavailable }
        try Task.checkCancellation()
        let bytes = arena[handle.slice]
        let delay = ResetMarker.classify(bytes) == nil ? 0.005 : 0.2
        let frames = Int((Double(bytes.count) / 3125 + delay) * sampleRate)
        guard frames <= frameLimit, Int(port) < supportedPortCount else {
            throw EngineError.backendInitFailed("88emu setup exceeds device limits")
        }
        bytes.withUnsafeBufferPointer { synth.sysex($0, port: port) }
        synth.discard(frames: frames)
        return frames
    }
    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        guard let synth else { return }
        for e in events {
            let status: UInt8
            let a: UInt8
            let b: UInt8
            switch e.event {
            case .noteOn(let n, let v): (status, a, b) = (0x90, n, v)
            case .noteOff(let n, let v): (status, a, b) = (0x80, n, v)
            case .controlChange(let n, let v): (status, a, b) = (0xb0, n, v)
            case .programChange(let p): (status, a, b) = (0xc0, p, 0)
            case .pitchBend(let v): (status, a, b) = (0xe0, UInt8(v & 127), UInt8((v >> 7) & 127))
            case .channelPressure(let p): (status, a, b) = (0xd0, p, 0)
            case .polyPressure(let n, let v): (status, a, b) = (0xa0, n, v)
            case .sysEx(let handle):
                arena?[handle.slice].withUnsafeBufferPointer { synth.sysex($0, port: e.port) }
                continue
            default: continue
            }
            synth.message(
                UInt32(status | e.channel) | UInt32(a) << 8 | UInt32(b) << 16, port: e.port)
        }
    }
    public func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int
    ) {
        var pos = 0
        while pos < frameCount {
            let n = min(1024, frameCount - pos)
            if let synth {
                synth.render(buffer, frames: n)
            } else {
                buffer.initialize(repeating: 0, count: n * 2)
            }
            for i in 0..<n {
                left[pos + i] = buffer[2 * i]
                right[pos + i] = buffer[2 * i + 1]
            }
            pos += n
        }
    }
    private func stop(_ port: UInt8?, cc: UInt32) {
        for p in 0..<supportedPortCount where port == nil || port == UInt8(p) {
            for ch in 0..<16 { synth?.message(0xb0 | UInt32(ch) | cc << 8, port: UInt8(p)) }
        }
    }
    public func allNotesOff(port: UInt8?) { stop(port, cc: 123) }
    public func allSoundOff(port: UInt8?) {
        stop(port, cc: 64)
        stop(port, cc: 120)
    }
    public func resetFirmwareForLoop() { synth?.resetDevice() }
    public func firmwareSettleSeconds(for packet: SysExHandle) -> Double {
        guard let arena else { return 0.2 }
        return ResetMarker.classify(arena[packet.slice]) == nil ? 0.005 : 0.2
    }

    // Reset, master volume, tuning and FX arrive as original packets, never as ProFX.
    public func reset(port: UInt8, standard: MIDIStandard) {}
    public func setMasterVolume(port: UInt8, _ linearGain: Float) {}
    public func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {}
    public func setEffectParameters(port: UInt8, _ params: EffectParameters) {}
    public func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {}
}
