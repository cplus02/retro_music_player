// SPDX-License-Identifier: GPL-3.0-or-later
// Control layer: track commands. A track is addressed by its LibraryEntry
// UUID (`id` in library list output). `track standard` / `track tempo` /
// `track preferences` read and write the per-song preferences
// (SongPreferencesStore, content-hash keyed); setting a preference for the
// currently loaded song also applies it live through the transport.

import Foundation
import MidiEngineKit

extension PlayerControlService {

    // MARK: - track dispatch

    public func track(_ args: [String]) async throws -> Any {
        let rest = Array(args.dropFirst())
        guard let verb = rest.first else {
            throw ControlError.invalid(
                "track needs a subcommand: \(Self.trackHelp.joined(separator: "; "))")
        }
        let tail = Array(rest.dropFirst())
        switch verb {
        case "info": return try await trackInfo(tail)
        case "sequences": return try await trackSequences(tail)
        case "standard": return try await trackStandard(tail)
        case "tempo": return try await trackTempo(tail)
        case "preferences": return try await trackPreferences(tail)
        default:
            throw ControlError.invalid("unknown track subcommand \"\(verb)\"")
        }
    }

    // MARK: - track info

    private func trackInfo(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 else {
            throw ControlError.invalid("track info needs exactly one track ID")
        }
        let entry = try track(parsed.positionals[0])
        let url = controlLibraryResolvedURL(entry)
        var dict = controlLibraryEntryDict(
            entry, index: controlLibraryIndex(of: entry),
            missing: vm.library.isMissing(entry),
            override: vm.standardOverride(for: entry.item))
        if let url { dict["url"] = url.path }
        dict["fileExists"] = url != nil

        // Fresh playback-safe preflight for fields the index does not store
        // (track count, MT-32 timbre flags). Failures keep the indexed data.
        var detected = Self.libraryDetectedStandard(entry.standards, container: entry.container)
        if let url {
            do {
                let meta = try await MIDIPlayerEngine.inspectSong(url: url)
                dict["trackCount"] = meta.trackCount
                dict["allSegmentsMT32"] = meta.allSegmentsMT32
                dict["mt32CustomTimbres"] = meta.mt32CustomTimbres
                if let bank = meta.mt32SyxBankName { dict["mt32SyxBankName"] = bank }
                if let encoding = meta.encodingName { dict["encodingName"] = encoding }
                dict["detectedStandards"] = meta.standards.map(\.rawValue)
                if let fresh = MIDIStandard.priorityOrder.first(where: {
                    meta.standards.contains($0)
                }),
                    meta.container.isOPNA == false
                {
                    detected = fresh
                }
            } catch {
                dict["inspectError"] = "\(error)"
            }
        }

        if let url {
            dict["tempoScale"] = vm.songPreferences.tempoScale(for: url) ?? 1.0
            dict["tempoIsCustom"] =
                (dict["tempoScale"] as? Double).map {
                    abs($0 - 1.0) >= SongPreferencesStore.defaultTempoTolerance
                } ?? false
        }
        let savedOverride = controlLibrarySavedStandard(entry, url: url)
        dict["standardOverride"] = Self.libraryStandardDict(savedOverride)
        dict["globalStandardLock"] = Self.libraryStandardDict(vm.transport.standardOverride)
        dict["detectedStandard"] = Self.libraryStandardDict(detected)
        dict["effectiveStandard"] = Self.libraryStandardDict(
            savedOverride ?? vm.transport.standardOverride ?? detected)
        dict["isCurrent"] = controlLibraryIsCurrent(url)
        return dict
    }

    // MARK: - track sequences

    private func trackSequences(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 else {
            throw ControlError.invalid("track sequences needs exactly one track ID")
        }
        let entry = try track(parsed.positionals[0])
        let url = controlLibraryResolvedURL(entry)

        var segmentCount = entry.segmentCount
        var trackCount: Int?
        var container = entry.container
        var format = entry.formatDescription
        if let url {
            do {
                let meta = try await MIDIPlayerEngine.inspectSong(url: url)
                segmentCount = meta.segmentCount
                trackCount = meta.trackCount
                container = meta.container
                format = meta.formatDescription
            } catch {
                guard entry.segmentCount != nil else {
                    throw ControlError.failed("cannot inspect \"\(entry.item.title)\": \(error)")
                }
            }
        }
        guard let count = segmentCount else {
            throw ControlError.failed(
                "\"\(entry.item.title)\" has not been scanned yet; run library rescan first")
        }

        // Per-segment detail only exists for the loaded song (score snapshot).
        let snapshot = controlLibraryIsCurrent(url) ? vm.scoreSnapshot : nil
        var out: [String: Any] = [
            "id": entry.id.uuidString,
            "title": entry.item.title,
            "segmentCount": count,
            "sequences": (0..<max(0, count)).map { index -> [String: Any] in
                var seq: [String: Any] = ["index": index, "sequence": index + 1]
                if let segment = snapshot?.segments.first(where: { $0.index == index }) {
                    seq["measureCount"] = max(0, segment.measures.count - 1)
                }
                return seq
            },
        ]
        if let trackCount { out["trackCount"] = trackCount }
        if let container { out["container"] = controlLibraryContainerName(container) }
        if let format { out["format"] = format }
        return out
    }

    // MARK: - track standard

    private func trackStandard(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 || parsed.positionals.count == 2 else {
            throw ControlError.invalid(
                "usage: track standard ID [mt32|gs|xg|gm2|gm|gm1|auto] [--save]")
        }
        let entry = try track(parsed.positionals[0])
        let url = controlLibraryResolvedURL(entry)

        guard parsed.positionals.count == 2 else {
            if parsed.has("save") {
                throw ControlError.invalid("track standard --save needs a standard value")
            }
            return controlLibraryStandardState(entry, url: url)
        }

        let value = try Self.libraryParseStandard(parsed.positionals[1])
        guard let url else {
            throw ControlError.failed(
                "cannot save a standard preference for missing file \"\(entry.item.fallbackPath)\"")
        }
        do {
            try vm.songPreferences.setStandardOverride(value, for: url)
        } catch {
            throw ControlError.failed("saving the standard preference failed: \(error)")
        }
        // Keep the GUI's path-keyed override cache in step.
        let key = SynthTrackCatalog.key(for: entry.item)
        if let value {
            vm.transport.standardOverrideByPath[key] = value
        } else {
            vm.transport.standardOverrideByPath[key] = nil
        }
        if controlLibraryIsCurrent(url) {
            await vm.transport.setSongStandard(value)
            vm.transport.flushPendingStandardSave()
        } else {
            vm.refreshSynthCatalog()
        }
        var out = controlLibraryStandardState(entry, url: url)
        out["saved"] = true
        return out
    }

    private func controlLibraryStandardState(_ entry: LibraryEntry, url: URL?) -> [String: Any] {
        let detected = Self.libraryDetectedStandard(entry.standards, container: entry.container)
        let saved = controlLibrarySavedStandard(entry, url: url)
        var out: [String: Any] = [
            "id": entry.id.uuidString,
            "title": entry.item.title,
            "detectedStandards": entry.standards,
            "detectedStandard": Self.libraryStandardDict(detected),
            "standardOverride": Self.libraryStandardDict(saved),
            "globalStandardLock": Self.libraryStandardDict(vm.transport.standardOverride),
            "effectiveStandard": Self.libraryStandardDict(
                saved ?? vm.transport.standardOverride ?? detected),
            "isCurrent": controlLibraryIsCurrent(url),
        ]
        if let path = url?.path { out["path"] = path }
        return out
    }

    // MARK: - track tempo

    private func trackTempo(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 || parsed.positionals.count == 2 else {
            throw ControlError.invalid("usage: track tempo ID [0.25...4.0|reset]")
        }
        let entry = try track(parsed.positionals[0])
        let url = controlLibraryResolvedURL(entry)

        guard parsed.positionals.count == 2 else {
            var out: [String: Any] = [
                "id": entry.id.uuidString,
                "title": entry.item.title,
                "isCurrent": controlLibraryIsCurrent(url),
            ]
            if let url, let stored = vm.songPreferences.tempoScale(for: url) {
                out["tempoScale"] = stored
                out["isCustom"] = abs(stored - 1.0) >= SongPreferencesStore.defaultTempoTolerance
            } else {
                out["tempoScale"] = 1.0
                out["isCustom"] = false
            }
            return out
        }

        let raw = parsed.positionals[1]
        guard let url else {
            throw ControlError.failed(
                "cannot save a tempo preference for missing file \"\(entry.item.fallbackPath)\"")
        }
        let isCurrent = controlLibraryIsCurrent(url)
        if raw == "reset" || raw == "default" || raw == "1.0" || raw == "1" {
            do {
                try vm.songPreferences.clearTempo(for: url)
            } catch {
                throw ControlError.failed("clearing the tempo preference failed: \(error)")
            }
            if isCurrent {
                await vm.transport.setTempo(1.0)
                vm.transport.flushPendingTempoSave()
            }
            return ["id": entry.id.uuidString, "tempoScale": 1.0, "isCustom": false, "saved": true]
                as [String: Any]
        }
        guard let value = Double(raw), value.isFinite,
            (DesignTokens.tempoMin...DesignTokens.tempoMax).contains(value)
        else {
            throw ControlError.invalid(
                "tempo expects \(DesignTokens.tempoMin)...\(DesignTokens.tempoMax) or reset, got \"\(raw)\""
            )
        }
        do {
            try vm.songPreferences.setTempoScale(value, for: url)
        } catch {
            throw ControlError.failed("saving the tempo preference failed: \(error)")
        }
        if isCurrent {
            await vm.transport.setTempo(value)
            vm.transport.flushPendingTempoSave()
        }
        return ["id": entry.id.uuidString, "tempoScale": value, "saved": true] as [String: Any]
    }

    // MARK: - track preferences

    private func trackPreferences(_ args: [String]) async throws -> Any {
        let parsed = try LibraryControlArgs(args, valueFlags: [])
        guard parsed.positionals.count == 1 else {
            throw ControlError.invalid("usage: track preferences ID [--clear]")
        }
        let entry = try track(parsed.positionals[0])
        let url = controlLibraryResolvedURL(entry)

        if parsed.has("clear") {
            guard let url else {
                throw ControlError.failed(
                    "cannot clear preferences for missing file \"\(entry.item.fallbackPath)\"")
            }
            do {
                try vm.songPreferences.clearTempo(for: url)
                try vm.songPreferences.setStandardOverride(nil, for: url)
            } catch {
                throw ControlError.failed("clearing the song preferences failed: \(error)")
            }
            vm.transport.standardOverrideByPath[SynthTrackCatalog.key(for: entry.item)] = nil
            if controlLibraryIsCurrent(url) {
                await vm.transport.setTempo(1.0)
                vm.transport.flushPendingTempoSave()
                await vm.transport.setSongStandard(nil)
                vm.transport.flushPendingStandardSave()
            } else {
                vm.refreshSynthCatalog()
            }
            return [
                "id": entry.id.uuidString, "tempoScale": 1.0, "standardOverride": NSNull(),
                "cleared": true, "saved": true,
            ] as [String: Any]
        }

        var out: [String: Any] = [
            "id": entry.id.uuidString,
            "title": entry.item.title,
            "isCurrent": controlLibraryIsCurrent(url),
        ]
        if let url {
            out["path"] = url.path
            out["tempoScale"] = vm.songPreferences.tempoScale(for: url) ?? 1.0
        } else {
            out["tempoScale"] = 1.0
        }
        out["standardOverride"] = Self.libraryStandardDict(
            controlLibrarySavedStandard(entry, url: url))
        return out
    }

    // MARK: - Shared helpers

    /// Saved per-song standard. Reads the content-hash store when the file
    /// is present; falls back to the GUI's path-keyed cache otherwise.
    func controlLibrarySavedStandard(_ entry: LibraryEntry, url: URL?) -> MIDIStandard? {
        if let url, let saved = vm.songPreferences.standardOverride(for: url) {
            return saved
        }
        return vm.standardOverride(for: entry.item)
    }

    func controlLibraryIsCurrent(_ url: URL?) -> Bool {
        guard let url, let current = vm.songMetadata?.url else { return false }
        return url.standardizedFileURL.path == current.standardizedFileURL.path
    }

    func controlLibraryIndex(of entry: LibraryEntry) -> Int {
        vm.library.entries.firstIndex(where: { $0.id == entry.id }).map { $0 + 1 } ?? 0
    }
}
