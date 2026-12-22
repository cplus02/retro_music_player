// SPDX-License-Identifier: GPL-3.0-or-later
// `view` / `soundstage` control verbs: GUI navigation (pages, mini
// player, search, score, instrument inspector) through the shared
// AppCommandActions presentation state the main window mirrors, and
// persistent listening effects shared with the mixer settings panel.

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
            "soundstage eq-band <1-10> <-12..12 dB>",
            "soundstage stereo-width <0..2|0%..200%>",
            "soundstage reverb-mix <0..1|0%..100%>",
            "soundstage crossfeed <on|off|toggle>",
            "soundstage panel [on|off|toggle]",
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

    // MARK: - Shared mixer

    private func soundStageCommand(_ args: [String]) throws -> Any {
        guard let sub = args.first else { return soundStageState() }
        let tail = Array(args.dropFirst())
        switch sub {
        case "status", "list", "show":
            try requireEmpty(tail, usage: "soundstage status")
        case "eq-band":
            guard tail.count == 2, let band = Int(tail[0]), (1...10).contains(band),
                let gain = finiteDouble(tail[1])
            else {
                throw ControlError.invalid("Usage: soundstage eq-band <1-10> <-12..12 dB>")
            }
            try requireGain(gain)
            vm.updateMixerSettings { $0.eqDB[band - 1] = Float(gain) }
        case "stereo-width":
            let width = try fraction(
                tail, maxFraction: 2, usage: "soundstage stereo-width <0..2|0%..200%>")
            vm.updateMixerSettings { $0.width = width }
        case "reverb-mix":
            let mix = try fraction(
                tail, maxFraction: 1, usage: "soundstage reverb-mix <0..1|0%..100%>")
            vm.updateMixerSettings { $0.reverbMix = mix }
        case "crossfeed":
            let on = try boolToggle(
                tail, current: vm.mixerSettings.crossfeed,
                usage: "soundstage crossfeed <on|off|toggle>")
            vm.updateMixerSettings { $0.crossfeed = on }
        case "panel":
            let on = try panelState(tail, current: actions.soundStagePanelVisible)
            if on { showPage(.nowPlaying) }
            actions.soundStagePanelVisible = on
        case "reset":
            try requireEmpty(tail, usage: "soundstage reset")
            vm.updateMixerSettings { $0 = MixerSettings() }
        default:
            throw ControlError.invalid(
                "unknown soundstage subcommand '\(sub)'; use one of: status eq-band "
                    + "stereo-width reverb-mix crossfeed panel reset")
        }
        return soundStageState()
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
        ]
    }

    private func soundStageState() -> [String: Any] {
        let mixer = vm.mixerSettings
        return [
            "enabled": vm.mixerEffectsActive,
            "eqBands": mixer.eqDB.map { Double($0) },
            "bandTitles": MixerSettings.bandTitles,
            "stereoWidth": Double(mixer.width),
            "reverbMix": Double(mixer.reverbMix),
            "headphoneCrossfeed": mixer.crossfeed,
            "panelVisible": actions.soundStagePanelVisible,
            "persisted": true,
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

    /// Require a percent sign so an out-of-range ratio can't silently become a tiny mix.
    private func fraction(_ args: [String], maxFraction: Double, usage: String) throws -> Float {
        guard args.count == 1, let token = args.first else {
            throw ControlError.invalid("Usage: \(usage)")
        }
        let percent = token.hasSuffix("%")
        guard let raw = finiteDouble(percent ? String(token.dropLast()) : token),
            (0...(percent ? maxFraction * 100 : maxFraction)).contains(raw)
        else { throw ControlError.invalid("Usage: \(usage)") }
        return Float(percent ? raw / 100 : raw)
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
        guard args.count <= 1 else {
            throw ControlError.invalid("Usage: soundstage panel [on|off|toggle]")
        }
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
