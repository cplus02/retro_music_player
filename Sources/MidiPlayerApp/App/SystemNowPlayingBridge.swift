// SPDX-License-Identifier: GPL-3.0-or-later
// System bridge for the Now Playing coordinator (executable layer only):
// MPRemoteCommandCenter targets + MPNowPlayingInfoCenter card. Installed
// once from the main window's onAppear (never in unit tests) and removed
// on application termination so Control Center keeps no stale card.

import AppKit
import MediaPlayer
import MidiPlayerAppKit

@MainActor
final class SystemNowPlayingBridge: NowPlayingBackend {
    private static var installed: SystemNowPlayingBridge?
    private static weak var coordinator: NowPlayingCoordinator?

    /// App-lifecycle install; idempotent (one registration no matter how
    /// often the main window appears).
    static func installIfNeeded(viewModel: PlayerViewModel) {
        guard installed == nil else { return }
        let bridge = SystemNowPlayingBridge()
        installed = bridge
        coordinator = viewModel.nowPlaying
        viewModel.nowPlaying.attach(backend: bridge)
    }

    /// Termination uninstall. Detach first: the coordinator drops the
    /// bridge (which uninstalls it), so a late `sync()` during teardown
    /// cannot republish the card through an already-removed backend.
    /// Only when the coordinator is already gone does the bridge itself
    /// uninstall.
    static func uninstallIfNeeded() {
        if let coordinator {
            coordinator.detach()
        } else {
            installed?.uninstall()
        }
        coordinator = nil
        installed = nil
    }

    private var handlers: NowPlayingCommandHandlers?
    private var targets: [(command: MPRemoteCommand, token: AnyObject)] = []
    /// False after `uninstall()`: apply/clear become no-ops so a late
    /// coordinator sync cannot resurrect the system card.
    private var isActive = false

    /// App icon captured once at install, on the main actor, as an
    /// immutable CGImage. The artwork request handler may run on any
    /// queue, so the image travels in a Sendable box instead of through
    /// @MainActor state; `NSApp.applicationIconImage` is only touched here.
    private let artworkImage: ArtworkBox

    private final class ArtworkBox: @unchecked Sendable {
        let cgImage: CGImage?
        init(cgImage: CGImage?) { self.cgImage = cgImage }
    }

    private init() {
        let icon = NSApp.applicationIconImage
        artworkImage = ArtworkBox(
            cgImage: icon?.cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    // MARK: - NowPlayingBackend

    func install(handlers: NowPlayingCommandHandlers) {
        self.handlers = handlers
        isActive = true
        let center = MPRemoteCommandCenter.shared()
        // Everything starts disabled; apply(_:) owns the enable flags.
        Self.allCommands(center).forEach { $0.isEnabled = false }

        register(center.playCommand, .play)
        register(center.pauseCommand, .pause)
        register(center.togglePlayPauseCommand, .togglePlayPause)
        register(center.stopCommand, .stop)
        register(center.nextTrackCommand, .nextTrack)
        register(center.previousTrackCommand, .previousTrack)

        let positionToken = Self.addPositionTarget(
            on: center.changePlaybackPositionCommand, bridge: self)
        targets.append((center.changePlaybackPositionCommand, positionToken))
    }

    func uninstall() {
        for (command, token) in targets { command.removeTarget(token) }
        targets.removeAll()
        handlers = nil
        isActive = false
        let center = MPRemoteCommandCenter.shared()
        Self.allCommands(center).forEach { $0.isEnabled = false }
        clearCard()
    }

    func apply(_ snapshot: NowPlayingSnapshot) {
        guard isActive else { return }
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = snapshot.canPlayOrPause
        center.pauseCommand.isEnabled = snapshot.canPlayOrPause
        center.togglePlayPauseCommand.isEnabled = snapshot.canPlayOrPause
        center.stopCommand.isEnabled = snapshot.canStop
        center.nextTrackCommand.isEnabled = snapshot.canGoNext
        center.previousTrackCommand.isEnabled = snapshot.canGoPrevious
        center.changePlaybackPositionCommand.isEnabled = snapshot.canSeek

        var info: [String: Any] = [
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.playbackRate,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.elapsedSeconds,
        ]
        if let title = snapshot.title, !title.isEmpty {
            info[MPMediaItemPropertyTitle] = title
        }
        info[MPMediaItemPropertyArtist] = snapshot.artist
        if let duration = snapshot.durationSeconds {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let image = artworkImage.cgImage {
            info[MPMediaItemPropertyArtwork] = Self.makeArtwork(cgImage: image)
        }
        let nowPlayingInfoCenter = MPNowPlayingInfoCenter.default()
        nowPlayingInfoCenter.nowPlayingInfo = info
        nowPlayingInfoCenter.playbackState = snapshot.state.systemPlaybackState
    }

    func clear() {
        guard isActive else { return }
        let center = MPRemoteCommandCenter.shared()
        Self.allCommands(center).forEach { $0.isEnabled = false }
        clearCard()
    }

    // MARK: - Plumbing

    private enum ActionKind: Sendable {
        case play, pause, togglePlayPause, stop, nextTrack, previousTrack
    }

    // MARK: - System callback factories (nonisolated on purpose)
    //
    // `MPMediaItemArtwork(boundsSize:requestHandler:)` and
    // `MPRemoteCommand.addTarget(handler:)` import as un-annotated
    // Objective-C blocks. A closure written inside a @MainActor method
    // inherits that isolation, and Swift 6 then injects a runtime
    // main-thread assertion into the closure. MediaPlayer invokes the
    // artwork request handler and command handlers on background queues,
    // where that assertion aborts the process. Building every callback
    // inside a `nonisolated static` function keeps the closures
    // nonisolated; each hop back into @MainActor state is an explicit
    // `Task { @MainActor … }` instead.

    private nonisolated static func makeArtwork(cgImage: CGImage) -> MPMediaItemArtwork {
        let size = CGSize(width: cgImage.width, height: cgImage.height)
        return MPMediaItemArtwork(boundsSize: size) { _ in
            NSImage(cgImage: cgImage, size: size)
        }
    }

    private nonisolated static func addCommandTarget(
        on command: MPRemoteCommand,
        bridge: SystemNowPlayingBridge,
        kind: ActionKind
    ) -> AnyObject {
        let token = command.addTarget { [weak bridge] _ in
            guard let bridge else { return .commandFailed }
            Task { @MainActor in
                await bridge.dispatch(kind)
            }
            return .success
        }
        return token as AnyObject
    }

    private nonisolated static func addPositionTarget(
        on command: MPChangePlaybackPositionCommand,
        bridge: SystemNowPlayingBridge
    ) -> AnyObject {
        let token = command.addTarget { [weak bridge] event in
            guard let bridge else { return .commandFailed }
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let seconds = positionEvent.positionTime
            Task { @MainActor in
                await bridge.dispatchSeek(seconds)
            }
            return .success
        }
        return token as AnyObject
    }

    /// Registers one command target; the callback closure itself is built
    /// in a nonisolated factory (see `addCommandTarget`).
    private func register(_ command: MPRemoteCommand, _ kind: ActionKind) {
        let token = Self.addCommandTarget(on: command, bridge: self, kind: kind)
        targets.append((command, token))
    }

    private func dispatch(_ kind: ActionKind) async {
        guard let handlers else { return }
        switch kind {
        case .play: await handlers.play()
        case .pause: await handlers.pause()
        case .togglePlayPause: await handlers.togglePlayPause()
        case .stop: await handlers.stop()
        case .nextTrack: await handlers.nextTrack()
        case .previousTrack: await handlers.previousTrack()
        }
    }

    @MainActor
    private func dispatchSeek(_ seconds: Double) async {
        await handlers?.seek(seconds)
    }

    private func clearCard() {
        let nowPlayingInfoCenter = MPNowPlayingInfoCenter.default()
        nowPlayingInfoCenter.nowPlayingInfo = nil
        nowPlayingInfoCenter.playbackState = .stopped
    }

    /// Every command the bridge owns or must keep off (unused commands
    /// stay disabled: skip/like/rate/bookmark never reach RMP).
    private static func allCommands(_ center: MPRemoteCommandCenter) -> [MPRemoteCommand] {
        [
            center.playCommand, center.pauseCommand, center.togglePlayPauseCommand,
            center.stopCommand, center.nextTrackCommand, center.previousTrackCommand,
            center.changePlaybackPositionCommand, center.skipForwardCommand,
            center.skipBackwardCommand, center.changePlaybackRateCommand,
            center.likeCommand, center.dislikeCommand, center.bookmarkCommand,
            center.ratingCommand,
        ]
    }
}

extension NowPlayingPlaybackState {
    fileprivate var systemPlaybackState: MPNowPlayingPlaybackState {
        switch self {
        case .playing: .playing
        case .paused: .paused
        case .stopped: .stopped
        case .unknown: .unknown
        }
    }
}
