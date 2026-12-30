// SPDX-License-Identifier: GPL-3.0-or-later
// Backend construction behind an injectable factory: the engine holds one
// `BackendFactory` (live by default) instead of threading test emulator
// overrides through every load path. Tests inject a factory carrying a
// fake MT-32 emulator; production never does.

import Foundation
import MidiBackends
import MidiCompat
import MidiEngineCore

/// One backend build's inputs (control-side only; never reaches the RT path).
struct BackendBuildContext: Sendable {
    var arena: PayloadArena?
    var requiresGM2 = false
    var stackPaths: [String] = []
    var dls: Data?
    var auUnit: AudioUnitSelection = .default
    var mt32ROMDirectory: URL?
    var mt32MachineID: String?
    var mt32ROMSetOverride: MT32ROMSet?
    /// Per-song exact emu88 model (LoadOptions.playbackSource
    /// "emu88:<key>"); nil follows the global RolandROMModel selection.
    var emu88ModelID: String? = nil
    // Backend switches and ROM replacements are live; export opts out at preparation.
    var accelerateMT32LoopRestore = true
    /// User-selected WOPL bank for ymf262 (nil = bundled DMXOPL
    /// builtin, ymfmidi model; a selected file keeps the AIL model).
    var oplBankPath: String? = nil
    /// OPL3 synthesis mode for ymf262 (default `.professional`).
    var oplMode: OPL3Mode = .professional
    /// FluidSynth options (default `.default`).
    var fluidOptions: FluidSynthOptions = .default
}

/// A built + configured backend, ready to go live on the control side.
struct BuiltBackend: Sendable {
    var backend: any AudioSynthBackend
    var catalogs: [PresetSourceID: PresetCatalog]
    /// The ROM set an MT32Backend actually loaded (nil for other backends).
    var mt32ROMSet: MT32ROMSet?
    /// The backend that was actually built. A ymf262 custom-bank load
    /// failure sets `fmNotice` (bankUnreadable); there is no fallback.
    var resolvedID: BackendID
    var fmNotice: EngineMessage?
}

/// Builds backends on demand. Internal on purpose: the public engine
/// surface only ever sees the live factory.
protocol BackendFactory: Sendable {
    /// True when an injected MT-32 emulator stands in for the real lib
    /// (automatic resolution then accepts MT-32 without ROM files).
    var hasInjectedMT32Emulator: Bool { get }
    var emu88Available: Bool { get }
    var emu88SupportsGM2: Bool { get }
    func build(_ target: BackendID, context: BackendBuildContext) throws -> BuiltBackend
}

extension BackendFactory {
    // Existing injected factories do not depend on ROMs installed on the host.
    var emu88Available: Bool { false }
    var emu88SupportsGM2: Bool { false }

    /// Called only after automatic OPNA, XG and MT-32 selection. Their missing-ROM
    /// fallback and unrecognized files must not be mistaken for GM/GS requests.
    func automaticGMGSBackend(
        detected: Set<MIDIStandard>, locked: MIDIStandard?, profile: SoundFontProfile,
        explicit: [String]?, embeddedDLS: Bool
    ) -> BackendID {
        let standards = locked.map { Set([$0]) } ?? detected
        guard !detected.isEmpty, standards.isSubset(of: [.gm1, .gm2, .gs]),
            explicit == nil, !embeddedDLS,
            profile.defaultStack.isEmpty || profile.isDefaultStack,
            standards.allSatisfy({ profile.perStandard[$0] == nil }), emu88Available,
            !standards.contains(.gm2) || emu88SupportsGM2
        else { return .fluidsynth }
        return .emu88
    }

    /// Configure and preload the candidate before resolving any FluidSynth stacks.
    /// On failure the caller runs the normal FluidSynth path, including reuse,
    /// catalog selection, preset pinning and reporting. Never persist the fallback.
    func buildEmu88Candidate(
        _ selection: BackendSelection, target: inout BackendID, arena: PayloadArena,
        sourcePortCount: Int, requiresGM2: Bool, emu88ModelID: String? = nil,
        preload: (Emu88Backend) throws -> Void
    ) throws -> BuiltBackend? {
        guard target == .emu88 else { return nil }
        do {
            let built = try build(
                .emu88,
                context: BackendBuildContext(
                    arena: arena, requiresGM2: requiresGM2, emu88ModelID: emu88ModelID))
            // Firmware sees the original port numbers during preload. Folding
            // only the later events would initialize a different port.
            guard sourcePortCount <= built.backend.supportedPortCount else {
                throw EngineError.backendInitFailed("88emu: insufficient MIDI ports")
            }
            if let backend = built.backend as? Emu88Backend { try preload(backend) }
            return built
        } catch is CancellationError {
            throw CancellationError()
        } catch EngineError.cancelled {
            throw EngineError.cancelled
        } catch {
            guard selection == .automatic else { throw error }
            target = .fluidsynth
            return nil
        }
    }
}

/// The production factory. Carries the optional test emulator pair: a
/// fixed instance, or a per-build maker (rollback tests need independent
/// emulators per candidate).
struct LiveBackendFactory: BackendFactory {
    var mt32Emulator: (any MT32Emulator)?
    var mt32EmulatorFactory: (@Sendable () -> any MT32Emulator)?

    init(
        mt32Emulator: (any MT32Emulator)? = nil,
        mt32EmulatorFactory: (@Sendable () -> any MT32Emulator)? = nil
    ) {
        self.mt32Emulator = mt32Emulator
        self.mt32EmulatorFactory = mt32EmulatorFactory
    }

    var emu88Available: Bool { Emu88Backend.available }
    var emu88SupportsGM2: Bool { Emu88Backend.supportsGM2 }

    var hasInjectedMT32Emulator: Bool {
        mt32Emulator != nil || mt32EmulatorFactory != nil
    }

    func build(_ target: BackendID, context: BackendBuildContext) throws -> BuiltBackend {
        switch target {
        case .emu88:
            let backend = Emu88Backend(
                requiresGM2: context.requiresGM2, fixedModelID: context.emu88ModelID)
            backend.setActiveArena(context.arena)
            try backend.configure(sampleRate: 48_000)
            return BuiltBackend(
                backend: backend, catalogs: [:], mt32ROMSet: nil,
                resolvedID: .emu88, fmNotice: nil)
        case .fluidsynth:
            let backend = FluidSynthBackend(options: context.fluidOptions)
            // §5：App 一律走動態取樣載入（載歌時先 pin 歌用到的 preset）。
            // 環境變數僅供離線位元比對／診斷強制回靜態，預設為動態。
            let dynamic =
                ProcessInfo.processInfo.environment["MIDI_PLAYER_DYNAMIC_SF"] != "0"
            try backend.configure(
                sampleRate: 48_000, dynamicSampleLoading: dynamic)
            var catalogs = try backend.loadSoundFontStack(context.stackPaths)
            if let dls = context.dls, !dls.isEmpty {
                if let loaded = try backend.loadMemoryDLS(dls) {
                    catalogs[loaded.source] = loaded.catalog
                }
            }
            return BuiltBackend(
                backend: backend, catalogs: catalogs, mt32ROMSet: nil,
                resolvedID: .fluidsynth, fmNotice: nil)
        case .mt32:
            let emulator = mt32EmulatorFactory?() ?? mt32Emulator
            // Clean DAC: Accurate emulates the hardware's digital overflow, which
            // wraps (full-scale pops) on loud notes — 30000 @1:52 (ch4 bass, vel 126).
            let backend = MT32Backend(
                emulator: emulator, dacMode: .clean,
                accelerateLoopRestore: context.accelerateMT32LoopRestore)
            let set: MT32ROMSet
            if let mt32ROMSetOverride = context.mt32ROMSetOverride {
                set = mt32ROMSetOverride
            } else if emulator != nil {
                // Fake-emulator tests need no copyrighted bytes; use a real
                // set when one happens to resolve so reports stay honest.
                if let resolved = try? MT32ROMCoordinator.resolveMT32ROMSet(
                    directory: context.mt32ROMDirectory, machineID: context.mt32MachineID)
                {
                    set = resolved
                } else {
                    set = MT32ROMCoordinator.syntheticMT32Set(
                        directory: context.mt32ROMDirectory, machineID: context.mt32MachineID)
                }
            } else {
                set = try MT32ROMCoordinator.resolveMT32ROMSet(
                    directory: context.mt32ROMDirectory, machineID: context.mt32MachineID)
            }
            try backend.loadROMs(set)
            try backend.configure(sampleRate: 48_000)
            return BuiltBackend(
                backend: backend, catalogs: [:], mt32ROMSet: set,
                resolvedID: .mt32, fmNotice: nil)
        case .ymf262:
            // No fallback: build failure throws.
            let backend = YMF262Backend(original: context.oplMode == .original)
            var loadNotice: EngineMessage?
            if let path = context.oplBankPath, !path.isEmpty {
                do {
                    try backend.loadBankFile(path: path)
                } catch {
                    loadNotice = .bankUnreadable(path)
                }
            }
            try backend.configure(sampleRate: 48_000)
            return BuiltBackend(
                backend: backend, catalogs: [:], mt32ROMSet: nil,
                resolvedID: .ymf262, fmNotice: loadNotice)
        case .mu2000:
            return BuiltBackend(
                backend: MU2000Backend(), catalogs: [:], mt32ROMSet: nil,
                resolvedID: .mu2000, fmNotice: nil)
        case .opna:
            let backend = OPNABackend()
            try backend.configure(sampleRate: 48_000)
            return BuiltBackend(
                backend: backend, catalogs: [:], mt32ROMSet: nil,
                resolvedID: .opna, fmNotice: nil)
        case .audiounit:
            let backend = AudioUnitBackend(selection: context.auUnit)
            try backend.configure(sampleRate: 48_000)
            return BuiltBackend(
                backend: backend, catalogs: [:], mt32ROMSet: nil,
                resolvedID: .audiounit, fmNotice: nil)
        case .coremidi:
            throw EngineError.backendInitFailed("CoreMIDI backend is Phase 2 (P2-01)")
        }
    }
}
