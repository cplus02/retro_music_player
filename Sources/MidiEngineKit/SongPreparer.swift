// SPDX-License-Identifier: GPL-3.0-or-later
// Song preparation extracted from the engine facade: intake, prescan,
// timeline/stream building and candidate assembly. Everything here is
// synchronous control-side work over value inputs — no awaits, no actor,
// no executor; the engine actor keeps every piece of mutable state and
// every suspension point (prepare gate, load/commit/handoff sequences).

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer

/// Candidate engines rebuilt off-actor (standard relock / backend switch):
/// one shared shape instead of a local copy per call site.
struct RebuiltEngines: Sendable {
    var baseEngines: [[CompatEngine]]
    var keyframes: [[KeyframeIndex]]
}

/// Stateless song-preparation namespace (see file header).
enum SongPreparer {
    private static func readSong(at url: URL, budget: inout MemoryBudget) throws -> Data {
        // Entry pre-check: reserve the input BEFORE reading it, so an
        // over-budget file is refused without touching its bytes at all.
        // (Unstattable paths fall through — the read below reports those.)
        let statedSize =
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
        if let statedSize, statedSize >= 0 {
            try budget.reserve(statedSize, context: "song input")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw EngineError.fileReadFailed(url.lastPathComponent)
        }
        // The file may have grown between stat and read; cover the delta.
        try budget.reserve(max(0, data.count - (statedSize ?? 0)), context: "song input growth")
        return data
    }

    private static func sourceStandards(for selectedVerdicts: [[UInt8: PreScanResult.PortVerdict]])
        -> (segments: [[MIDIStandard]], opening: [MIDIStandard])
    {
        var maxPort = 0
        for verdicts in selectedVerdicts {
            for port in verdicts.keys {
                maxPort = max(maxPort, Int(port))
            }
        }
        let sourcePortCount = max(1, maxPort + 1)
        // Per-segment source standards: each selected segment keeps
        // its own table — never overwritten by another segment's verdicts.
        // Position-aligned with prepared.segments (single(i) narrows to one;
        // concatenate keeps all, in order).
        let perSegmentSource: [[MIDIStandard]] = selectedVerdicts.map { verdicts in
            var table = [MIDIStandard](repeating: .gm1, count: sourcePortCount)
            for (port, verdict) in verdicts where Int(port) < table.count {
                table[Int(port)] = verdict.standard
            }
            return table
        }
        // Opening table (routing structure, score reference, metadata): the
        // first selected segment's. Folding is capacity-based, so any table
        // builds the identical destination mapping.
        let standards =
            perSegmentSource.first
            ?? [MIDIStandard](repeating: .gm1, count: sourcePortCount)
        return (perSegmentSource, standards)
    }

    /// Initial selection considers the order of opening resets. A live backend
    /// switch has only the adopted tables, not the original scan verdicts.
    private static func initialBackend(
        _ selection: BackendSelection, lockedStandard: MIDIStandard?, isPlay5: Bool,
        selectedVerdicts: [[UInt8: PreScanResult.PortVerdict]], detectedMT32: Bool,
        romsAvailable: Bool, diagnostics: inout [Diagnostic]
    ) -> BackendID {
        // Manual standards (song override, then global lock) decide the
        // automatic engine too; only an explicit MT-32 choice asks for the
        // emulator. Without one, the detector decides as before.
        let wantsMT32 =
            lockedStandard == .mt32
            || (lockedStandard == nil && detectedMT32)
        let automaticMT32 = wantsMT32 && romsAvailable
        let target: BackendID
        switch selection {
        case .automatic:
            let xg =
                lockedStandard == .xg
                || (lockedStandard == nil && openingSelectsXG(selectedVerdicts: selectedVerdicts))
            if !isPlay5 && xg && MU2000Backend.available {
                target = .mu2000
            } else {
                target = isPlay5 ? .opna : (automaticMT32 ? .mt32 : .fluidsynth)
                if xg && !isPlay5 {
                    diagnostics.append(
                        Diagnostic(
                            severity: .warning, code: .mu2000ROMFallback,
                            engineMessage: .missingMU2000ROM
                        ))
                }
            }
        case .fixed(let id):
            target = id
        }
        if isPlay5, target != .opna {
            diagnostics.append(
                Diagnostic(
                    severity: .info, code: .play5Sequence,
                    engineMessage: .play5Converted(target.descriptor.nameKey)))
        }
        if selection == .automatic, !automaticMT32, wantsMT32 {
            diagnostics.append(
                Diagnostic(
                    severity: .warning, code: .mt32ROMFallback,
                    engineMessage: .missingROM
                ))
        }
        return target
    }

    /// Automatic XG route (policy B): every actual port verdict is XG,
    /// no port's last pre-first-note reset is non-XG (any earlier resets
    /// are inert — GM/GS→XG before playback routes, XG→GM does not), and
    /// no port switches to a non-XG standard after its first note.
    /// Ports without a pre-note reset follow their verdict (score or
    /// inherited); blank ports have no verdict and never block.
    /// Empty segments are neutral.
    static func openingSelectsXG(
        selectedVerdicts: [[UInt8: PreScanResult.PortVerdict]]
    ) -> Bool {
        var sawXG = false
        for verdicts in selectedVerdicts where !verdicts.isEmpty {
            for verdict in verdicts.values {
                if verdict.standard != .xg || verdict.hasPostNoteNonXGReset { return false }
                if let last = verdict.lastPreNoteReset, last != .xg { return false }
            }
            sawXG = true
        }
        return sawXG
    }

    /// Synchronous preparation pipeline behind the engine's async
    /// `prepare` wrapper (the gate await stays with the wrapper): intake,
    /// prescan, target/stack resolution, timeline + stream building and
    /// song assembly. Pure control-side work — no awaits, no actor state.
    static func prepareSong(
        url: URL, options: LoadOptions, selection: BackendSelection,
        lockedStandard: MIDIStandard?, generation: UInt64, profile: SoundFontProfile,
        liveBackends: [any AudioSynthBackend]?, liveIDs: [BackendID]?,
        liveStacks: [String]?, liveCatalogs: [PresetSourceID: PresetCatalog]?,
        liveDLS: Data?,
        mt32ROMDirectory: URL? = nil, mt32MachineID: String? = nil,
        mt32ExplicitROMOverride: Bool = false,
        backendFactory: any BackendFactory = LiveBackendFactory(),
        oplBankPath: String? = nil, oplMode: OPL3Mode = .professional,
        fluidOptions: FluidSynthOptions = .default,
        budgetLimit: Int? = nil
    ) throws -> ActiveSong {
        var budget = MemoryBudget(limit: budgetLimit ?? (1 << 30))
        let data = try readSong(at: url, budget: &budget)
        try Task.checkCancellation()
        let intake = try SongIntake.parse(
            data, budget: &budget, useEmbeddedDLS: options.useEmbeddedDLS)
        var diagnostics: [Diagnostic] = intake.diagnostics
        let file = intake.file
        let riffInfo = intake.riffInfo
        let embeddedDLS = intake.embeddedDLS
        // PC-98 `.M` sequences (PLAY5 / DK4) are not General MIDI: the shared
        // OPNA engine reproduces the YM2203 output, so automatic follows the
        // container. An explicit backend still wins and plays the converted notes.
        let isPlay5 = intake.container.isOPNA
        try Task.checkCancellation()
        let prescan = try PreScanner().scan(
            file, fileName: url.lastPathComponent, budget: &budget
        )
        diagnostics += prescan.diagnostics
        // Selected segments' verdicts (mode-aware; OOB single falls through —
        // ActiveNoteTracker throws invalidSequenceIndex below, which is the honest error).
        let selectedVerdicts: [[UInt8: PreScanResult.PortVerdict]]
        switch options.sequenceMode {
        case .single(let index):
            selectedVerdicts =
                (file.format == .type2 && index >= 0 && index < prescan.segments.count)
                ? [prescan.segments[index]] : prescan.segments
        case .concatenate:
            selectedVerdicts = prescan.segments
        }
        let (perSegmentSource, standards) = sourceStandards(for: selectedVerdicts)
        let sourcePortCount = standards.count
        // Standards that can actually sound during this load: initial
        // verdicts, a manual lock, and every reset marker in selected tracks.
        var usedStandards = Set(perSegmentSource.flatMap { $0 })
        var hasNotes = false
        let selectedTracks: [Int] =
            switch (file.format, options.sequenceMode) {
            case (.type2, .single(let index)): [index]
            default: Array(file.tracks.indices)
            }
        for trackIndex in selectedTracks where file.tracks.indices.contains(trackIndex) {
            for event in file.tracks[trackIndex].events {
                if event.kind == .noteOn, event.data2 > 0 { hasNotes = true }
                guard event.kind == .sysEx, let slice = event.payloadSlice,
                    let marker = ResetMarker.classify(file.arena[slice])
                else { continue }
                usedStandards.insert(marker.standard)
            }
        }
        if usedStandards.isEmpty { usedStandards.insert(.gm1) }
        let detectedStandards = hasNotes ? usedStandards : []
        if let locked = lockedStandard { usedStandards.insert(locked) }
        let hasFakeMT32 = backendFactory.hasInjectedMT32Emulator
        let detectedMT32 =
            !perSegmentSource.isEmpty
            && perSegmentSource.allSatisfy({ $0.allSatisfy({ $0 == .mt32 }) })
        let romsAvailable =
            hasFakeMT32
            || MT32ROMCoordinator.mt32ROMsAvailable(
                directory: mt32ROMDirectory, machineID: mt32MachineID)
        let initialFallbackDiagCount = diagnostics.count
        var target = initialBackend(
            selection, lockedStandard: lockedStandard, isPlay5: isPlay5,
            selectedVerdicts: selectedVerdicts, detectedMT32: detectedMT32,
            romsAvailable: romsAvailable, diagnostics: &diagnostics)
        if selection == .automatic, target == .fluidsynth {
            target = backendFactory.automaticGMGSBackend(
                detected: detectedStandards, locked: lockedStandard, profile: profile,
                explicit: options.soundFonts, embeddedDLS: embeddedDLS != nil)
        }
        // Per-song playbackSource override: computed only after the
        // original routing above, so an invalid/unavailable override can
        // fall back to exactly that routing. It never becomes a saved
        // global selection.
        let originalTarget = target
        let initialFallbackDiagRange = initialFallbackDiagCount..<diagnostics.count
        let playbackRequest = PlaybackSourceRequest.parse(options.playbackSource)
        let playbackRaw =
            options.playbackSource?.trimmingCharacters(in: .whitespacesAndNewlines)
        var playbackFellBack = false
        var playbackBackend: BackendID?
        var playbackModelID: String?
        var emu88ModelID: String?
        // True when playbackSource named emu88 (bare or exact model): the
        // candidate build then runs as .fixed so a failure falls back to
        // the original routing instead of the automatic fluidsynth swap.
        var emu88PlaybackAttempted = false
        var effectiveMT32MachineID = mt32MachineID
        func playbackFallbackDiagnostic(fallback: BackendID) -> Diagnostic {
            Diagnostic(
                severity: .warning, code: .playbackSourceFallback,
                message:
                    "playbackSource '\(playbackRaw ?? "")' is invalid or unavailable; "
                        + "using \(fallback.rawValue) routing"
            )
        }
        switch playbackRequest {
        case .none:
            break
        case .invalid:
            playbackFellBack = true
            diagnostics.append(playbackFallbackDiagnostic(fallback: originalTarget))
        case .backend(let id) where id != .coremidi:
            if id == .mt32 && !romsAvailable {
                playbackFellBack = true
                diagnostics.append(playbackFallbackDiagnostic(fallback: originalTarget))
            } else if id == .mu2000 && !MU2000Backend.available {
                playbackFellBack = true
                diagnostics.append(playbackFallbackDiagnostic(fallback: originalTarget))
            } else {
                target = id
                playbackBackend = id
                if id == .emu88 { emu88PlaybackAttempted = true }
            }
        case .backend:
            // .coremidi cannot build yet (Phase 2): treat as unavailable.
            playbackFellBack = true
            diagnostics.append(playbackFallbackDiagnostic(fallback: originalTarget))
        case .emu88(let model):
            target = .emu88
            emu88ModelID = model
            emu88PlaybackAttempted = true
            playbackBackend = .emu88
        case .mt32(let machine):
            if hasFakeMT32
                || MT32ROMCoordinator.mt32ROMsAvailable(
                    directory: mt32ROMDirectory, machineID: machine)
            {
                target = .mt32
                effectiveMT32MachineID = machine
                playbackBackend = .mt32
                playbackModelID = machine
            } else {
                playbackFellBack = true
                diagnostics.append(playbackFallbackDiagnostic(fallback: originalTarget))
            }
        }
        // Preload needs the configured model's port count. Commit its timeline and
        // budget only on success; a fallback may have a different port mapping.
        func timeline(_ routing: PortRouting, budget: inout MemoryBudget) throws -> PreparedSong {
            try PreparedSong.build(
                file: file, mode: options.sequenceMode, routing: routing, standards: standards,
                trimLeadingSilence: generation != 0 && options.trimLeadingSilence, budget: &budget)
        }
        var preloaded: PreparedSong?
        let emu88Preload: (Emu88Backend) throws -> Void = { backend in
            var candidateBudget = budget
            let candidateRouting = PortRouting.build(
                sourcePortCount: sourcePortCount, sourceStandards: standards,
                backends: [backend.supportedPortCount], policy: .fold)
            let candidate = try timeline(candidateRouting, budget: &candidateBudget)
            try backend.preload(song: candidate, arena: file.arena)
            preloaded = candidate
            budget = candidateBudget
        }
        let emu88RequiresGM2 =
            lockedStandard.map { $0 == .gm2 } ?? detectedStandards.contains(.gm2)
        let emu88: BuiltBackend?
        if emu88PlaybackAttempted {
            // Exact-model attempt: a failure must not silently become the
            // automatic fluidsynth fallback, so build as .fixed and fall
            // back to the original routing explicitly.
            do {
                let built = try backendFactory.buildEmu88Candidate(
                    .fixed(.emu88), target: &target, arena: file.arena,
                    sourcePortCount: sourcePortCount, requiresGM2: emu88RequiresGM2,
                    emu88ModelID: emu88ModelID, preload: emu88Preload)
                guard let built else { throw EngineError.romUnavailable }
                emu88 = built
                playbackModelID = emu88ModelID
            } catch is CancellationError {
                throw CancellationError()
            } catch EngineError.cancelled {
                throw EngineError.cancelled
            } catch {
                playbackFellBack = true
                playbackBackend = nil
                emu88ModelID = nil
                target = originalTarget
                emu88 = try backendFactory.buildEmu88Candidate(
                    selection, target: &target, arena: file.arena,
                    sourcePortCount: sourcePortCount, requiresGM2: emu88RequiresGM2,
                    preload: emu88Preload)
                diagnostics.append(playbackFallbackDiagnostic(fallback: target))
            }
        } else {
            emu88 = try backendFactory.buildEmu88Candidate(
                selection, target: &target, arena: file.arena,
                sourcePortCount: sourcePortCount, requiresGM2: emu88RequiresGM2,
                preload: emu88Preload)
        }
        // Effective stacks per standard: resolve once, reuse for the
        // backend load, per-standard catalogs and the UI report.
        let resolved: ResolvedSoundFontStacks
        if target == .fluidsynth {
            let resolution = try SoundFontManager.resolveSoundFontStacks(
                profile: profile, usedStandards: usedStandards,
                explicit: options.soundFonts, embeddedDLS: embeddedDLS != nil
            )
            resolved = resolution.stacks
            diagnostics += resolution.diagnostics
        } else {
            resolved = ResolvedSoundFontStacks(
                byStandard: [:], missingByStandard: [:], union: [], identities: [:]
            )
        }
        let wanted = resolved.union
        var backends: [any AudioSynthBackend]
        var catalogs: [PresetSourceID: PresetCatalog]
        var mt32ROMSet: MT32ROMSet?
        var liveID = target
        let liveFluidOptions = (liveBackends?.first as? FluidSynthBackend)?.options
        var reuseFluid =
            liveBackends != nil
            && shouldReuseFluid(
                target: target, liveIDs: liveIDs, liveStacks: liveStacks,
                liveCatalogs: liveCatalogs, liveDLS: liveDLS, wanted: wanted,
                candidateDLS: embeddedDLS,
                liveFluidOptions: liveFluidOptions,
                wantedFluidOptions: fluidOptions
            )
        if reuseFluid, let liveBackends, let liveCatalogs {
            backends = liveBackends
            // Stored tables — the live synth is NEVER touched from this
            // background task (concurrent fluid_synth_t calls with RT
            // render would race; MIDIPlayerEngine forbids it structurally).
            catalogs = liveCatalogs
        } else {
            let built = try emu88 ?? backendFactory.build(
                target,
                context: BackendBuildContext(
                    stackPaths: wanted, dls: embeddedDLS, auUnit: options.auUnit,
                    mt32ROMDirectory: mt32ROMDirectory, mt32MachineID: effectiveMT32MachineID,
                    emu88ModelID: emu88ModelID,
                    // renderOffline reserves generation zero. Its frozen frames
                    // are part of the output file, so keep their original timing.
                    accelerateMT32LoopRestore: generation != 0,
                    oplBankPath: oplBankPath, oplMode: oplMode,
                    fluidOptions: fluidOptions)
            )
            backends = [built.backend]
            catalogs = built.catalogs
            mt32ROMSet = built.mt32ROMSet
            liveID = built.resolvedID
            if let notice = built.fmNotice {
                diagnostics.append(
                    Diagnostic(severity: .warning, code: .fmBankUnreadable, engineMessage: notice))
            }
        }
        // Defensive refill for fresh backends only — never on the reused
        // live synth (see above; background + RT must not share it).
        if !reuseFluid, catalogs.isEmpty,
            let fluid = backends.first as? FluidSynthBackend
        {
            catalogs = (try? fluid.loadSoundFontStack(wanted)) ?? [:]
        }
        var catalogsByStandard = SoundFontManager.catalogsByStandard(
            resolved: resolved, catalogs: catalogs,
            dls: catalogs[FluidSynthBackend.memoryDLSSource],
            dlsOnTop: embeddedDLS != nil
        )
        if target != .fluidsynth, embeddedDLS != nil {
            // SPEC decision 10: embedded DLS is a FluidSynth-only stack
            // layer; other backends note and ignore it.
            diagnostics.append(
                Diagnostic(
                    severity: .info, code: .embeddedDLSIgnored,
                    engineMessage: .embeddedUnsupported(target.descriptor.nameKey)
                ))
        }
        try Task.checkCancellation()
        let routing = PortRouting.build(
            sourcePortCount: sourcePortCount, sourceStandards: standards,
            backends: backends.map { $0.supportedPortCount }, policy: .fold
        )
        diagnostics += routing.diagnostics
        // Destination initial standards per segment, for the RT switch
        // (SequencerEngine re-profiles at each Type 2 boundary) and per-segment streams.
        let perSegmentStandards: [[DestPortStandard]] = perSegmentSource.map {
            routing.initialStandards(for: $0)
        }
        var prepared = try preloaded ?? timeline(routing, budget: &budget)
        let originalSMF = file.format != .type2 && data.starts(with: "MThd".utf8) ? data : nil
        if let mu = backends.first as? MU2000Backend {
            try mu.prepare(prepared, file.arena, original: originalSMF, budget: &budget)
        }
        for segment in prepared.segments {
            diagnostics += segment.loopDiagnostics
        }
        // MTS 改寫需要可變 arena（CoW：無改寫時零拷貝；有改寫時 load 期拷貝一次）。
        var arena = file.arena
        // Loose MT-32 patch bank beside the song (same folder or its
        // original-syx/ subfolder): prepended to the first segment so it
        // takes the same silent-drive preload as embedded DT1 writes.
        // Injection is deliberately target-independent: a song the
        // prescan misidentifies still carries the bank in its events,
        // so manually switching the sound source to MT-32 later applies
        // it through the handoff preload. Non-MT-32 backends ignore
        // MT-32 DT1 writes exactly as they ignore embedded ones.
        let injection = injectMT32SyxBank(
            songURL: url, prepared: &prepared, arena: &arena, budget: &budget)
        diagnostics += injection.diagnostics
        let appliedSyxBankName = injection.appliedBankName
        let streams = try buildStreams(
            prepared: prepared, routing: routing, arena: &arena, budget: &budget,
            backendIDs: [liveID], segmentStandards: perSegmentStandards
        )
        try Task.checkCancellation()
        let concatenated = prepared.segments.flatMap { $0.events }
        let tracker = try ActiveNoteTracker.scan(
            events: concatenated, routing: routing, budget: &budget
        )
        // Per-segment base engines: each segment's keyframes replay
        // from its own standards (position-aligned with prepared.segments).
        var baseEngines: [[CompatEngine]] = perSegmentStandards.map { initials in
            var segRouting = routing
            segRouting.initialStandards = initials
            return buildEngines(
                backends: backends, catalogsByStandard: catalogsByStandard,
                routing: segRouting, lockedStandard: lockedStandard
            )
        }
        var keyframes: [[KeyframeIndex]] = []
        for (position, segment) in prepared.segments.enumerated() {
            var perEngine: [KeyframeIndex] = []
            for backendIndex in backends.indices {
                perEngine.append(
                    try KeyframeIndex.build(
                        events: segment.events, tempoMap: segment.tempoMap,
                        routing: routing, arena: arena,
                        baseEngine: baseEngines[position][backendIndex], loop: segment.loop,
                        budget: &budget
                    ))
            }
            keyframes.append(perEngine)
        }
        // §5 dynamic SoundFont loading: pin every preset this song can select
        // on the (still offline) candidate. The live synth is never touched.
        if target == .fluidsynth, let fluid = backends.first as? FluidSynthBackend,
            fluid.isDynamicSampleLoading
        {
            let required = collectFluidPresetKeys(
                prepared: prepared, routing: routing, backends: backends,
                baseEngines: baseEngines, keyframes: keyframes, arena: arena)
            if reuseFluid
                && !shouldReuseFluid(
                    target: target, liveIDs: liveIDs, liveStacks: liveStacks,
                    liveCatalogs: liveCatalogs, liveDLS: liveDLS, wanted: wanted,
                    candidateDLS: embeddedDLS,
                    liveDynamicPinned: Set(fluid.pinnedPresetKeys()),
                    requiredPresets: required,
                    liveFluidOptions: liveFluidOptions,
                    wantedFluidOptions: fluidOptions)
            {
                // Pin coverage misses: rebuild the candidate (cheap under
                // dynamic loading) rather than touch the live synth.
                let rebuilt = try backendFactory.build(
                    target,
                    context: BackendBuildContext(
                        stackPaths: wanted, dls: embeddedDLS, auUnit: options.auUnit,
                        mt32ROMDirectory: mt32ROMDirectory, mt32MachineID: effectiveMT32MachineID,
                        emu88ModelID: emu88ModelID,
                        oplBankPath: oplBankPath, oplMode: oplMode,
                        fluidOptions: fluidOptions)
                )
                backends = [rebuilt.backend]
                catalogs = rebuilt.catalogs
                reuseFluid = false
                catalogsByStandard = SoundFontManager.catalogsByStandard(
                    resolved: resolved, catalogs: catalogs,
                    dls: catalogs[FluidSynthBackend.memoryDLSSource],
                    dlsOnTop: embeddedDLS != nil)
                baseEngines = perSegmentStandards.map { initials in
                    var segRouting = routing
                    segRouting.initialStandards = initials
                    return buildEngines(
                        backends: backends, catalogsByStandard: catalogsByStandard,
                        routing: segRouting, lockedStandard: lockedStandard)
                }
                keyframes = []
                for (position, segment) in prepared.segments.enumerated() {
                    var perEngine: [KeyframeIndex] = []
                    for backendIndex in backends.indices {
                        perEngine.append(
                            try KeyframeIndex.build(
                                events: segment.events, tempoMap: segment.tempoMap,
                                routing: routing, arena: arena,
                                baseEngine: baseEngines[position][backendIndex],
                                loop: segment.loop, budget: &budget))
                    }
                    keyframes.append(perEngine)
                }
            }
            if let fresh = backends.first as? FluidSynthBackend,
                fresh.isDynamicSampleLoading
            {
                fresh.pinPresets(required)
            }
        }
        try Task.checkCancellation()
        let isMT32 = target == .mt32
        let loopData = buildLoopData(
            prepared: prepared, keyframes: keyframes, baseEngines: baseEngines,
            backends: backends, isMT32: isMT32, arena: arena
        )
        let loopApplies = loopData.applies
        let loopNeedsPacing = loopData.needsPacing
        // MT-32 song-start setup (§6.4/trim rule): the candidate is still
        // exclusive here, so begin the setup diff and silent-drive it to
        // completion — play() then starts with timbres in place (§7.4: only
        // fully-ready songs enter ready). Later Type 2 segments re-chase
        // live (documented limitation: transitions carry no pacing freeze).
        // The drained result also arms the tick-0 re-send skip (K2TEST10_10):
        // a drained device already holds setup, so the live stream must not
        // repeat it (which would clobber just-applied programs).
        var setupPreloaded = false
        if isMT32, !prepared.segments.isEmpty {
            let setup = MT32ROMCoordinator.mt32SetupWrites(
                keyframes: keyframes[0], segments: prepared.segments,
                backendCount: backends.count
            )
            let drained = MT32SilentDrive.drive(backends: backends, writes: setup)
            setupPreloaded = drained
            if !drained {
                diagnostics.append(
                    Diagnostic(
                        severity: .warning, code: .mt32SetupDeferred,
                        message:
                            "MT-32 setup pacing exceeded the silent-drive budget"
                    ))
            }
        }
        let detection = try EncodingDetector(forcedEncoding: options.forcedEncoding).detect(
            file: file, riffInfo: riffInfo, budget: &budget)
        diagnostics.append(detection.diagnostic)
        let (lyrics, lyricsTimeline) = buildLyrics(
            file: file, prepared: prepared, encoding: detection.detection.encoding
        )
        let score = buildScore(prepared: prepared)
        let metadata = SongMetadata(
            title: url.deletingPathExtension().lastPathComponent, url: url,
            formatDescription: formatLabel(container: intake.container, file: file),
            container: intake.container, durationSeconds: prepared.totalSeconds,
            segmentCount: prepared.segments.count, trackCount: file.tracks.count,
            standards: standards,
            allSegmentsMT32: detectedMT32,
            encodingName: EncodingDetector.encodingName(detection.detection.encoding),
            mt32CustomTimbres: MT32SyxBank.containsTimbreData(
                segments: prepared.segments, arena: arena),
            mt32SyxBankName: appliedSyxBankName
        )
        // An applied playbackSource replaces the routing whose fallback
        // diagnostics initialBackend recorded; those no longer describe
        // this load. (A fell-back override keeps them: they describe the
        // routing actually taken.)
        let playbackMT32Applied = playbackBackend == .mt32 && !playbackFellBack
        if playbackBackend != nil {
            diagnostics = diagnostics.enumerated().filter { index, diagnostic in
                !(initialFallbackDiagRange.contains(index)
                    && (diagnostic.code == .mt32ROMFallback
                        || diagnostic.code == .mu2000ROMFallback))
            }.map(\.element)
        }
        return ActiveSong(
            generation: generation, url: url, originalSMF: originalSMF, prepared: prepared,
            streams: streams,
            baseEngines: baseEngines, perSegmentStandards: perSegmentStandards,
            perSegmentSource: perSegmentSource, detectedStandards: detectedStandards,
            tracker: tracker, routing: routing, keyframes: keyframes,
            backends: backends, backendIDs: [liveID], stackPaths: wanted,
            embeddedDLS: embeddedDLS, auUnit: options.auUnit,
            mt32ROMDirectory: isMT32 ? mt32ROMDirectory : nil,
            mt32MachineID: isMT32 ? effectiveMT32MachineID : nil, arena: arena,
            metadata: metadata, lyrics: lyrics,
            lyricsTimeline: lyricsTimeline, score: score, diagnostics: diagnostics,
            loopApplies: loopApplies, loopNeedsPacing: loopNeedsPacing, catalogs: catalogs,
            soundFontProfileUsed: profile,
            explicitSoundFontPaths: options.soundFonts,
            resolvedStacks: resolved.byStandard,
            missingStacks: resolved.missingByStandard,
            stackIdentities: resolved.identities,
            soundFontReport: target == .fluidsynth
                ? SoundFontManager.soundFontReport(
                    routing: routing, resolved: resolved,
                    embeddedDLS: embeddedDLS != nil)
                : nil,
            mt32ROMOverrideDirectory: (mt32ExplicitROMOverride || playbackMT32Applied)
                ? options.mt32ROMDirectory : nil,
            mt32ROMOverrideMachineID: playbackMT32Applied
                ? playbackModelID
                : (mt32ExplicitROMOverride ? options.mt32MachineID : nil),
            mt32ExplicitROMOverride: mt32ExplicitROMOverride || playbackMT32Applied,
            mt32ROMSet: isMT32 ? mt32ROMSet : nil,
            setupSysExPreloaded: setupPreloaded,
            playbackSourceRaw: playbackRequest == .none ? nil : playbackRaw,
            playbackBackend: playbackFellBack ? nil : playbackBackend,
            playbackModelID: playbackFellBack ? nil : playbackModelID,
            playbackFellBack: playbackFellBack,
            oplMode: oplMode,
            fluidOptions: fluidOptions
        )
    }

    /// Prepends the loose MT-32 patch bank found beside the song to the
    /// first segment. Skipped when the song already embeds DT1 writes
    /// (the .syx is then just a backup copy), when the bank cannot be
    /// read or parsed, or when it would exceed the load budget — every
    /// outcome is a diagnostic, never a load failure.
    private static func injectMT32SyxBank(
        songURL: URL, prepared: inout PreparedSong, arena: inout PayloadArena,
        budget: inout MemoryBudget
    ) -> (diagnostics: [Diagnostic], appliedBankName: String?) {
        guard !prepared.segments.isEmpty else { return ([], nil) }
        let candidates = MT32SyxBank.candidates(forSongAt: songURL)
        guard let bankURL = MT32SyxBank.preferred(candidates, songURL: songURL) else {
            return ([], nil)
        }
        let bankName = bankURL.lastPathComponent
        if MT32SyxBank.containsEmbeddedDT1(segments: prepared.segments, arena: arena) {
            return (
                [
                    Diagnostic(
                        severity: .info, code: .mt32SyxPatchBank,
                        engineMessage: .bankEmbedded(bankName))
                ], nil
            )
        }
        guard let data = try? Data(contentsOf: bankURL),
            let messages = MT32SyxBank.parse(data: data)
        else {
            return (
                [
                    Diagnostic(
                        severity: .warning, code: .mt32SyxPatchBank,
                        engineMessage: .bankUnreadable(bankName))
                ], nil
            )
        }
        do {
            try budget.reserve(data.count, context: "MT-32 patch bank")
        } catch {
            return (
                [
                    Diagnostic(
                        severity: .warning, code: .mt32SyxPatchBank,
                        engineMessage: .bankTooLarge(bankName))
                ], nil
            )
        }
        var prepended: [MergedEvent] = []
        prepended.reserveCapacity(messages.count)
        for message in messages {
            let slice = arena.append(message)
            let raw = RawMIDIEvent(
                tick: 0, kind: .sysEx, channel: 0, port: 0, data1: 0, data2: 0,
                payload: .arena(slice))
            prepended.append(
                MergedEvent(
                    event: raw, track: 0,
                    priority: MergeOrder.priority(raw, arena: arena)))
        }
        prepared.segments[0].events.insert(contentsOf: prepended, at: 0)
        var diagnostics = [
            Diagnostic(
                severity: .info, code: .mt32SyxPatchBank,
                engineMessage: .bankApplied(bankName, count: messages.count))
        ]
        let ignored = candidates.filter { $0 != bankURL }
        if !ignored.isEmpty {
            diagnostics.append(
                Diagnostic(
                    severity: .info, code: .mt32SyxPatchBank,
                    engineMessage: .banksIgnored(bankName, count: ignored.count)))
        }
        return (diagnostics, bankName)
    }

    /// CompatEngines for adopted backends. SoundFont hot-swap: each standard's own ordered
    /// catalog is passed through (no more shared merged catalog).
    static func buildEngines(
        backends: [any AudioSynthBackend],
        catalogsByStandard: [MIDIStandard: PresetCatalog],
        routing: PortRouting, lockedStandard: MIDIStandard?
    ) -> [CompatEngine] {
        return backends.enumerated().map { backendIndex, backend in
            var profiles:
                [(
                    standard: MIDIStandard, caps: BackendCapabilities,
                    catalogs: [MIDIStandard: PresetCatalog]
                )] = []
            var port = 0
            while true {
                guard
                    let entry = routing.initialStandards.first(where: {
                        $0.backend == UInt8(backendIndex) && $0.port == UInt8(port)
                    })
                else { break }
                profiles.append(
                    (entry.standard, backend.capabilities, catalogsByStandard))
                port += 1
            }
            if profiles.isEmpty {
                profiles.append((.gm1, backend.capabilities, catalogsByStandard))
            }
            var engine = CompatEngine(profiles: profiles)
            if let locked = lockedStandard {
                for port in 0..<engine.portCount {
                    engine.setLockedStandard(port: UInt8(port), standard: locked)
                }
            }
            return engine
        }
    }

    /// Narrow-gate decision: reuse the live FluidSynth only on an
    /// exact backend/stack/DLS match. Any DLS difference (presence or
    /// bytes) forces a fresh candidate — a stale memory soundfont must
    /// never leak across songs. Extracted for direct unit tests.
    ///
    /// Dynamic sample loading (§5) adds a coverage gate: a live synth may
    /// only be reused when every preset the new song needs is already
    /// pinned on it. Callers pass both sets once the song's selectPreset
    /// dry-run is known; the structural match alone is not enough.
    static func shouldReuseFluid(
        target: BackendID, liveIDs: [BackendID]?, liveStacks: [String]?,
        liveCatalogs: [PresetSourceID: PresetCatalog]?, liveDLS: Data?,
        wanted: [String], candidateDLS: Data?,
        liveDynamicPinned: Set<FluidPresetKey>? = nil,
        requiredPresets: Set<FluidPresetKey>? = nil,
        liveFluidOptions: FluidSynthOptions? = nil,
        wantedFluidOptions: FluidSynthOptions = .default
    ) -> Bool {
        let structural =
            target == .fluidsynth
            && liveIDs?.count == 1 && liveIDs?.first == .fluidsynth
            && liveStacks == wanted && liveCatalogs != nil
            && liveDLS == candidateDLS
            && (liveFluidOptions == nil || liveFluidOptions == wantedFluidOptions)
        guard structural else { return false }
        guard let liveDynamicPinned else { return true }  // static live synth
        guard let requiredPresets else { return false }  // dynamic: require proof
        return requiredPresets.isSubset(of: liveDynamicPinned)
    }

    /// Dry-run the exact playback parser (CompatEngine via StateChaser.feed)
    /// and collect every preset selection the song can emit:
    /// linear play (all program changes, drum kits, reset defaults) plus the
    /// seek/fold default fallback (`defaultCatalogSelection`, same closure
    /// production seeks use). No second rule set: these are the same calls
    /// that produce .selectPreset on the render path.
    static func collectFluidPresetKeys(
        prepared: PreparedSong, routing: PortRouting,
        backends: [any AudioSynthBackend],
        baseEngines: [[CompatEngine]], keyframes: [[KeyframeIndex]],
        arena: PayloadArena
    ) -> Set<FluidPresetKey> {
        var keys = Set<FluidPresetKey>()
        var scratchArena = PayloadArena()
        let dummyHandle = SysExHandle(
            slice: scratchArena.append([0xF0, 0xF7] as [UInt8]))
        for (position, segment) in prepared.segments.enumerated() {
            guard position < baseEngines.count else { continue }
            for (backendIndex, base) in baseEngines[position].enumerated() {
                guard backendIndex < backends.count else { continue }
                let caps = backends[backendIndex].capabilities
                guard caps.contains(.presetSelection) else { continue }
                func absorb(_ output: inout CompatOutput) {
                    for i in 0..<output.eventCount {
                        guard let event = output.events[i],
                            case .selectPreset(let source, let bank, let program) =
                                event.event
                        else { continue }
                        keys.insert(
                            FluidPresetKey(
                                source: source, bank: bank, program: program))
                    }
                    output.clear()
                }
                // 1) Linear play: every state event through the live parser.
                var engine = base
                var output = CompatOutput()
                for merged in segment.events {
                    StateChaser.feed(
                        merged, routing: routing, arena: arena, engine: &engine,
                        dummyHandle: dummyHandle, output: &output
                    )
                    absorb(&output)
                }
                // 2) Reset-specific defaults: a seek right after a GM/GS/XG
                // reset replays Program 0 of THAT standard (and its drum
                // kit), even if the song never sends a PC there. Same
                // `defaultCatalogSelection` the production chase uses.
                var standards = Set<MIDIStandard>()
                for port in 0..<base.portCount {
                    guard let state = base.portState(port: UInt8(port)) else { continue }
                    standards.insert(state.activeStandard)
                    if let locked = state.lockedStandard { standards.insert(locked) }
                }
                for merged in segment.events where merged.event.kind == .sysEx {
                    guard let slice = merged.event.payloadSlice,
                        let marker = ResetMarker.classify(arena[slice])
                    else { continue }
                    standards.insert(marker.standard)
                }
                for standard in standards {
                    var scratch = base
                    for port in 0..<base.portCount {
                        var discard = CompatOutput()
                        scratch.reset(
                            port: UInt8(port), standard: standard, into: &discard)
                        for channel in 0..<16 {
                            guard
                                let channelState = scratch.channelState(
                                    port: UInt8(port), channel: UInt8(channel)),
                                let selection = scratch.defaultCatalogSelection(
                                    port: UInt8(port), isDrum: channelState.isDrum)
                            else { continue }
                            keys.insert(
                                FluidPresetKey(
                                    source: selection.source, bank: selection.bank,
                                    program: selection.program))
                        }
                    }
                }
                // 3) Seek/fold fallback: never-selected channels replay the
                // catalog default on a backward seek. Tick 0 makes every
                // channel "never selected", which is the full default set.
                guard position < keyframes.count,
                    backendIndex < keyframes[position].count
                else { continue }
                let target = StateChaser.computeTargetState(
                    atTick: 0, events: segment.events,
                    keyframes: keyframes[position][backendIndex],
                    routing: routing, arena: arena, baseEngine: base
                )
                let applied = StateChaser.applyEvents(
                    target: target,
                    caps: [BackendCapabilities](
                        repeating: caps, count: target.ports.count),
                    defaultSelection: { port, isDrum in
                        base.defaultCatalogSelection(
                            port: UInt8(port), isDrum: isDrum)
                    }
                )
                for event in applied.events {
                    if case .selectPreset(let source, let bank, let program) =
                        event.event
                    {
                        keys.insert(
                            FluidPresetKey(
                                source: source, bank: bank, program: program))
                    }
                }
            }
        }
        return keys
    }

    /// Synchronous core of `inspectSong` (runs inside the detached task).
    static func inspectSongSync(
        url: URL, forcedEncoding: String.Encoding?
    ) throws -> SongMetadata {
        var budget = MemoryBudget(limit: 1 << 30)
        let data = try readSong(at: url, budget: &budget)
        let intake = try SongIntake.parse(data, budget: &budget, useEmbeddedDLS: false)
        let file = intake.file
        let riffInfo = intake.riffInfo
        let prescan = try PreScanner().scan(
            file, fileName: url.lastPathComponent, budget: &budget)
        // Default-load selection: Type 2 single(0), everything else whole.
        let selectedVerdicts: [[UInt8: PreScanResult.PortVerdict]] =
            (file.format == .type2 && !prescan.segments.isEmpty)
            ? [prescan.segments[0]] : prescan.segments
        let standards = sourceStandards(for: selectedVerdicts).opening
        let sourcePortCount = standards.count
        // Neutral single-backend routing: only the score builder reads it,
        // and the score is not part of the index (duration/segments match a
        // real load exactly — they never consult routing).
        let routing = PortRouting.build(
            sourcePortCount: sourcePortCount, sourceStandards: standards,
            backends: [16], policy: .fold
        )
        let prepared = try PreparedSong.build(
            file: file, mode: .single(0), routing: routing, standards: standards,
            budget: &budget
        )
        let detection = try EncodingDetector(forcedEncoding: forcedEncoding).detect(
            file: file, riffInfo: riffInfo, budget: &budget)
        return SongMetadata(
            title: url.deletingPathExtension().lastPathComponent, url: url,
            formatDescription: formatLabel(container: intake.container, file: file),
            container: intake.container, durationSeconds: prepared.totalSeconds,
            segmentCount: prepared.segments.count, trackCount: file.tracks.count,
            standards: standards,
            encodingName: EncodingDetector.encodingName(detection.detection.encoding)
        )
    }

    /// Display label for a container + SMF type ("PLAY5/Type 1", ...).
    /// Logic must use `SongMetadata.container`, never this string.
    static func formatLabel(container: SongContainer, file: ParsedMIDIFile) -> String {
        let prefix: String
        switch container {
        case .rmi: prefix = "RMI/"
        case .play5: prefix = "PLAY5/"
        case .dk4: prefix = "DK4.M (Witch)/"
        case .smf: prefix = ""
        }
        return prefix
            + (file.format == .type0 ? "Type 0" : file.format == .type1 ? "Type 1" : "Type 2")
    }
}
