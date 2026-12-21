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
        oplChips: Int = 4,
        oplBankPath: String? = nil,
        budgetLimit: Int? = nil
    ) throws -> ActiveSong {
        var budget = MemoryBudget(limit: budgetLimit ?? (1 << 30))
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
        // Standards that can actually sound during this load: initial
        // verdicts, a manual lock, and every reset marker in selected tracks.
        var usedStandards = Set(perSegmentSource.flatMap { $0 })
        if let locked = lockedStandard { usedStandards.insert(locked) }
        let selectedTracks: [Int] =
            switch (file.format, options.sequenceMode) {
            case (.type2, .single(let index)): [index]
            default: Array(file.tracks.indices)
            }
        for trackIndex in selectedTracks where file.tracks.indices.contains(trackIndex) {
            for event in file.tracks[trackIndex].events
            where event.kind == .sysEx {
                guard let slice = event.payloadSlice,
                    let marker = ResetMarker.classify(file.arena[slice])
                else { continue }
                usedStandards.insert(marker.standard)
            }
        }
        if usedStandards.isEmpty { usedStandards.insert(.gm1) }
        let hasFakeMT32 = backendFactory.hasInjectedMT32Emulator
        let detectedMT32 =
            !perSegmentSource.isEmpty
            && perSegmentSource.allSatisfy({ $0.allSatisfy({ $0 == .mt32 }) })
        let romsAvailable =
            hasFakeMT32
            || MT32ROMCoordinator.mt32ROMsAvailable(
                directory: mt32ROMDirectory, machineID: mt32MachineID)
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
        var reuseFluid =
            liveBackends != nil
            && shouldReuseFluid(
                target: target, liveIDs: liveIDs, liveStacks: liveStacks,
                liveCatalogs: liveCatalogs, liveDLS: liveDLS, wanted: wanted,
                candidateDLS: embeddedDLS
            )
        if reuseFluid, let liveBackends, let liveCatalogs {
            backends = liveBackends
            // Stored tables — the live synth is NEVER touched from this
            // background task (concurrent fluid_synth_t calls with RT
            // render would race; MIDIPlayerEngine forbids it structurally).
            catalogs = liveCatalogs
        } else {
            let built = try backendFactory.build(
                target,
                context: BackendBuildContext(
                    stackPaths: wanted, dls: embeddedDLS, auUnit: options.auUnit,
                    mt32ROMDirectory: mt32ROMDirectory, mt32MachineID: mt32MachineID,
                    oplChips: oplChips,
                    oplBankPath: oplBankPath)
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
        var prepared = try PreparedSong.build(
            file: file, mode: options.sequenceMode, routing: routing, standards: standards,
            budget: &budget
        )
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
        let embeddedDT1 = MT32SyxBank.containsEmbeddedDT1(
            segments: prepared.segments, arena: arena)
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
                    requiredPresets: required)
            {
                // Pin coverage misses: rebuild the candidate (cheap under
                // dynamic loading) rather than touch the live synth.
                let rebuilt = try backendFactory.build(
                    target,
                    context: BackendBuildContext(
                        stackPaths: wanted, dls: embeddedDLS, auUnit: options.auUnit,
                        mt32ROMDirectory: mt32ROMDirectory, mt32MachineID: mt32MachineID,
                        oplChips: oplChips,
                        oplBankPath: oplBankPath)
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
            backends: backends, isMT32: isMT32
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
            allSegmentsMT32: !perSegmentSource.isEmpty
                && perSegmentSource.allSatisfy { $0.allSatisfy { $0 == .mt32 } },
            encodingName: EncodingDetector.encodingName(detection.detection.encoding),
            mt32CustomTimbres: appliedSyxBankName != nil || embeddedDT1,
            mt32SyxBankName: appliedSyxBankName
        )
        return ActiveSong(
            generation: generation, url: url, originalSMF: originalSMF, prepared: prepared,
            streams: streams,
            baseEngines: baseEngines, perSegmentStandards: perSegmentStandards,
            perSegmentSource: perSegmentSource,
            tracker: tracker, routing: routing, keyframes: keyframes,
            backends: backends, backendIDs: [liveID], stackPaths: wanted,
            embeddedDLS: embeddedDLS, auUnit: options.auUnit,
            mt32ROMDirectory: isMT32 ? mt32ROMDirectory : nil,
            mt32MachineID: isMT32 ? mt32MachineID : nil, arena: arena,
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
            mt32ROMOverrideDirectory: mt32ExplicitROMOverride
                ? options.mt32ROMDirectory : nil,
            mt32ROMOverrideMachineID: mt32ExplicitROMOverride
                ? options.mt32MachineID : nil,
            mt32ExplicitROMOverride: mt32ExplicitROMOverride,
            mt32ROMSet: isMT32 ? mt32ROMSet : nil,
            setupSysExPreloaded: setupPreloaded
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
        requiredPresets: Set<FluidPresetKey>? = nil
    ) -> Bool {
        let structural =
            target == .fluidsynth
            && liveIDs?.count == 1 && liveIDs?.first == .fluidsynth
            && liveStacks == wanted && liveCatalogs != nil
            && liveDLS == candidateDLS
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

    /// Loop-start applications + pacing flags, one entry per segment position
    /// (keyframes carry their segment's base engines; shared by load,
    /// setBackend, and setStandardOverride so folds always chase with
    /// current state).
    static func buildLoopData(
        prepared: PreparedSong, keyframes: [[KeyframeIndex]], baseEngines: [[CompatEngine]],
        backends: [any AudioSynthBackend], isMT32: Bool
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
                        foldWrites =
                            foldSetup[backendIndex]
                            + startState.pacingWrites.map {
                                MT32TargetWrite(
                                    device: $0.device, address: $0.address, data: $0.data)
                            }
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
                                : nil))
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
                        )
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
                    // Keep score percussion and LCD metadata. Audio parameters go to firmware.
                    let isXG = ResetMarker.isXGSysEx(arena[slice])
                    let decoded = decoder.decode(arena[slice]).events.filter { item in
                        switch item {
                        case .reset, .hardwareDisplay, .xgPartMode: return true
                        default: return !isXG
                        }
                    }
                    if decoded.isEmpty {
                        stream.append(
                            ScheduledEvent(
                                tick: event.tick,
                                input: .sysExRaw(port: event.port, handle: handle),
                                isPreloadedSetupSysEx: isSetupDT1
                            ))
                    } else {
                        for item in decoded {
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
                                    isPreloadedSetupSysEx: isSetupDT1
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

    /// Lyrics in both shapes (SequencerEngine (tick, text) cursors + UI timeline).
    /// Type 2 maps track → segment index; other formats pool every track.
    static func buildLyrics(
        file: ParsedMIDIFile, prepared: PreparedSong, encoding: String.Encoding
    ) -> (e13: [[(tick: UInt32, text: String)]], timeline: LyricsTimeline) {
        let result = KaraokeLyricExtractor().extract(from: file)
        let isType2 = file.format == .type2
        var e13: [[(tick: UInt32, text: String)]] = []
        var lines: [LyricLine] = []
        for (position, segment) in prepared.segments.enumerated() {
            var entries: [(tick: UInt32, text: String)] = []
            for line in result.lines {
                if isType2, line.track != segment.index { continue }
                let bytes = Array(file.arena[line.slice])
                var text = EncodingDetector.decode(bytes, as: encoding)
                switch line.breakBefore {
                case .none:
                    break
                case .newLine:
                    text = "\n" + text
                case .newParagraph:
                    text = "\n\n" + text
                }
                entries.append((line.tick, text))
                lines.append(
                    LyricLine(
                        songSeconds: segment.startSeconds
                            + segment.tempoMap.tickToSongSeconds(line.tick),
                        text: text
                    ))
            }
            entries.sort { $0.tick < $1.tick }
            e13.append(entries)
            _ = position
        }
        lines.sort { $0.songSeconds < $1.songSeconds }
        return (e13, LyricsTimeline(lines: lines))
    }

    /// A3 snapshot: ActiveNoteTracker timelines + measure boundaries (+ song end fencepost).
    static func buildScore(prepared: PreparedSong) -> ScoreTimelineSnapshot {
        let segments = prepared.segments.map { segment in
            let total = segment.score.totalMeasures
            var measures: [MeasureBoundary] = []
            measures.reserveCapacity(total + 1)
            for m in 0..<total {
                var active = segment.tempoMap.sigSegments.first
                for sig in segment.tempoMap.sigSegments where sig.startMeasure <= m {
                    active = sig
                }
                let tick: UInt32
                if let sig = active {
                    let offset = Double(m - sig.startMeasure) * sig.ticksPerMeasure
                    tick = sig.startTick + UInt32(max(0, offset.rounded()))
                } else {
                    tick = 0
                }
                measures.append(
                    MeasureBoundary(
                        tick: tick,
                        seconds: segment.startSeconds
                            + segment.tempoMap.tickToSongSeconds(tick)
                    ))
            }
            measures.append(
                MeasureBoundary(
                    tick: segment.endTick,
                    seconds: segment.startSeconds + segment.tempoMap.durationSeconds
                ))
            return ScoreTimelineSnapshot.Segment(
                index: segment.index, timeline: segment.score, measures: measures,
                tempoSegments: segment.tempoMap.tempoSegments
            )
        }
        return ScoreTimelineSnapshot(segments: segments)
    }

    /// Synchronous core of `inspectSong` (runs inside the detached task).
    static func inspectSongSync(
        url: URL, forcedEncoding: String.Encoding?
    ) throws -> SongMetadata {
        var budget = MemoryBudget(limit: 1 << 30)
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
        try budget.reserve(max(0, data.count - (statedSize ?? 0)), context: "song input growth")
        let intake = try SongIntake.parse(data, budget: &budget, useEmbeddedDLS: false)
        let file = intake.file
        let riffInfo = intake.riffInfo
        let prescan = try PreScanner().scan(
            file, fileName: url.lastPathComponent, budget: &budget)
        // Default-load selection: Type 2 single(0), everything else whole.
        let selectedVerdicts: [[UInt8: PreScanResult.PortVerdict]] =
            (file.format == .type2 && !prescan.segments.isEmpty)
            ? [prescan.segments[0]] : prescan.segments
        var maxPort = 0
        for verdicts in selectedVerdicts {
            for port in verdicts.keys {
                maxPort = max(maxPort, Int(port))
            }
        }
        let sourcePortCount = max(1, maxPort + 1)
        let perSegmentSource: [[MIDIStandard]] = selectedVerdicts.map { verdicts in
            var table = [MIDIStandard](repeating: .gm1, count: sourcePortCount)
            for (port, verdict) in verdicts where Int(port) < table.count {
                table[Int(port)] = verdict.standard
            }
            return table
        }
        let standards =
            perSegmentSource.first
            ?? [MIDIStandard](repeating: .gm1, count: sourcePortCount)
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
