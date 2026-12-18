// SPDX-License-Identifier: GPL-3.0-or-later
// macOS Now Playing integration core (MidiPlayerAppKit): the pure
// snapshot types, the Apple Music previous-track rule and the backend
// seam. The executable layer supplies the system MediaPlayer bridge;
// unit tests install a fake backend and never touch
// MPRemoteCommandCenter or MPNowPlayingInfoCenter, so test runs cannot
// steal the machine's media keys.

import Foundation
import MidiEngineKit

/// Remote playback state mirrored into the system Now Playing card.
public enum NowPlayingPlaybackState: Sendable, Equatable {
    case playing
    case paused
    case stopped
    case unknown
}

/// What the previous-track key should do at this moment.
public enum PreviousTrackAction: Sendable, Equatable {
    /// Rewind the current song to 0; play/pause stays as it is.
    case restartSong
    /// Step to the previous queue track.
    case stepPrevious
    /// Nothing applies (no song, no previous track, never started).
    case none
}

/// Apple Music previous-track rule: past three in-song seconds the key
/// rewinds the current song; within them it steps back when the queue
/// can; a song that never started stays untouched.
public func resolvePreviousTrackAction(
    hasSong: Bool, elapsedSeconds: Double, canStepPrevious: Bool
) -> PreviousTrackAction {
    if hasSong, elapsedSeconds > NowPlayingCoordinator.previousTrackRestartThresholdSeconds {
        return .restartSong
    }
    if canStepPrevious { return .stepPrevious }
    if hasSong, elapsedSeconds > 0 { return .restartSong }
    return .none
}

/// One Now Playing frame. Structural fields decide whether a state push
/// is worth publishing; the elapsed time advances on its own between
/// explicit resyncs (seek, tempo, non-linear jumps).
public struct NowPlayingSnapshot: Sendable, Equatable {
    public var title: String?
    public var artist: String
    /// 1.0x song length (nil when unknown or non-positive).
    public var durationSeconds: Double?
    /// Current in-song seconds.
    public var elapsedSeconds: Double
    /// tempoScale while playing, else 0 (the system extrapolates).
    public var playbackRate: Double
    public var state: NowPlayingPlaybackState
    public var canPlayOrPause: Bool
    public var canStop: Bool
    public var canGoNext: Bool
    public var canGoPrevious: Bool
    public var canSeek: Bool

    public init(
        title: String? = nil, artist: String = "", durationSeconds: Double? = nil,
        elapsedSeconds: Double = 0, playbackRate: Double = 0,
        state: NowPlayingPlaybackState = .stopped, canPlayOrPause: Bool = false,
        canStop: Bool = false, canGoNext: Bool = false, canGoPrevious: Bool = false,
        canSeek: Bool = false
    ) {
        self.title = title
        self.artist = artist
        self.durationSeconds = durationSeconds
        self.elapsedSeconds = elapsedSeconds
        self.playbackRate = playbackRate
        self.state = state
        self.canPlayOrPause = canPlayOrPause
        self.canStop = canStop
        self.canGoNext = canGoNext
        self.canGoPrevious = canGoPrevious
        self.canSeek = canSeek
    }

    /// Whether anything but the linearly advancing elapsed time changed
    /// (that is the only difference throttling may skip).
    public func isStructuralChange(from other: NowPlayingSnapshot) -> Bool {
        title != other.title || artist != other.artist
            || durationSeconds != other.durationSeconds || playbackRate != other.playbackRate
            || state != other.state || canPlayOrPause != other.canPlayOrPause
            || canStop != other.canStop || canGoNext != other.canGoNext
            || canGoPrevious != other.canGoPrevious || canSeek != other.canSeek
    }
}

/// Remote-command dispatch closures built by the coordinator; the
/// backend turns them into system command targets. Plain closures on
/// purpose: the bridge reads them on the main actor and never sends the
/// struct across an isolation boundary.
public struct NowPlayingCommandHandlers {
    public var play: () async -> Void
    public var pause: () async -> Void
    public var togglePlayPause: () async -> Void
    public var stop: () async -> Void
    public var nextTrack: () async -> Void
    public var previousTrack: () async -> Void
    /// Target seconds (already finite and clamped by the coordinator).
    public var seek: (Double) async -> Void

    public init(
        play: @escaping () async -> Void = {},
        pause: @escaping () async -> Void = {},
        togglePlayPause: @escaping () async -> Void = {},
        stop: @escaping () async -> Void = {},
        nextTrack: @escaping () async -> Void = {},
        previousTrack: @escaping () async -> Void = {},
        seek: @escaping (Double) async -> Void = { _ in }
    ) {
        self.play = play
        self.pause = pause
        self.togglePlayPause = togglePlayPause
        self.stop = stop
        self.nextTrack = nextTrack
        self.previousTrack = previousTrack
        self.seek = seek
    }
}

/// The system seam: the app executable installs the MediaPlayer bridge;
/// tests install a fake. @MainActor because every call runs on the main
/// actor (remote-command handlers hop back through the bridge).
@MainActor
public protocol NowPlayingBackend: AnyObject {
    /// Registers the command handlers once per install lifetime.
    func install(handlers: NowPlayingCommandHandlers)
    /// Removes every target, disables all commands, clears the card.
    func uninstall()
    /// Publishes one snapshot (info dict + playbackState + key flags).
    func apply(_ snapshot: NowPlayingSnapshot)
    /// Removes the card entirely (no song to show).
    func clear()
}

@MainActor
public final class NowPlayingCoordinator {
    /// Apple Music rule threshold in in-song seconds.
    public nonisolated static let previousTrackRestartThresholdSeconds: Double = 3.0
    /// Fixed Now Playing artist line (never an engine or library name).
    public nonisolated static let artistName = "Retro Music Player"

    public var playAction: () async -> Void = {}
    public var pauseAction: () async -> Void = {}
    public var togglePlayPauseAction: () async -> Void = {}
    public var stopAction: () async -> Void = {}
    public var nextTrackAction: () async -> Void = {}
    public var previousTrackAction: () async -> Void = {}
    public var seekAction: (Double) async -> Void = { _ in }

    public var hasSongProvider: () -> Bool = { false }
    public var isTransportLoadingProvider: () -> Bool = { false }
    public var titleProvider: () -> String? = { nil }
    public var durationProvider: () -> Double? = { nil }
    public var elapsedProvider: () -> Double = { 0 }
    public var tempoScaleProvider: () -> Double = { 1.0 }
    public var playbackStateProvider: () -> MIDIPlayerState = { .idle }

    /// 短曲跳過感知的步進可用性（ViewModel 接線）。`nil` 退回
    /// `queue.canStepNext`／`queue.canStepPrevious`，既有測試與行為相容。
    public var canStepNextProvider: (() -> Bool)?
    public var canStepPreviousProvider: (() -> Bool)?

    /// Queue side of the read-only step checks (never consumes the bag).
    public let queue: PlaybackQueueCoordinator

    public private(set) var backend: NowPlayingBackend?
    var lastApplied: NowPlayingSnapshot?

    public init(queue: PlaybackQueueCoordinator) {
        self.queue = queue
    }

    // MARK: - Command enable states

    public var hasSong: Bool { hasSongProvider() }
    public var hasQueueItem: Bool { !queue.queue.isEmpty }
    public var canPlayOrPause: Bool { hasSong || hasQueueItem }
    public var canGoNext: Bool { canStepNextProvider?() ?? queue.canStepNext }
    public var canGoPrevious: Bool {
        hasSong || (canStepPreviousProvider?() ?? queue.canStepPrevious)
    }
    public var canSeek: Bool { hasSong && (durationProvider() ?? 0) > 0 }

    public var canStop: Bool {
        let state = playbackStateProvider()
        return hasSong && (state == .playing || state == .paused)
    }

    /// System playback state mapped from the engine state (`.ready` is a
    /// loaded song waiting for play, i.e. paused as far as the card goes).
    public var nowPlayingState: NowPlayingPlaybackState {
        switch playbackStateProvider() {
        case .playing: .playing
        case .paused, .ready: .paused
        case .idle, .loading, .ended, .failed: .stopped
        }
    }

    /// The frame a backend would publish right now.
    public func currentSnapshot() -> NowPlayingSnapshot {
        let playing = playbackStateProvider() == .playing
        let rawDuration = durationProvider() ?? 0
        let elapsed = elapsedProvider()
        return NowPlayingSnapshot(
            title: titleProvider(),
            artist: Self.artistName,
            durationSeconds: rawDuration.isFinite && rawDuration > 0 ? rawDuration : nil,
            elapsedSeconds: elapsed.isFinite && elapsed > 0 ? elapsed : 0,
            playbackRate: playing ? tempoScaleProvider() : 0.0,
            state: nowPlayingState,
            canPlayOrPause: canPlayOrPause,
            canStop: canStop,
            canGoNext: canGoNext,
            canGoPrevious: canGoPrevious,
            canSeek: canSeek)
    }

    // MARK: - Backend lifecycle

    public func attach(backend: NowPlayingBackend) {
        self.backend = backend
        backend.install(handlers: makeHandlers())
        sync(forceElapsedResync: true)
    }

    public func detach() {
        backend?.uninstall()
        backend = nil
        lastApplied = nil
    }

    /// Structural state push. No song and not loading → clear the card
    /// once; loading without a song keeps the card as it is; a song →
    /// publish only on structural change (or an explicit elapsed resync).
    /// Never called per tick: linear progress extrapolates system-side.
    public func sync(forceElapsedResync: Bool = false) {
        guard let backend else { return }
        let hasSong = hasSongProvider()
        if !hasSong, !isTransportLoadingProvider() {
            if lastApplied != nil {
                backend.clear()
                lastApplied = nil
            }
            return
        }
        guard hasSong else { return }
        let snapshot = currentSnapshot()
        let structural = lastApplied.map { snapshot.isStructuralChange(from: $0) } ?? true
        if structural || forceElapsedResync {
            backend.apply(snapshot)
            lastApplied = snapshot
        }
    }

    // MARK: - Commands

    private func makeHandlers() -> NowPlayingCommandHandlers {
        NowPlayingCommandHandlers(
            play: { [weak self] in await self?.playAction() },
            pause: { [weak self] in await self?.pauseAction() },
            togglePlayPause: { [weak self] in await self?.togglePlayPauseAction() },
            stop: { [weak self] in await self?.stopAction() },
            nextTrack: { [weak self] in await self?.nextTrackAction() },
            previousTrack: { [weak self] in await self?.handlePreviousTrack() },
            seek: { [weak self] seconds in await self?.handleSeek(to: seconds) })
    }

    /// Previous-track key (Apple Music rule); see `resolvePreviousTrackAction`.
    /// The 3-second rule reads the short-skip-aware availability provider:
    /// a first qualified track with only short tracks ahead must rewind,
    /// never step into a track the skip would drop.
    public func handlePreviousTrack() async {
        switch resolvePreviousTrackAction(
            hasSong: hasSongProvider(), elapsedSeconds: elapsedProvider(),
            canStepPrevious: canStepPreviousProvider?() ?? queue.canStepPrevious)
        {
        case .restartSong: await seekAction(0)
        case .stepPrevious: await previousTrackAction()
        case .none: break
        }
    }

    /// Control Center scrub: finite and clamped to [0, duration]; without
    /// a usable duration nothing happens (the command stays disabled).
    public func handleSeek(to seconds: Double) async {
        guard canSeek, seconds.isFinite else { return }
        let duration = durationProvider() ?? 0
        await seekAction(min(max(seconds, 0), duration))
    }
}
