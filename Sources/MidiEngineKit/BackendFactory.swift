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
    var stackPaths: [String] = []
    var dls: Data?
    var auUnit: AudioUnitSelection = .default
    var mt32ROMDirectory: URL?
    var mt32MachineID: String?
    var mt32ROMSetOverride: MT32ROMSet?
    var oplChips: Int = 4
    var oplSmart: Float = 0
    var oplHonkyTrim: Bool = true
    var oplModTremoloTrim: Bool = true
    /// User-selected WOPL bank for ymf262 (nil = bundled fatman).
    var oplBankPath: String? = nil
}

/// A built + configured backend, ready to go live on the control side.
struct BuiltBackend: Sendable {
    var backend: any AudioSynthBackend
    var catalogs: [PresetSourceID: PresetCatalog]
    /// The ROM set an MT32Backend actually loaded (nil for other backends).
    var mt32ROMSet: MT32ROMSet?
    /// The backend that was actually built. OPL3 load failure resolves
    /// to libADLMIDI and sets `fmNotice`.
    var resolvedID: BackendID
    var fmNotice: EngineMessage?
}

/// Builds backends on demand. Internal on purpose: the public engine
/// surface only ever sees the live factory.
protocol BackendFactory: Sendable {
    /// True when an injected MT-32 emulator stands in for the real lib
    /// (automatic resolution then accepts MT-32 without ROM files).
    var hasInjectedMT32Emulator: Bool { get }
    func build(_ target: BackendID, context: BackendBuildContext) throws -> BuiltBackend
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

    var hasInjectedMT32Emulator: Bool {
        mt32Emulator != nil || mt32EmulatorFactory != nil
    }

    func build(_ target: BackendID, context: BackendBuildContext) throws -> BuiltBackend {
        switch target {
        case .fluidsynth:
            let backend = FluidSynthBackend(dryXGFallback: true)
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
            let backend = MT32Backend(emulator: emulator, dacMode: .clean)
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
        case .adlmidi:
            let backend = ADLMIDIBackend()
            try backend.configure(sampleRate: 48_000)
            return BuiltBackend(
                backend: backend, catalogs: [:], mt32ROMSet: nil,
                resolvedID: .adlmidi, fmNotice: nil)
        case .opl3:
            let made = OPL3Backend.make(
                sampleRate: 48_000, chips: context.oplChips, smart: context.oplSmart,
                honky: context.oplHonkyTrim, modTremolo: context.oplModTremoloTrim)
            return BuiltBackend(
                backend: made.backend, catalogs: [:], mt32ROMSet: nil,
                resolvedID: made.fellBack ? .adlmidi : .opl3,
                fmNotice: made.fellBack ? OPL3Backend.fallbackNotice : nil)
        case .ymf262:
            // No fallback: build failure throws (the .opl3 fallback to
            // libADLMIDI is legacy design WP3 removes).
            let backend = YMF262Backend()
            backend.setNumChips(context.oplChips)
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
            return BuiltBackend(backend: MU2000Backend(), catalogs: [:], mt32ROMSet: nil,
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
