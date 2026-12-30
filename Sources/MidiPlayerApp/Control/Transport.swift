// SPDX-License-Identifier: GPL-3.0-or-later
// Transport control surface (CLI / AI Skill): status, play/pause/stop,
// next/previous, seek, volume, tempo, transpose, loop, synth (backend)
// and channel mute/solo. Everything runs against the one live
// PlayerViewModel the GUI shows; session-only overrides (volume,
// tempo, backend) never write global settings. Exception: `synth fm`
// persists FM mode/bank exactly like the GUI settings picker.

import Foundation
import MidiEngineKit

extension PlayerControlService {
    public static var transportHelp: [String] {
        [
            "status",
            "play [PATH | --id ID] [--sequence N]",
            "pause",
            "stop",
            "next",
            "previous",
            "seek <seconds|m:ss> [--relative]",
            "volume [0...100 | --db dB | mute | unmute | reset]",
            "tempo [x | reset]",
            "transpose [semitones | reset]",
            "loop [off | infinite | <count> | toggle]",
            "synth list",
            "synth use <id|auto>",
            "synth fm status",
            "synth fm mode original|professional",
            "synth fm bank <absolute-path.wopl|reset>",
            "synth fluidsynth status",
            "synth fluidsynth profx on|off|toggle",
            "synth fluidsynth gu-mapping on|off|toggle",
            "mute [on|off]",
            "channel list",
            "channel mute|unmute|solo|unsolo [port] <channel>",
            "channel reset",
        ]
    }

    /// Dispatches one transport command. `args` includes the verb
    /// (e.g. ["play", "--id", "…"]); `--json` is already stripped.
    /// Returns JSONSerialization-compatible values only (no optionals):
    /// mutating commands answer with the post-command status object.
    public func transport(_ args: [String]) async throws -> Any {
        guard let verb = args.first else {
            throw ControlError.invalid("missing transport command")
        }
        let rest = Array(args.dropFirst())
        switch verb {
        case "status":
            try Self.requireNoExtra(rest, verb)
            return await statusDict()
        case "play":
            return try await play(rest)
        case "pause":
            try Self.requireNoExtra(rest, verb)
            if await vm.engine.currentState() == .playing {
                try await vm.transport.pauseOrThrow()
            }
            return await statusDict()
        case "stop":
            try Self.requireNoExtra(rest, verb)
            try await vm.transport.stopOrThrow()
            return await statusDict()
        case "next":
            try Self.requireNoExtra(rest, verb)
            let steppedNext = await vm.queueCoordinator.stepNext()
            var nextDict = await statusDict()
            nextDict["stepped"] = steppedNext
            return nextDict
        case "previous":
            try Self.requireNoExtra(rest, verb)
            let stepped: Bool
            switch await vm.queueCoordinator.stepPreviousOutcome(toastIfNoCandidate: false) {
            case .stepped:
                stepped = true
            case .superseded:
                stepped = false
            case .noCandidate:
                // Media-key rule (NowPlayingCoordinator): with a song
                // loaded past the start, previous restarts this song.
                if vm.hasSong, vm.displaySeconds > 0 {
                    try await vm.transport.seekOrThrow(to: 0)
                    stepped = true
                } else {
                    stepped = false
                }
            }
            var dict = await statusDict()
            dict["stepped"] = stepped
            return dict
        case "seek":
            return try await seek(rest)
        case "volume":
            return try await volume(rest)
        case "mute":
            guard rest.isEmpty || rest == ["on"] || rest == ["off"] else {
                throw ControlError.invalid("mute [on|off]")
            }
            try await vm.setMasterMuted(rest.first != "off")
            return await statusDict()
        case "tempo":
            return try await tempo(rest)
        case "transpose":
            return try await transpose(rest)
        case "loop":
            return try await loop(rest)
        case "synth":
            return try await synth(rest)
        case "channel":
            return try await channel(rest)
        default:
            throw ControlError.invalid("unknown transport command: \(verb)")
        }
    }

    // MARK: - Status

    func statusDict() async -> [String: Any] {
        let playback = await vm.engine.currentState()
        let meta = vm.songMetadata
        let state: String
        switch playback {
        case .idle: state = "idle"
        case .loading: state = "loading"
        case .ready: state = "ready"
        case .playing: state = "playing"
        case .paused: state = "paused"
        case .ended: state = "ended"
        case .failed: state = "failed"
        }
        let loop: String
        switch vm.transport.loopMode {
        case .off: loop = "off"
        case .infinite: loop = "infinite"
        case .count(let n, _): loop = "count:\(n)"
        }
        let selection: String
        switch vm.backendSelection {
        case .automatic: selection = "automatic"
        case .fixed(let id): selection = id.rawValue
        }
        let queue = vm.queueCoordinator.queue
        var dict: [String: Any] = [
            "state": state,
            "isPlaying": playback == .playing,
            "hasSong": vm.hasSong,
            "title": vm.songTitle ?? meta?.title ?? "",
            "path": meta?.url?.path ?? "",
            "segment": vm.position.segment,
            "sequence": vm.position.segment + 1,
            "segmentCount": meta?.segmentCount ?? 0,
            "positionSeconds": vm.displaySeconds,
            "displaySeconds": vm.displaySeconds,
            "durationSeconds": vm.durationSeconds ?? meta?.durationSeconds ?? 0,
            "bar": vm.bar ?? 0,
            "meter": vm.meter ?? "",
            "tempo": vm.transport.tempoScale,
            "tempoIsCustom": vm.transport.tempoIsCustom,
            "transpose": vm.transport.transpose,
            "volumeDb": vm.effectiveMasterGainDB,
            "gainDb": vm.sessionMasterGainDB ?? vm.settings.masterGainDB,
            "muted": vm.isMasterMuted,
            "volumeSession": vm.sessionMasterGainDB != nil,
            "volume": vm.isMasterMuted ? 0 : Int((100 * pow(10, vm.sliderGainDB / 20)).rounded()),
            "loop": loop,
            "loopMode": loop,
            "backend": selection,
            "backendSession": vm.sessionBackendSelection != nil,
            "activeBackend": vm.activeBackendID?.rawValue ?? "",
            "backendName": vm.backendName ?? "",
            "canStep": vm.canStep,
            "queueCount": queue.queue.count,
            "queueIndex": (queue.currentIndex ?? -1) + 1,
        ]
        // Per-song playback source of the loaded song (null = follows the
        // global/session selection) and the currently available sources.
        dict["playbackSource"] = vm.transport.songPlaybackSource ?? NSNull()
        dict["playbackSourceFellBack"] = vm.transport.songPlaybackSourceFellBack
        dict["playbackSources"] = controlLibraryPlaybackSourceRows(
            selected: vm.transport.songPlaybackSource)
        return dict
    }

    // MARK: - Play / seek

    private func play(_ rest: [String]) async throws -> Any {
        if vm.backendChanging {
            throw ControlError.busy("backend is changing")
        }
        var path: String?
        var trackID: String?
        var sequence: Int?
        var index = 0
        while index < rest.count {
            let token = rest[index]
            switch token {
            case "--id":
                guard index + 1 < rest.count else {
                    throw ControlError.invalid("--id needs a value")
                }
                trackID = rest[index + 1]
                index += 2
            case "--sequence":
                guard index + 1 < rest.count else {
                    throw ControlError.invalid("--sequence needs a value")
                }
                sequence = try Self.parseSequence(rest[index + 1])
                index += 2
            default:
                if token.hasPrefix("--sequence=") {
                    sequence = try Self.parseSequence(String(token.dropFirst("--sequence=".count)))
                    index += 1
                } else if token.hasPrefix("--id=") {
                    trackID = String(token.dropFirst("--id=".count))
                    index += 1
                } else if token.hasPrefix("-") {
                    throw ControlError.invalid("unknown play option: \(token)")
                } else if path == nil {
                    path = token
                    index += 1
                } else {
                    throw ControlError.invalid("play takes at most one path")
                }
            }
        }
        if path != nil, trackID != nil {
            throw ControlError.invalid("play takes a path or --id, not both")
        }

        if let trackID {
            let entry = try track(trackID)
            guard let url = BookmarkResolver.resolve(entry.item).url else {
                throw ControlError.failed("track file is missing: \(trackID)")
            }
            if let sequence, let count = entry.segmentCount, count > 0, sequence > count {
                throw ControlError.invalid("--sequence \(sequence) exceeds segment count \(count)")
            }
            if let error = await vm.playNowReportingError(url: url, sequence: sequence.map { $0 - 1 }) {
                throw ControlError.failed(userFacingMessage(for: error))
            }
        } else if let path {
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ControlError.notFound("no such file: \(path)")
            }
            if let error = await vm.playNowReportingError(url: url, sequence: sequence.map { $0 - 1 }) {
                throw ControlError.failed(userFacingMessage(for: error))
            }
        } else if let sequence {
            // Re-load the current file at the requested segment.
            guard vm.hasSong, let url = vm.songMetadata?.url else {
                throw ControlError.failed("nothing loaded to play")
            }
            if let error = await vm.loadReportingError(url: url, sequence: sequence - 1) {
                throw ControlError.failed(userFacingMessage(for: error))
            }
        }
        if rest.isEmpty, !vm.hasSong { try await vm.transport.playOrThrow() }
        guard vm.hasSong else {
            throw ControlError.failed("could not load or play the song")
        }
        if await vm.engine.currentState() != .playing { try await vm.transport.playOrThrow() }
        var dict = await statusDict()
        if let path { dict["path"] = path }
        if let trackID { dict["id"] = trackID }
        if let sequence { dict["sequence"] = sequence }
        return dict
    }

    private func seek(_ rest: [String]) async throws -> Any {
        var relative = false
        var valueText: String?
        for token in rest {
            if token == "--relative" {
                relative = true
            } else if valueText == nil {
                valueText = token
            } else {
                throw ControlError.invalid("seek takes one time value")
            }
        }
        guard let valueText, let seconds = Self.parseTime(valueText), seconds.isFinite else {
            throw ControlError.invalid("seek needs seconds or m:ss")
        }
        guard vm.hasSong else {
            throw ControlError.failed("no song loaded")
        }
        var target = relative ? vm.displaySeconds + seconds : seconds
        if !relative, target < 0 {
            throw ControlError.invalid("seek target must not be negative")
        }
        if let duration = vm.durationSeconds, duration > 0 {
            target = min(max(target, 0), duration)
        } else {
            target = max(target, 0)
        }
        try await vm.transport.seekOrThrow(to: target)
        var dict = await statusDict()
        dict["positionSeconds"] = target
        dict["displaySeconds"] = target
        return dict
    }

    // MARK: - Volume / tempo / transpose / loop

    private func volume(_ rest: [String]) async throws -> Any {
        guard let arg = rest.first else { return await statusDict() }
        if arg == "--db" {
            guard rest.count == 2, let db = Double(rest[1]),
                (DesignTokens.volumeMinDB...DesignTokens.volumeMaxDB).contains(db)
            else { throw ControlError.invalid("volume --db requires -60...6 dB") }
            try await vm.setSessionMasterGain(db)
            return await statusDict()
        }
        try Self.requireCount(rest, 1, "volume")
        switch arg {
        case "mute":
            try await vm.setMasterMuted(true)
        case "unmute":
            try await vm.setMasterMuted(false)
        case "reset":
            try await vm.clearSessionMasterGain()
        default:
            guard let percent = Int(arg), (0...100).contains(percent) else {
                throw ControlError.invalid("volume requires 0...100 or --db dB")
            }
            if percent == 0 {
                try await vm.setMasterMuted(true)
            } else {
                try await vm.setSessionMasterGain(20 * log10(Double(percent) / 100))
            }
        }
        return await statusDict()
    }

    private func tempo(_ rest: [String]) async throws -> Any {
        guard let arg = rest.first else { return await statusDict() }
        try Self.requireCount(rest, 1, "tempo")
        let value: Double
        if arg == "reset" {
            value = 1.0
        } else {
            guard let parsed = Double(arg), parsed.isFinite,
                (DesignTokens.tempoMin...DesignTokens.tempoMax).contains(parsed)
            else {
                throw ControlError.invalid(
                    "tempo must be reset or \(DesignTokens.tempoMin)...\(DesignTokens.tempoMax)")
            }
            value = parsed
        }
        await vm.transport.setTempo(value, persist: false)
        guard vm.transport.tempoScale == value else {
            throw ControlError.failed("tempo was not applied")
        }
        return await statusDict()
    }

    private func transpose(_ rest: [String]) async throws -> Any {
        guard let arg = rest.first else { return await statusDict() }
        try Self.requireCount(rest, 1, "transpose")
        let value: Int
        if arg == "reset" {
            value = 0
        } else {
            guard let parsed = Int(arg),
                (DesignTokens.transposeMin...DesignTokens.transposeMax).contains(parsed)
            else {
                throw ControlError.invalid(
                    "transpose must be reset or \(DesignTokens.transposeMin)...\(DesignTokens.transposeMax)"
                )
            }
            value = parsed
        }
        await vm.transport.setTranspose(value)
        guard vm.transport.transpose == value else {
            throw ControlError.failed("transpose was not applied")
        }
        return await statusDict()
    }

    private func loop(_ rest: [String]) async throws -> Any {
        guard let arg = rest.first else { return await statusDict() }
        try Self.requireCount(rest, 1, "loop")
        let mode: LoopMode
        switch arg {
        case "off": mode = .off
        case "infinite": mode = .infinite
        case "toggle": mode = vm.transport.loopMode == .off ? .infinite : .off
        default:
            guard let count = Int(arg), count >= 1 else {
                throw ControlError.invalid("loop must be off|infinite|<count>=1|toggle")
            }
            mode = .count(count, fadeOutSeconds: 0)
        }
        try await vm.transport.setLoopMode(mode)
        return await statusDict()
    }

    // MARK: - Synth (backend)

    private func synth(_ rest: [String]) async throws -> Any {
        guard let sub = rest.first else {
            throw ControlError.invalid("synth needs list|use|fm|fluidsynth")
        }
        switch sub {
        case "fm":
            return try await synthFM(Array(rest.dropFirst()))
        case "fluidsynth":
            return try await synthFluidSynth(Array(rest.dropFirst()))
        case "list":
            try Self.requireCount(rest, 1, "synth list")
            let selection = vm.backendSelection
            var rows: [[String: Any]] = [
                [
                    "id": "automatic",
                    "name": "Automatic",
                    "selected": selection == .automatic,
                    "active": false,
                ]
            ]
            for id in BackendID.allCases where id.descriptor.hasMenuTitle {
                rows.append([
                    "id": id.rawValue,
                    "name": displayName(for: id),
                    "selected": selection == .fixed(id),
                    "active": vm.activeBackendID == id,
                ])
            }
            return rows
        case "use":
            try Self.requireCount(rest, 2, "synth use")
            if vm.backendChanging {
                throw ControlError.busy("backend is changing")
            }
            let target = rest[1]
            let selection: BackendSelection
            if target == "auto" || target == "automatic" {
                selection = .automatic
            } else if let id = BackendID(rawValue: target), id.descriptor.hasMenuTitle {
                selection = .fixed(id)
            } else {
                throw ControlError.invalid("unknown synth: \(target)")
            }
            let applied = try await vm.setSessionBackend(selection)
            guard applied else {
                throw ControlError.busy("backend is changing")
            }
            return await statusDict()
        default:
            throw ControlError.invalid("synth needs list|use|fm|fluidsynth")
        }
    }

    // MARK: - Synth FluidSynth (ProFX / GeneralUser mapping, persisted like the GUI)

    private func synthFluidSynth(_ rest: [String]) async throws -> [String: Any] {
        guard let sub = rest.first else {
            throw ControlError.invalid("synth fluidsynth needs status|profx|gu-mapping|quality")
        }
        func parseToggle(_ raw: String, current: Bool, label: String) throws -> Bool {
            switch raw {
            case "on": return true
            case "off": return false
            case "toggle": return !current
            default: throw ControlError.invalid("synth fluidsynth \(label) must be on|off|toggle")
            }
        }
        switch sub {
        case "status":
            try Self.requireCount(rest, 1, "synth fluidsynth status")
        case "profx":
            try Self.requireCount(rest, 2, "synth fluidsynth profx on|off|toggle")
            var next = vm.settings.fluidSynthOptions
            next.proFXEnabled = try parseToggle(rest[1], current: next.proFXEnabled, label: "profx")
            try await vm.applyFluidSynthOptions(next)
        case "gu-mapping":
            try Self.requireCount(rest, 2, "synth fluidsynth gu-mapping on|off|toggle")
            var next = vm.settings.fluidSynthOptions
            next.generalUserMappingEnabled = try parseToggle(
                rest[1], current: next.generalUserMappingEnabled, label: "gu-mapping")
            try await vm.applyFluidSynthOptions(next)
        case "quality":
            try Self.requireCount(rest, 2, "synth fluidsynth quality normal|high|toggle")
            var next = vm.settings.fluidSynthOptions
            switch rest[1] {
            case "normal": next.quality = .normal
            case "high": next.quality = .high
            case "toggle": next.quality = next.quality == .high ? .normal : .high
            default:
                throw ControlError.invalid(
                    "synth fluidsynth quality must be normal|high|toggle")
            }
            try await vm.applyFluidSynthOptions(next)
        default:
            throw ControlError.invalid("synth fluidsynth needs status|profx|gu-mapping|quality")
        }
        let active = await vm.engine.liveBackendID() == .fluidsynth
        let opts = vm.settings.fluidSynthOptions
        return [
            "proFX": opts.proFXEnabled,
            "generalUserMapping": opts.generalUserMappingEnabled,
            "quality": opts.quality.rawValue,
            "active": active,
        ]
    }

    // MARK: - Synth FM (OPL3 mode / WOPL bank, persisted like the GUI)

    /// `synth fm status|mode <original|professional>|bank <abs .wopl|reset>`.
    /// Every success answers the FM status dict; mutations go through
    /// the GUI application pipeline (`PlayerViewModel` FM methods), so
    /// they persist and never touch the session backend selection.
    private func synthFM(_ rest: [String]) async throws -> [String: Any] {
        guard let sub = rest.first else {
            throw ControlError.invalid("synth fm needs status|mode|bank")
        }
        switch sub {
        case "status":
            try Self.requireCount(rest, 1, "synth fm status")
        case "mode":
            try Self.requireCount(rest, 2, "synth fm mode original|professional")
            guard let mode = OPL3Mode(rawValue: rest[1]) else {
                throw ControlError.invalid("synth fm mode must be original|professional")
            }
            try await vm.applyOplMode(mode)
        case "bank":
            try Self.requireCount(rest, 2, "synth fm bank <absolute-path.wopl|reset>")
            let url = rest[1] == "reset" ? nil : try Self.validatedBankURL(rest[1])
            try await vm.applyOplBank(url, validate: true)
        default:
            throw ControlError.invalid("synth fm needs status|mode|bank")
        }
        let active = await vm.engine.liveBackendID() == .ymf262
        let mode = vm.settings.oplMode
        return [
            "mode": mode.rawValue,
            "chips": mode == .original ? 1 : 12,
            "bankPath": (vm.settings.resolvedOplBankPath as Any?) ?? NSNull(),
            "active": active,
        ]
    }

    private static func validatedBankURL(_ path: String) throws -> URL {
        guard path.hasPrefix("/") else {
            throw ControlError.invalid("synth fm bank requires an absolute path")
        }
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension.lowercased() == "wopl" else {
            throw ControlError.invalid("synth fm bank requires a .wopl file")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw ControlError.notFound("bank file not found: \(path)")
        }
        guard !isDirectory.boolValue else {
            throw ControlError.invalid("synth fm bank path is a directory: \(path)")
        }
        return url
    }

    // MARK: - Channels

    private func channel(_ rest: [String]) async throws -> Any {
        guard let sub = rest.first else {
            throw ControlError.invalid("channel needs list|mute|unmute|solo|unsolo|reset")
        }
        switch sub {
        case "list":
            try Self.requireCount(rest, 1, "channel list")
            return channelRows()
        case "reset":
            try Self.requireCount(rest, 1, "channel reset")
            try await vm.transport.resetChannelMuteSolo()
            return channelRows()
        case "mute", "unmute", "solo", "unsolo":
            guard rest.count == 2 || rest.count == 3 else {
                throw ControlError.invalid("channel \(sub) [port] <channel>")
            }
            let (port, channel) = try Self.parsePortChannel(
                rest.count == 2 ? "1" : rest[1], rest[rest.count - 1])
            switch sub {
            case "mute":
                try await vm.transport.setMuteOrThrow(
                    sourcePort: port, sourceChannel: channel, muted: true)
            case "unmute":
                try await vm.transport.setMuteOrThrow(
                    sourcePort: port, sourceChannel: channel, muted: false)
            case "solo":
                try await vm.transport.setSoloOrThrow(
                    sourcePort: port, sourceChannel: channel, soloed: true)
            default:
                try await vm.transport.setSoloOrThrow(
                    sourcePort: port, sourceChannel: channel, soloed: false)
            }
            return channelRows()
        default:
            throw ControlError.invalid("channel needs list|mute|unmute|solo|unsolo|reset")
        }
    }

    /// One row per source (port, channel), 1-based, in telemetry order;
    /// muted/soloed sources without telemetry still appear. `presetName` is
    /// the GUI staff display name (`StaffState.displayName`): MT-32 song
    /// names win, generic `Program N` live names fall back to the score
    /// part, and paused playback keeps the part name unless programs match.
    func channelRows(forMonitor: Bool = false) -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var seen = Set<UInt16>()
        func key(_ port: UInt8, _ channel: UInt8) -> UInt16 {
            UInt16(port) << 8 | UInt16(channel)
        }
        let snapshots = forMonitor ? vm.staffChannels : vm.channels
        let order = forMonitor && vm.channels.isEmpty ? vm.staffKeys : vm.channelOrder
        let segment = vm.scoreSnapshot?.segments.first { $0.index == vm.position.segment }
        let showEmpty = vm.settings.showEmptyChannels
        let parts = ScoreLayoutModel.partsByStaff(segment, showEmpty: showEmpty)
        // Filter by the whole segment, never by current peaks or the visible note window.
        let hideUnused = forMonitor && !showEmpty && segment != nil
        let playing = vm.transport.isPlaying
        for destKey in order {
            guard let snap = snapshots[destKey] else { continue }
            let part = parts[StaffID(port: destKey.destPort, channel: destKey.destChannel)]
            if hideUnused && part == nil { continue }
            let presetName = StaffState.displayName(part: part, live: snap, playing: playing)
            let customPreset = forMonitor ? ChannelEffects.customPresetRow(snap, vm: vm)?.value : nil
            let effects = forMonitor ? ChannelEffects.rows(snap).map {
                ["label": $0.label, "value": $0.value]
            } : []
            for source in snap.sourceChannels {
                let k = key(source.port, source.channel)
                guard seen.insert(k).inserted else { continue }
                var row: [String: Any] = [
                    "index": rows.count + 1,
                    "port": Int(source.port) + 1,
                    "channel": Int(source.channel) + 1,
                    "backend": snap.key.backend.rawValue,
                    "destPort": Int(snap.key.destPort) + 1,
                    "destChannel": Int(snap.key.destChannel) + 1,
                    "program": Int(snap.program),
                    "presetName": presetName,
                    "isDrum": snap.isDrum,
                    "volume": Int(snap.volume),
                    "pan": Int(snap.pan),
                    "peakL": Double(snap.peakL),
                    "peakR": Double(snap.peakR),
                    "muted": vm.transport.mutedSources.contains(k),
                    "soloed": vm.transport.soloedSources.contains(k),
                ]
                if let customPreset { row["customPreset"] = customPreset }
                if !effects.isEmpty { row["effects"] = effects }
                rows.append(row)
            }
        }
        // Retain unmapped mute/solo controls for CLI callers, not as extra score rows.
        if hideUnused { return rows }
        for k in vm.transport.mutedSources.union(vm.transport.soloedSources).sorted()
        where !seen.contains(k) {
            rows.append([
                "index": rows.count + 1,
                "port": Int(k >> 8) + 1,
                "channel": Int(k & 0xff) + 1,
                "backend": "",
                "destPort": 0,
                "destChannel": 0,
                "program": 0,
                "presetName": "",
                "isDrum": false,
                "volume": 0,
                "pan": 0,
                "peakL": 0.0,
                "peakR": 0.0,
                "muted": vm.transport.mutedSources.contains(k),
                "soloed": vm.transport.soloedSources.contains(k),
            ])
        }
        return rows
    }

    // MARK: - Parsing helpers

    private static func requireNoExtra(_ rest: [String], _ verb: String) throws {
        guard rest.isEmpty else {
            throw ControlError.invalid("\(verb) takes no arguments")
        }
    }

    private static func requireCount(_ rest: [String], _ count: Int, _ usage: String) throws {
        guard rest.count == count else {
            throw ControlError.invalid("usage: \(usage)")
        }
    }

    private static func parseSequence(_ text: String) throws -> Int {
        guard let value = Int(text), value >= 1 else {
            throw ControlError.invalid("--sequence must be a positive 1-based index")
        }
        return value
    }

    /// Seconds ("90", "90.5", "-10") or clock ("1:30", "1:02:03").
    private static func parseTime(_ text: String) -> Double? {
        if !text.contains(":") {
            return Double(text)
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var seconds = 0.0
        var multiplier = 1.0
        for part in parts.reversed() {
            guard let value = Double(part), value >= 0 else { return nil }
            seconds += value * multiplier
            multiplier *= 60
        }
        return seconds
    }

    /// 1-based human port/channel → 0-based MIDI numbers.
    private static func parsePortChannel(_ portText: String, _ channelText: String) throws -> (
        UInt8, UInt8
    ) {
        guard let port = Int(portText), (1...255).contains(port) else {
            throw ControlError.invalid("port must be 1...255")
        }
        guard let channel = Int(channelText), (1...16).contains(channel) else {
            throw ControlError.invalid("channel must be 1...16")
        }
        return (UInt8(port - 1), UInt8(channel - 1))
    }
}
