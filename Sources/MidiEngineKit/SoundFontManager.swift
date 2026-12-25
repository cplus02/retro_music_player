// SPDX-License-Identifier: GPL-3.0-or-later
// SoundFont stack resolution and hot-swap candidate building, extracted
// from the engine facade. Stateless synchronous helpers over value
// inputs: the actor keeps the live profile, edit generation, swap lock
// and gates, and every await in the swap sequence stays with it.

import Foundation
import MidiAudio
import MidiBackends
import MidiCompat
import MidiEngineCore
import MidiSequencer

/// File identity for SoundFont change detection (path + size + mtime).
struct SoundFontFileIdentity: Sendable, Equatable {
    var size: Int64
    var modified: TimeInterval
}

/// Resolved effective stack per standard (valid paths top-down).
struct ResolvedSoundFontStacks: Sendable {
    var byStandard: [MIDIStandard: [String]]
    var missingByStandard: [MIDIStandard: [String]]
    var union: [String]
    var identities: [String: SoundFontFileIdentity]
}

/// Fully prepared SoundFont hot-swap swap candidate (never touches the live synth).
struct FontSwapCandidate: Sendable {
    var backend: any AudioSynthBackend
    var catalogs: [PresetSourceID: PresetCatalog]
    var catalogsByStandard: [MIDIStandard: PresetCatalog]
    var baseEngines: [[CompatEngine]]
    var keyframes: [[KeyframeIndex]]
    var loopApplies: [[LoopApply]]
    var loopNeedsPacing: [Bool]
    var resolved: ResolvedSoundFontStacks
    var report: ActiveSoundFontReport
}

/// Stateless SoundFont namespace (shared by load / swap / setBackend).
enum SoundFontManager {
    static func resolveSoundFontStacks(
        profile: SoundFontProfile, usedStandards: Set<MIDIStandard>,
        explicit: [String]?, embeddedDLS: Bool
    ) throws -> (stacks: ResolvedSoundFontStacks, diagnostics: [Diagnostic]) {
        var byStandard: [MIDIStandard: [String]] = [:]
        var missingByStandard: [MIDIStandard: [String]] = [:]
        var union: [String] = []
        var seen = Set<String>()
        var reportedMissing = Set<String>()
        var diagnostics: [Diagnostic] = []
        let standards = MIDIStandard.allCases.filter { usedStandards.contains($0) }
        let effectiveStandards = standards.isEmpty ? [MIDIStandard.gm1] : standards
        for standard in effectiveStandards {
            let requested = explicit ?? profile.stack(for: standard)
            var valid: [String] = []
            var missing: [String] = []
            for path in requested {
                if FileManager.default.fileExists(atPath: path) {
                    if !valid.contains(path) { valid.append(path) }
                } else {
                    missing.append(path)
                    if reportedMissing.insert(path).inserted {
                        diagnostics.append(
                            Diagnostic(
                                severity: .warning, code: .soundFontMissing,
                                message: "SoundFont missing, skipped: \(path)"
                            ))
                    }
                }
            }
            if valid.isEmpty, explicit == nil, profile.perStandard[standard] != nil {
                // Broken per-standard override: fall back to the valid
                // default stack (the missing diagnostics above say what).
                for path in profile.defaultStack {
                    if FileManager.default.fileExists(atPath: path) {
                        if !valid.contains(path) { valid.append(path) }
                    } else {
                        missing.append(path)
                        if reportedMissing.insert(path).inserted {
                            diagnostics.append(
                                Diagnostic(
                                    severity: .warning, code: .soundFontMissing,
                                    message: "SoundFont missing, skipped: \(path)"
                                ))
                        }
                    }
                }
            }
            byStandard[standard] = valid
            missingByStandard[standard] = missing
            for path in valid where seen.insert(path).inserted {
                union.append(path)
            }
        }
        if union.isEmpty, !embeddedDLS {
            throw EngineError.noSoundFont
        }
        var identities: [String: SoundFontFileIdentity] = [:]
        for path in union {
            if let identity = fileIdentity(path) { identities[path] = identity }
        }
        return (
            ResolvedSoundFontStacks(
                byStandard: byStandard, missingByStandard: missingByStandard,
                union: union, identities: identities
            ), diagnostics
        )
    }

    static func fileIdentity(_ path: String) -> SoundFontFileIdentity? {
        guard
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified =
            (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return SoundFontFileIdentity(size: size, modified: modified)
    }

    /// One ordered catalog per standard: embedded DLS first (top), then the
    /// standard's own stack order. The union was loaded once; source IDs are
    /// the union positions (1...N), DLS stays 1000.
    static func catalogsByStandard(
        resolved: ResolvedSoundFontStacks,
        catalogs: [PresetSourceID: PresetCatalog],
        dls: PresetCatalog?, dlsOnTop: Bool
    ) -> [MIDIStandard: PresetCatalog] {
        guard !resolved.byStandard.isEmpty else { return [:] }
        var sourceByPath: [String: PresetSourceID] = [:]
        for (index, path) in resolved.union.enumerated() {
            sourceByPath[path] = PresetSourceID(rawValue: index + 1)
        }
        var out: [MIDIStandard: PresetCatalog] = [:]
        for standard in MIDIStandard.allCases {
            guard let stack = resolved.byStandard[standard] else { continue }
            var catalog = PresetCatalog()
            if dlsOnTop, let dls {
                for entry in dls.entries { catalog.append(entry) }
            }
            for path in stack {
                guard let source = sourceByPath[path],
                    let layer = catalogs[source]
                else { continue }
                for entry in layer.entries { catalog.append(entry) }
            }
            out[standard] = catalog
        }
        return out
    }

    static func soundFontReport(
        routing: PortRouting, resolved: ResolvedSoundFontStacks,
        embeddedDLS: Bool
    ) -> ActiveSoundFontReport {
        let perPort = routing.initialStandards.map { entry in
            PortSoundFontInfo(
                destinationPort: entry.port, effectiveStandard: entry.standard,
                loadedPaths: resolved.byStandard[entry.standard] ?? [],
                missingPaths: resolved.missingByStandard[entry.standard] ?? []
            )
        }
        return ActiveSoundFontReport(
            perPort: perPort, embeddedDLSOnTop: embeddedDLS
        )
    }

    /// True when the effective stacks or any file identity actually changed
    /// (same path with an overwritten file counts as changed).
    static func effectiveStacksChanged(
        oldStacks: [MIDIStandard: [String]],
        oldIdentities: [String: SoundFontFileIdentity],
        new: ResolvedSoundFontStacks, usedStandards: Set<MIDIStandard>
    ) -> Bool {
        let standards = usedStandards.isEmpty ? Set(MIDIStandard.allCases) : usedStandards
        for standard in standards {
            if (oldStacks[standard] ?? []) != (new.byStandard[standard] ?? []) {
                return true
            }
        }
        for path in new.union {
            guard let current = fileIdentity(path) else { return true }
            guard let old = oldIdentities[path] else { return true }
            if old != current { return true }
        }
        return false
    }

    /// Standards this ActiveSong can sound, for swap comparisons.
    /// `locked`: the effective standard override. A locked standard needs its
    /// own SoundFont stack/catalog even when the song never announces it
    /// (otherwise its channels resolve to nothing and stay silent).
    static func usedStandards(
        for song: ActiveSong, locked: MIDIStandard? = nil
    ) -> Set<MIDIStandard> {
        var used = Set(song.perSegmentSource.flatMap { $0 })
        if let locked { used.insert(locked) }
        for segment in song.prepared.segments {
            for event in segment.events where event.event.kind == .sysEx {
                guard let slice = event.event.payloadSlice,
                    let marker = ResetMarker.classify(song.arena[slice])
                else { continue }
                used.insert(marker.standard)
            }
        }
        if used.isEmpty { used.insert(.gm1) }
        return used
    }

    /// Internal (testable) candidate builder: fresh FluidSynth instance + per
    /// standard catalogs + rebuilt engines/keyframes/loop data.
    static func buildFontSwapCandidate(
        song: ActiveSong, profile: SoundFontProfile,
        resolved: ResolvedSoundFontStacks, lockedStandard: MIDIStandard?,
        backendFactory: any BackendFactory = LiveBackendFactory(),
        fluidOptions: FluidSynthOptions = .default,
        budgetLimit: Int?
    ) throws -> FontSwapCandidate {
        var budget = MemoryBudget(limit: budgetLimit ?? (1 << 30))
        for path in resolved.union {
            if let identity = resolved.identities[path] {
                try budget.reserve(Int(identity.size), context: "SoundFont stack")
            }
        }
        if let dls = song.embeddedDLS {
            try budget.reserve(dls.count, context: "embedded DLS")
        }
        let built = try backendFactory.build(
            .fluidsynth,
            context: BackendBuildContext(
                stackPaths: resolved.union, dls: song.embeddedDLS, auUnit: song.auUnit,
                fluidOptions: fluidOptions)
        )
        let catalogsByStandard = catalogsByStandard(
            resolved: resolved, catalogs: built.catalogs,
            dls: built.catalogs[FluidSynthBackend.memoryDLSSource],
            dlsOnTop: song.embeddedDLS != nil
        )
        var bases: [[CompatEngine]] = []
        for initials in song.perSegmentStandards {
            var segRouting = song.routing
            segRouting.initialStandards = initials
            bases.append(
                SongPreparer.buildEngines(
                    backends: [built.backend],
                    catalogsByStandard: catalogsByStandard,
                    routing: segRouting, lockedStandard: lockedStandard
                ))
        }
        var keyframes: [[KeyframeIndex]] = []
        var keyBudget = MemoryBudget()
        for (position, segment) in song.prepared.segments.enumerated() {
            var perEngine: [KeyframeIndex] = []
            for backendIndex in bases[position].indices {
                perEngine.append(
                    try KeyframeIndex.build(
                        events: segment.events, tempoMap: segment.tempoMap,
                        routing: song.routing, arena: song.arena,
                        baseEngine: bases[position][backendIndex],
                        loop: segment.loop, budget: &keyBudget
                    ))
            }
            keyframes.append(perEngine)
        }
        // §5: a font-swap candidate is still offline; pin its song presets.
        if let fluid = built.backend as? FluidSynthBackend,
            fluid.isDynamicSampleLoading
        {
            let required = SongPreparer.collectFluidPresetKeys(
                prepared: song.prepared, routing: song.routing,
                backends: [built.backend], baseEngines: bases,
                keyframes: keyframes, arena: song.arena)
            fluid.pinPresets(required)
        }
        let loopData = SongPreparer.buildLoopData(
            prepared: song.prepared, keyframes: keyframes, baseEngines: bases,
            backends: [built.backend], isMT32: false, arena: song.arena
        )
        let report = soundFontReport(
            routing: song.routing, resolved: resolved,
            embeddedDLS: song.embeddedDLS != nil
        )
        return FontSwapCandidate(
            backend: built.backend, catalogs: built.catalogs,
            catalogsByStandard: catalogsByStandard, baseEngines: bases,
            keyframes: keyframes, loopApplies: loopData.applies,
            loopNeedsPacing: loopData.needsPacing, resolved: resolved,
            report: report
        )
    }
}
