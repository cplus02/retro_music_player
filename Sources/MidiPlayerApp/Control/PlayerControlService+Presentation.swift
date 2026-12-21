// SPDX-License-Identifier: GPL-3.0-or-later
// `view` / `soundstage` control verbs: GUI navigation (pages, mini
// player, search, score, instrument inspector) through the shared
// AppCommandActions presentation state the main window mirrors, and
// SoundStage adjustments through the session-only immediate path —
// the CLI never writes a persisted setting.

import AppKit
import Foundation
import MidiAudio

extension PlayerControlService {
    public static var presentationHelp: [String] {
        [
            "view",
            "view status",
            "view now-playing",
            "view synth <mt32|gs|xg|gm2|gm|play5|unidentified>",
            "view playlist <uuid|index>",
            "view mini-player [on|off|toggle]",
            "view main",
            "view search [<text...>]",
            "view score",
            "view score-zoom <0.5|1|2|in|out|reset>",
            "view instruments [<channel 1-16>|close]",
            "view soundstage-panel [on|off|toggle]",
            "soundstage",
            "soundstage status",
            "soundstage enable|disable|toggle",
            "soundstage space <off|studio|jazz-club|chamber|concert-hall|cathedral|custom>",
            "soundstage space-amount <0..1|percent>",
            "soundstage seat <front|middle|back>",
            "soundstage eq-preset <flat|classical|jazz|vintage-warm|bass-boost|vocal-clarity|night-quiet|custom>",
            "soundstage eq <low|mid|high> <dB>",
            "soundstage eq-band <1-10> <dB>",
            "soundstage stereo-width <0..1.5|percent>",
            "soundstage song-reverb <untouched|auto|manual> [percent]",
            "soundstage crossfeed <on|off|toggle>",
            "soundstage loudness <on|off|toggle>",
            "soundstage auto-headroom <on|off|toggle>",
            "soundstage panel <on|off|toggle>",
            "soundstage reset",
        ]
    }

    /// Entry point. `args` carries the leading `view` / `soundstage`
    /// verb (the `presentation` alias is accepted too).
    public func presentation(_ args: [String]) async throws -> Any {
        var rest = args
        guard let verb = rest.first else { return presentationState() }
        rest.removeFirst()
        switch verb {
        case "view":
            return try viewCommand(rest)
        case "soundstage":
            return try soundStageCommand(rest)
        default:
            // Alias / direct subcommand form: treat the whole array as a
            // `view` tail unless it starts with a soundstage subcommand.
            return try viewCommand(args)
        }
    }

    // MARK: - View navigation

    private func viewCommand(_ args: [String]) throws -> Any {
        guard let sub = args.first else { return presentationState() }
        let tail = Array(args.dropFirst())
        switch sub {
        case "status", "list":
            try requireEmpty(tail, usage: "view status")
            return presentationState()
        case "now-playing", "nowplaying", "show":
            if sub == "show", let target = tail.first {
                // `view show <target...>` shares the direct verbs below.
                return try viewCommand([target] + Array(tail.dropFirst()))
            }
            try requireEmpty(tail, usage: "view now-playing")
            showPage(.nowPlaying)
            return presentationState()
        case "synth":
            guard tail.count == 1 else {
                throw ControlError.invalid(
                    "Usage: view synth <mt32|gs|xg|gm2|gm|play5|unidentified>")
            }
            showPage(.synthCategory(try synthCategory(tail[0])))
            return presentationState()
        case "playlist":
            guard tail.count == 1 else {
                throw ControlError.invalid("Usage: view playlist <uuid|index>")
            }
            showPage(.playlist(try playlistID(tail[0])))
            return presentationState()
        case "mini-player", "miniplayer", "mini":
            return try miniPlayerCommand(tail)
        case "main", "window":
            try requireEmpty(tail, usage: "view main")
            actions.showMainWindow?()
            actions.miniPlayerActive = false
            return presentationState()
        case "search":
            actions.showMainWindow?()
            actions.miniPlayerActive = false
            let query = tail.joined(separator: " ")
            actions.searchQuery = query
            actions.searchPresented = !query.isEmpty
            return presentationState()
        case "score":
            guard tail.isEmpty else {
                throw ControlError.invalid("Usage: view score-zoom <0.5|1|2|in|out|reset>")
            }
            showPage(.nowPlaying)
            return presentationState()
        case "score-zoom":
            guard tail.count == 1 else {
                throw ControlError.invalid("Usage: view score-zoom <0.5|1|2|in|out|reset>")
            }
            showPage(.nowPlaying)
            actions.scoreZoom = try scoreZoom(tail[0])
            return presentationState()
        case "instruments", "instrument":
            showPage(.nowPlaying)
            if tail.isEmpty {
                actions.instrumentChannel = firstInstrumentChannel()
            } else if tail == ["close"] {
                actions.instrumentChannel = nil
            } else if tail.count == 1 {
                actions.instrumentChannel = try instrumentChannel(tail[0])
            } else {
                throw ControlError.invalid("Usage: view instruments [<channel 1-16>|close]")
            }
            return presentationState()
        case "soundstage-panel":
            let on = try panelState(tail, current: actions.soundStagePanelVisible)
            if on { showPage(.nowPlaying) }
            actions.soundStagePanelVisible = on
            return presentationState()
        default:
            throw ControlError.invalid(
                "unknown view subcommand '\(sub)'; use one of: status now-playing synth playlist "
                    + "mini-player main search score score-zoom instruments soundstage-panel"
            )
        }
    }

    private func miniPlayerCommand(_ args: [String]) throws -> Any {
        let on: Bool
        switch args.first {
        case nil, "toggle":
            on = !miniPlayerIsActive
        case "on", "show", "open", "true", "1":
            on = true
        case "off", "hide", "close", "false", "0":
            on = false
        default:
            throw ControlError.invalid("Usage: view mini-player [on|off|toggle]")
        }
        guard args.count <= 1 else {
            throw ControlError.invalid("Usage: view mini-player [on|off|toggle]")
        }
        if on {
            actions.miniPlayerActive = true
            actions.enterMiniPlayer?()
        } else {
            exitMini()
        }
        return presentationState()
    }

    // MARK: - SoundStage (immediate, session-only)

    private func soundStageCommand(_ args: [String]) throws -> Any {
        guard let sub = args.first else { return soundStageState() }
        let tail = Array(args.dropFirst())
        switch sub {
        case "status", "list", "show":
            try requireEmpty(tail, usage: "soundstage status")
            return soundStageState()
        case "enable", "on":
            try requireEmpty(tail, usage: "soundstage enable")
            vm.updateSoundStageImmediate { $0.enabled = true }
        case "disable", "off":
            try requireEmpty(tail, usage: "soundstage disable")
            vm.updateSoundStageImmediate { $0.enabled = false }
        case "toggle":
            try requireEmpty(tail, usage: "soundstage toggle")
            let current = vm.soundStage.enabled
            vm.updateSoundStageImmediate { $0.enabled = !current }
        case "space":
            guard tail.count == 1 else {
                throw ControlError.invalid(
                    "Usage: soundstage space <off|studio|jazz-club|chamber|concert-hall|cathedral|custom>"
                )
            }
            let choice = try spaceChoice(tail[0])
            vm.updateSoundStageImmediate { $0.selectSpace(choice) }
        case "space-amount":
            guard tail.count == 1 else {
                throw ControlError.invalid("Usage: soundstage space-amount <0..1|percent>")
            }
            let amount = try fraction(
                tail[0], maxFraction: 1, usage: "soundstage space-amount <0..1|percent>")
            vm.updateSoundStageImmediate { $0.spaceAmount = amount }
        case "seat":
            guard tail.count == 1 else {
                throw ControlError.invalid("Usage: soundstage seat <front|middle|back>")
            }
            let seat = try seatValue(tail[0])
            vm.updateSoundStageImmediate { $0.seat = seat }
        case "eq-preset":
            guard tail.count == 1 else {
                throw ControlError.invalid(
                    "Usage: soundstage eq-preset <flat|classical|jazz|vintage-warm|bass-boost|vocal-clarity|night-quiet|custom>"
                )
            }
            let preset = try eqPreset(tail[0])
            vm.updateSoundStageImmediate { $0.selectEQPreset(preset) }
        case "eq":
            guard tail.count == 2, let gain = finiteDouble(tail[1]) else {
                throw ControlError.invalid("Usage: soundstage eq <low|mid|high> <dB>")
            }
            try requireGain(gain)
            switch tail[0].lowercased() {
            case "low": vm.updateSoundStageImmediate { $0.setSimpleEQ(low: Float(gain)) }
            case "mid": vm.updateSoundStageImmediate { $0.setSimpleEQ(mid: Float(gain)) }
            case "high": vm.updateSoundStageImmediate { $0.setSimpleEQ(high: Float(gain)) }
            default:
                throw ControlError.invalid("Usage: soundstage eq <low|mid|high> <dB>")
            }
        case "eq-band":
            guard tail.count == 2, let band = Int(tail[0]), (1...10).contains(band),
                let gain = finiteDouble(tail[1])
            else {
                throw ControlError.invalid("Usage: soundstage eq-band <1-10> <dB>")
            }
            try requireGain(gain)
            vm.updateSoundStageImmediate { $0.setBand(band - 1, gainDB: Float(gain)) }
        case "stereo-width":
            guard tail.count == 1 else {
                throw ControlError.invalid("Usage: soundstage stereo-width <0..1.5|percent>")
            }
            let width = try fraction(
                tail[0], maxFraction: 1.5, usage: "soundstage stereo-width <0..1.5|percent>")
            vm.updateSoundStageImmediate { $0.stereoWidth = width }
        case "song-reverb":
            try songReverbCommand(tail)
        case "crossfeed":
            let on = try boolToggle(
                tail, current: vm.soundStage.headphoneCrossfeed,
                usage: "soundstage crossfeed <on|off|toggle>")
            vm.updateSoundStageImmediate { $0.headphoneCrossfeed = on }
        case "loudness":
            let on = try boolToggle(
                tail, current: vm.soundStage.loudnessMatch,
                usage: "soundstage loudness <on|off|toggle>")
            vm.updateSoundStageImmediate { $0.loudnessMatch = on }
        case "auto-headroom":
            let on = try boolToggle(
                tail, current: vm.soundStage.eq.autoHeadroom,
                usage: "soundstage auto-headroom <on|off|toggle>")
            vm.updateSoundStageImmediate { $0.eq.autoHeadroom = on }
        case "panel":
            let on = try panelState(tail, current: actions.soundStagePanelVisible)
            if on { showPage(.nowPlaying) }
            actions.soundStagePanelVisible = on
        case "reset":
            try requireEmpty(tail, usage: "soundstage reset")
            vm.resetSoundStageToSettings()
        default:
            throw ControlError.invalid(
                "unknown soundstage subcommand '\(sub)'; use one of: status enable disable toggle "
                    + "space space-amount seat eq-preset eq eq-band stereo-width song-reverb "
                    + "crossfeed loudness auto-headroom panel reset")
        }
        return soundStageState()
    }

    private func songReverbCommand(_ args: [String]) throws {
        guard (1...2).contains(args.count) else {
            throw ControlError.invalid(
                "Usage: soundstage song-reverb <untouched|auto|manual> [percent]")
        }
        let mode: SongReverbMode
        switch args[0].lowercased() {
        case "untouched": mode = .untouched
        case "auto": mode = .auto
        case "manual": mode = .manual
        default:
            throw ControlError.invalid(
                "Usage: soundstage song-reverb <untouched|auto|manual> [percent]")
        }
        var percent: Double?
        if args.count == 2 {
            guard mode == .manual else {
                throw ControlError.invalid(
                    "A percent only applies with `manual`: soundstage song-reverb manual <percent>")
            }
            guard let value = finiteDouble(args[1]), (0...150).contains(value) else {
                throw ControlError.invalid("song-reverb percent must be 0...150")
            }
            percent = value
        }
        vm.updateSoundStageImmediate { stage in
            stage.setSongReverbMode(mode)
            if let percent { stage.setSongReverbPercent(percent) }
        }
    }

    // MARK: - State dictionaries

    private func presentationState() -> [String: Any] {
        var playlistID = ""
        var playlistName = ""
        var category = ""
        switch actions.page {
        case .nowPlaying:
            break
        case .synthCategory(let value):
            category = value.rawValue
        case .playlist(let id):
            playlistID = id.uuidString
            playlistName = vm.playlistStore.summaries.first { $0.id == id }?.name ?? ""
        }
        let stage = vm.soundStage
        let simple = stage.simpleEQ
        return [
            "page": actions.page.token,
            "headless": NSApp?.activationPolicy() == .accessory,
            "mainWindowVisible": NSApp?.windows.contains {
                $0.identifier?.rawValue == MiniPlayerMode.mainID && $0.isVisible
            } ?? false,
            "miniPlayer": miniPlayerIsActive,
            "searchQuery": actions.searchQuery,
            "searchPresented": actions.searchPresented,
            "soundStagePanelVisible": actions.soundStagePanelVisible,
            "scoreZoom": actions.scoreZoom ?? vm.settings.scoreZoom,
            "instrumentChannel": actions.instrumentChannel ?? 0,
            "instrumentsOpen": actions.instrumentChannel != nil,
            "playlistID": playlistID,
            "playlistName": playlistName,
            "synthCategory": category,
            "playlists": vm.playlistStore.summaries.map { summary in
                [
                    "index": vm.playlistStore.summaries.firstIndex { $0.id == summary.id }.map {
                        $0 + 1
                    } ?? 0,
                    "id": summary.id.uuidString,
                    "name": summary.name,
                    "count": summary.count,
                ] as [String: Any]
            },
            "synthCategories": SynthCategory.allCases.map(\.rawValue),
            "soundStage": soundStageState(),
            "simpleEQ": [
                "low": Double(simple.low), "mid": Double(simple.mid), "high": Double(simple.high),
            ] as [String: Any],
        ]
    }

    private func soundStageState() -> [String: Any] {
        let stage = vm.soundStage
        let simple = stage.simpleEQ
        let custom = stage.customSpace
        let reverbPercent = Double(stage.songReverbScale ?? 1) * 100
        return [
            "enabled": stage.enabled,
            "space": spaceToken(stage.currentSpace),
            "spaceAmount": Double(stage.spaceAmount),
            "seat": seatToken(stage.seat),
            "eqPreset": eqPresetToken(stage.eq.preset),
            "eqBands": stage.eq.validatedGains.map { Double($0) },
            "bandTitles": SoundStageVocab.bandTitles,
            "simpleEQ": [
                "low": Double(simple.low), "mid": Double(simple.mid), "high": Double(simple.high),
            ] as [String: Any],
            "autoHeadroom": stage.eq.autoHeadroom,
            "stereoWidth": Double(stage.stereoWidth),
            "headphoneCrossfeed": stage.headphoneCrossfeed,
            "loudnessMatch": stage.loudnessMatch,
            "songReverbMode": songReverbToken(stage.songReverbMode),
            "songReverbPercent": reverbPercent,
            "songReverbAdjustable": vm.songReverbAdjustable,
            "customSpace": [
                "preDelayMs": custom.preDelayMs,
                "rt60": custom.rt60,
                "hfRatio": custom.hfRatio,
                "erLevelDB": custom.erLevelDB,
                "lateLevelDB": custom.lateLevelDB,
                "wetHPFHz": custom.wetHPFHz,
                "wetLPFHz": custom.wetLPFHz,
                "diffusion": custom.diffusion,
            ] as [String: Any],
            "persisted": false,
        ]
    }

    // MARK: - Navigation helpers

    private var miniPlayerIsActive: Bool {
        MiniPlayerMode.isActive || actions.miniPlayerActive
    }

    private func showPage(_ page: PresentationPage) {
        actions.showMainWindow?()
        actions.miniPlayerActive = false
        actions.page = page
    }

    private func exitMini() {
        guard miniPlayerIsActive else { return }
        actions.miniPlayerActive = false
        actions.exitMiniPlayer?()
    }

    private func firstInstrumentChannel() -> Int {
        // The score's first staff channel (port 1) when telemetry knows
        // one; channel 1 is the documented fallback and the score view
        // ignores a request for a row that does not exist.
        guard
            let key = vm.staffChannels.keys.min(by: {
                ($0.destPort, $0.destChannel) < ($1.destPort, $1.destChannel)
            })
        else { return 1 }
        return Int(key.destChannel) + 1
    }

    private func synthCategory(_ raw: String) throws -> SynthCategory {
        switch raw.lowercased() {
        case "mt32", "mt-32": return .mt32
        case "gs": return .gs
        case "xg": return .xg
        case "gm2": return .gm2
        case "gm", "gm1": return .gm
        case "play5": return .play5
        case "unidentified": return .unidentified
        default:
            throw ControlError.invalid(
                "Unknown synth category '\(raw)'; use mt32 gs xg gm2 gm play5 unidentified")
        }
    }

    private func playlistID(_ token: String) throws -> UUID {
        let summaries = vm.playlistStore.summaries
        if let uuid = UUID(uuidString: token) {
            guard summaries.contains(where: { $0.id == uuid }) else {
                throw ControlError.notFound("Unknown playlist: \(token)")
            }
            return uuid
        }
        guard let index = Int(token), index > 0, index <= summaries.count else {
            if Int(token) != nil {
                throw ControlError.notFound("No playlist at index \(token)")
            }
            throw ControlError.invalid("Usage: view playlist <uuid|index>")
        }
        return summaries[index - 1].id
    }

    private func scoreZoom(_ token: String) throws -> Double {
        let steps = ScoreNavigation.zoomSteps.map { Double($0) }
        let current = actions.scoreZoom ?? vm.settings.scoreZoom
        switch token.lowercased() {
        case "in":
            guard let next = steps.first(where: { $0 > current }) ?? steps.last else {
                throw ControlError.invalid("score zoom is already at its maximum")
            }
            return next
        case "out":
            guard let next = steps.last(where: { $0 < current }) ?? steps.first else {
                throw ControlError.invalid("score zoom is already at its minimum")
            }
            return next
        case "reset":
            return 1
        default:
            guard let value = finiteDouble(token), steps.contains(value) else {
                throw ControlError.invalid("score zoom must be one of 0.5 1 2 (or in|out|reset)")
            }
            return value
        }
    }

    private func instrumentChannel(_ token: String) throws -> Int {
        guard let value = Int(token), (1...16).contains(value) else {
            throw ControlError.invalid("instrument channel must be 1...16")
        }
        return value
    }

    // MARK: - SoundStage value parsing

    private func spaceChoice(_ token: String) throws -> SpaceChoice {
        switch token.lowercased() {
        case "off": return .off
        case "studio": return .studio
        case "jazz-club", "jazzclub": return .jazzClub
        case "chamber": return .chamber
        case "concert-hall", "concerthall": return .concertHall
        case "cathedral": return .cathedral
        case "custom": return .custom
        default:
            throw ControlError.invalid(
                "Unknown space '\(token)'; use off studio jazz-club chamber concert-hall cathedral custom"
            )
        }
    }

    private func spaceToken(_ choice: SpaceChoice) -> String {
        switch choice {
        case .off: return "off"
        case .studio: return "studio"
        case .jazzClub: return "jazz-club"
        case .chamber: return "chamber"
        case .concertHall: return "concert-hall"
        case .cathedral: return "cathedral"
        case .custom: return "custom"
        }
    }

    private func seatValue(_ token: String) throws -> ListeningSeat {
        switch token.lowercased() {
        case "front": return .front
        case "middle": return .middle
        case "back": return .back
        default:
            throw ControlError.invalid("Unknown seat '\(token)'; use front middle back")
        }
    }

    private func seatToken(_ seat: ListeningSeat) -> String {
        switch seat {
        case .front: return "front"
        case .middle: return "middle"
        case .back: return "back"
        }
    }

    private func eqPreset(_ token: String) throws -> EQPreset {
        switch token.lowercased() {
        case "flat": return .flat
        case "classical": return .classical
        case "jazz": return .jazz
        case "vintage-warm", "vintagewarm": return .vintageWarm
        case "bass-boost", "bassboost": return .bassBoost
        case "vocal-clarity", "vocalclarity": return .vocalClarity
        case "night-quiet", "nightquiet": return .nightQuiet
        case "custom": return .custom
        default:
            throw ControlError.invalid(
                "Unknown EQ preset '\(token)'; use flat classical jazz vintage-warm bass-boost vocal-clarity night-quiet custom"
            )
        }
    }

    private func eqPresetToken(_ preset: EQPreset) -> String {
        switch preset {
        case .flat: return "flat"
        case .classical: return "classical"
        case .jazz: return "jazz"
        case .vintageWarm: return "vintage-warm"
        case .bassBoost: return "bass-boost"
        case .vocalClarity: return "vocal-clarity"
        case .nightQuiet: return "night-quiet"
        case .custom: return "custom"
        }
    }

    private func songReverbToken(_ mode: SongReverbMode) -> String {
        switch mode {
        case .untouched: return "untouched"
        case .auto: return "auto"
        case .manual: return "manual"
        }
    }

    // MARK: - Small shared helpers

    private func requireEmpty(_ args: [String], usage: String) throws {
        guard args.isEmpty else { throw ControlError.invalid("Usage: \(usage)") }
    }

    private func finiteDouble(_ token: String) -> Double? {
        guard let value = Double(token), value.isFinite else { return nil }
        return value
    }

    private func requireGain(_ gain: Double) throws {
        guard (-12...12).contains(gain) else {
            throw ControlError.invalid("EQ gain must be -12...12 dB")
        }
    }

    /// Fraction in `0...maxFraction`, or a percent above it (`50` = 50%).
    private func fraction(_ token: String, maxFraction: Double, usage: String) throws -> Float {
        guard let raw = finiteDouble(token) else {
            throw ControlError.invalid("Usage: \(usage)")
        }
        let value = raw <= maxFraction ? raw : raw / 100
        guard value >= 0, value <= maxFraction else {
            throw ControlError.invalid("Usage: \(usage)")
        }
        return Float(value)
    }

    private func boolToggle(_ args: [String], current: Bool, usage: String) throws -> Bool {
        guard args.count == 1 else { throw ControlError.invalid("Usage: \(usage)") }
        switch args[0].lowercased() {
        case "on", "true", "1": return true
        case "off", "false", "0": return false
        case "toggle": return !current
        default: throw ControlError.invalid("Usage: \(usage)")
        }
    }

    private func panelState(_ args: [String], current: Bool) throws -> Bool {
        switch args.first {
        case nil:
            return true
        case "on", "show", "open", "true", "1":
            return true
        case "off", "hide", "close", "false", "0":
            return false
        case "toggle":
            return !current
        default:
            throw ControlError.invalid("Usage: view soundstage-panel [on|off|toggle]")
        }
    }
}
