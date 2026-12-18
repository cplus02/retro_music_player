// SPDX-License-Identifier: GPL-3.0-or-later
// Now Playing coordinator rules and read-only queue stepping behind the
// macOS media-key integration. The fake backend keeps the suite fully
// isolated: MPRemoteCommandCenter / MPNowPlayingInfoCenter are never
// touched, so test runs cannot steal the machine's media keys.

import Foundation
import MidiEngineCore
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

/// Minimal SMF type 0, 480 PPQ, one repeating note. `beats` stretches the
/// song (each beat ≈ 0.5 s at the 120 bpm default): the test pump renders
/// dozens of times faster than realtime, so playback tests need a song
/// far longer than the wall time they spend (or the natural end fires
/// mid-test and the auto-advance it triggers takes the engine over).
private func minimalMIDI(beats: Int = 1) -> Data {
    var track: [UInt8] = [0, 0x90, 60, 90]
    for _ in 0..<max(0, beats) {
        track += [0x83, 0x60, 0x80, 60, 0, 0, 0x90, 60, 90]
    }
    track += [0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
    // MTrk length as a MIDI variable-length quantity.
    var length = [UInt8(track.count & 0x7f)]
    var rest = track.count >> 7
    while rest > 0 {
        length.insert(UInt8((rest & 0x7f) | 0x80), at: 0)
        rest >>= 7
    }
    return Data(
        [
            0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
            0x4d, 0x54, 0x72, 0x6b,
        ] + length + track)
}

/// Records everything the coordinator publishes; no system APIs involved.
@MainActor
private final class FakeNowPlayingBackend: NowPlayingBackend {
    private(set) var installedHandlers: NowPlayingCommandHandlers?
    private(set) var applied: [NowPlayingSnapshot] = []
    private(set) var clearCount = 0
    private(set) var uninstallCount = 0

    var last: NowPlayingSnapshot? { applied.last }

    func install(handlers: NowPlayingCommandHandlers) { installedHandlers = handlers }
    func uninstall() { uninstallCount += 1 }
    func apply(_ snapshot: NowPlayingSnapshot) { applied.append(snapshot) }
    func clear() { clearCount += 1 }
}

/// Isolated VM: temp playlist/ROM dirs, private defaults, no audio.
@MainActor
private final class Harness {
    let player: PlayerViewModel
    let root: URL
    private let suite: String
    private let pump: Task<Void, Never>

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "midi-now-playing-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        pump = Task.detached {
            while !Task.isCancelled {
                // Near-realtime (same cadence as the existing seek test):
                // playback stays alive for the whole assertion window.
                engine.testHooks.pump(frames: 512)
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
    }

    func song(_ name: String, beats: Int = 1) throws -> URL {
        let url = root.appendingPathComponent(name)
        try minimalMIDI(beats: beats).write(to: url)
        return url
    }

    func tearDown() {
        pump.cancel()
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

@MainActor
private func waitFor(
    _ condition: @autoclosure () -> Bool, timeout: TimeInterval = 5
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@MainActor
private func waitForState(
    _ p: PlayerViewModel, _ state: MIDIPlayerState, timeout: TimeInterval = 5
) async -> Bool {
    await waitFor(p.transport.playbackState == state, timeout: timeout)
}

@MainActor
private func makeCoordinator(itemCount: Int) -> NowPlayingCoordinator {
    let queue = PlaybackQueueCoordinator()
    let items = (0..<itemCount).map {
        PlaylistItem(title: "s\($0)", bookmark: Data(), fallbackPath: "/tmp/s\($0).mid")
    }
    queue.loadSingle(items[0])
    if itemCount > 1 { queue.appendItems(Array(items[1...])) }
    return NowPlayingCoordinator(queue: queue)
}

@Suite(TraditionalChinese()) struct NowPlayingCoordinatorTests {
    // MARK: - Apple Music previous-track rule

    @Test func previousTrackRuleBoundaries() {
        // Past 3s: rewind even when a previous track exists.
        #expect(
            resolvePreviousTrackAction(hasSong: true, elapsedSeconds: 3.01, canStepPrevious: true)
                == .restartSong)
        // Exactly 3s (and within) steps back when the queue can.
        #expect(
            resolvePreviousTrackAction(hasSong: true, elapsedSeconds: 3.0, canStepPrevious: true)
                == .stepPrevious)
        #expect(
            resolvePreviousTrackAction(hasSong: true, elapsedSeconds: 0.5, canStepPrevious: true)
                == .stepPrevious)
        // First track, started: rewind instead of stepping.
        #expect(
            resolvePreviousTrackAction(hasSong: true, elapsedSeconds: 2.0, canStepPrevious: false)
                == .restartSong)
        // First track, never started: no-op.
        #expect(
            resolvePreviousTrackAction(hasSong: true, elapsedSeconds: 0.0, canStepPrevious: false)
                == .none)
        #expect(
            resolvePreviousTrackAction(hasSong: false, elapsedSeconds: 10, canStepPrevious: false)
                == .none)
    }

    @Test @MainActor func previousTrackDispatch() async {
        // Two-track queue parked on the second track.
        let coordinator = makeCoordinator(itemCount: 2)
        coordinator.queue.play(at: 1)
        var seeks: [Double] = []
        var steps = 0
        coordinator.hasSongProvider = { true }
        coordinator.seekAction = { seeks.append($0) }
        coordinator.previousTrackAction = { steps += 1 }
        coordinator.elapsedProvider = { 5 }
        await coordinator.handlePreviousTrack()
        #expect(seeks == [0] && steps == 0)

        coordinator.elapsedProvider = { 1 }
        await coordinator.handlePreviousTrack()
        #expect(seeks == [0] && steps == 1)

        // First track, started: rewind even though there is no previous.
        let first = makeCoordinator(itemCount: 1)
        var firstSeeks: [Double] = []
        var firstSteps = 0
        first.hasSongProvider = { true }
        first.seekAction = { firstSeeks.append($0) }
        first.previousTrackAction = { firstSteps += 1 }
        first.elapsedProvider = { 2 }
        await first.handlePreviousTrack()
        #expect(firstSeeks == [0] && firstSteps == 0)

        // First track, never started: no-op.
        first.elapsedProvider = { 0 }
        await first.handlePreviousTrack()
        #expect(firstSeeks == [0] && firstSteps == 0)
    }

    @Test @MainActor func shortSkipAvailabilityProviderFallbackAndOverride() {
        let coordinator = makeCoordinator(itemCount: 2)
        coordinator.queue.play(at: 0)
        // provider 未接線：退回 queue.canStep*（既有行為相容）。
        #expect(coordinator.canGoNext)
        #expect(!coordinator.canGoPrevious || coordinator.hasSong)
        // 接線後優先採用 provider（短曲跳過感知）。
        coordinator.canStepNextProvider = { false }
        #expect(!coordinator.canGoNext)
        let snapshot = coordinator.currentSnapshot()
        #expect(!snapshot.canGoNext)
        coordinator.canStepNextProvider = { true }
        #expect(coordinator.canGoNext)
    }

    @Test @MainActor func previousTrackRuleReadsProviderForShortsAhead() async {
        // 播第一首合格曲（前方全是短曲）：3 秒內 ⏮ 必須回本曲開頭，
        // 不得踏入跳過會略過的短曲。
        let coordinator = makeCoordinator(itemCount: 2)
        coordinator.queue.play(at: 1)
        coordinator.hasSongProvider = { true }
        coordinator.elapsedProvider = { 1 }
        var seeks: [Double] = []
        var steps = 0
        coordinator.seekAction = { seeks.append($0) }
        coordinator.previousTrackAction = { steps += 1 }
        coordinator.canStepPreviousProvider = { false }
        await coordinator.handlePreviousTrack()
        #expect(seeks == [0] && steps == 0)
        // provider 回 true 時才允許切上一首。
        coordinator.canStepPreviousProvider = { true }
        await coordinator.handlePreviousTrack()
        #expect(steps == 1)
    }

    @Test func expectedPlayheadAndJumpDetection() {
        let base = Date(timeIntervalSinceReferenceDate: 1_000)
        // Hidden window while playing: the prediction carries the clock.
        // A 2-second-old mirror with a fresh 12.3 s poll is NOT a jump,
        // even though mirror and poll sit more than 0.5 s apart.
        let expected = expectedPlayhead(
            state: .playing, baseSeconds: 10, baseDate: base.addingTimeInterval(-2),
            now: base, tempoScale: 1.0, duration: 600, staleSeconds: 10)
        #expect(abs(expected - 12) < 0.2)
        #expect(!isNonLinearJump(predicted: expected, polled: 12.3))
        #expect(!isNonLinearJump(predicted: 12, polled: 11.7))
        // Real rewinds and forward jumps trip it.
        #expect(isNonLinearJump(predicted: 12, polled: 4))
        #expect(isNonLinearJump(predicted: 12, polled: 20))
        #expect(isNonLinearJump(predicted: 12, polled: 12.55))
        #expect(!isNonLinearJump(predicted: 12, polled: 12.45))
        // Not playing: the stale mirror itself is the expectation.
        #expect(
            expectedPlayhead(
                state: .paused, baseSeconds: 10, baseDate: base.addingTimeInterval(-2),
                now: base, tempoScale: 1.0, duration: 600, staleSeconds: 9.5) == 9.5)
    }

    // MARK: - Command enable states

    @Test @MainActor func emptyQueueWithoutSongDisablesEverything() {
        let empty = NowPlayingCoordinator(queue: PlaybackQueueCoordinator())
        empty.hasSongProvider = { false }
        #expect(!empty.canGoPrevious)
        #expect(!empty.canGoNext)
        #expect(!empty.canPlayOrPause)
        #expect(!empty.canStop)
        #expect(!empty.canSeek)
        let snapshot = empty.currentSnapshot()
        #expect(!snapshot.canGoPrevious)
        #expect(!snapshot.canGoNext)
        #expect(!snapshot.canPlayOrPause)
        #expect(!snapshot.canStop)
        #expect(!snapshot.canSeek)
        #expect(snapshot.state == .stopped)
        #expect(snapshot.playbackRate == 0.0)
    }

    // MARK: - Seek (Control Center scrub)

    @Test @MainActor func seekClampsAndDefends() async {
        let coordinator = makeCoordinator(itemCount: 1)
        coordinator.hasSongProvider = { true }
        coordinator.durationProvider = { 180 }
        #expect(coordinator.canSeek)
        var seeks: [Double] = []
        coordinator.seekAction = { seeks.append($0) }
        await coordinator.handleSeek(to: 30)
        await coordinator.handleSeek(to: -5)
        await coordinator.handleSeek(to: 9999)
        #expect(seeks == [30, 0, 180])
        await coordinator.handleSeek(to: Double.nan)
        await coordinator.handleSeek(to: Double.infinity)
        await coordinator.handleSeek(to: -Double.infinity)
        #expect(seeks == [30, 0, 180])
        // No duration: nothing to seek, command stays disabled.
        coordinator.durationProvider = { nil }
        #expect(!coordinator.canSeek)
        await coordinator.handleSeek(to: 10)
        #expect(seeks == [30, 0, 180])
    }

    // MARK: - Read-only stepping (shuffle bag invariants)

    @Test @MainActor func canStepNextMirrorsNextIndexSequentially() {
        let queue = PlaybackQueueCoordinator()
        let items = (0..<3).map {
            PlaylistItem(title: "s\($0)", bookmark: Data(), fallbackPath: "/tmp/s\($0).mid")
        }
        queue.loadSingle(items[0])
        queue.appendItems(Array(items[1...]))
        for index in queue.queue.indices {
            queue.play(at: index)
            #expect(queue.canStepNext == (queue.nextIndex(auto: false) != nil))
            #expect(queue.canStepPrevious == (queue.previousIndex() != nil))
        }
        // Repeat one with a manual step: no wrap at the end, mirrors too.
        queue.play(at: 2)
        queue.repeatMode = .one
        #expect(!queue.canStepNext)
        #expect(queue.nextIndex(auto: false) == nil)
        // Repeat all wraps in both directions.
        queue.repeatMode = .all
        #expect(queue.canStepNext)
        #expect(queue.nextIndex(auto: false) != nil)
        #expect(queue.canStepPrevious && queue.previousIndex() != nil)
    }

    @Test @MainActor func canStepNextDoesNotConsumeShuffleBag() {
        let queue = PlaybackQueueCoordinator()
        let items = (0..<4).map {
            PlaylistItem(title: "s\($0)", bookmark: Data(), fallbackPath: "/tmp/s\($0).mid")
        }
        queue.loadSingle(items[0])
        queue.appendItems(Array(items[1...]))
        queue.setShuffle(true)
        queue.play(at: 0)
        // Polling never consumes the bag.
        for _ in 0..<20 { #expect(queue.canStepNext) }
        // The bag is still fresh: a manual walk visits every other track.
        var visited: Set<Int> = []
        while let next = queue.nextIndex(auto: false) { visited.insert(next) }
        #expect(visited == Set(queue.queue.indices).subtracting([0]))
        // Bag drained: repeat off stops, repeat all wraps.
        #expect(!queue.canStepNext)
        queue.repeatMode = .all
        #expect(queue.canStepNext)
    }

    // MARK: - Lifecycle + throttle

    @Test @MainActor func attachDetachLifecycle() {
        let coordinator = makeCoordinator(itemCount: 1)
        let backend = FakeNowPlayingBackend()
        // Nothing loaded anywhere: attach publishes and clears nothing.
        coordinator.attach(backend: backend)
        #expect(backend.applied.isEmpty)
        #expect(backend.clearCount == 0)
        #expect(backend.installedHandlers != nil)
        coordinator.sync()
        #expect(backend.clearCount == 0)
        coordinator.detach()
        #expect(backend.uninstallCount == 1)
        // Without a backend, sync is a no-op.
        coordinator.sync()
        #expect(backend.uninstallCount == 1)
    }

    @Test @MainActor func loadingWithoutSongKeepsCardThenClearsOnce() {
        let coordinator = makeCoordinator(itemCount: 1)
        var hasSong = true
        var loading = false
        coordinator.hasSongProvider = { hasSong }
        coordinator.isTransportLoadingProvider = { loading }
        coordinator.titleProvider = { hasSong ? "x" : nil }
        let backend = FakeNowPlayingBackend()
        coordinator.attach(backend: backend)
        #expect(backend.applied.count == 1)
        // Metadata handed to the engine: no song, still loading → keep card.
        hasSong = false
        loading = true
        coordinator.sync()
        #expect(backend.clearCount == 0)
        #expect(backend.applied.count == 1)
        // Load aborted (not loading anymore): clear exactly once.
        loading = false
        coordinator.sync()
        #expect(backend.clearCount == 1)
        coordinator.sync()
        #expect(backend.clearCount == 1)
    }

    @Test @MainActor func syncThrottlesAndNeverConsumesShuffleBag() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let backend = FakeNowPlayingBackend()
        p.nowPlaying.attach(backend: backend)
        let urls = try ["a.mid", "b.mid", "c.mid", "d.mid"].map { try h.song($0) }
        p.queueCoordinator.appendToQueue(urls: urls)
        await p.load(url: urls[0])
        #expect(await waitForState(p, .ready))
        p.queueCoordinator.queue.setShuffle(true)
        p.queueCoordinator.syncQueueState()
        let stableApplies = backend.applied.count
        // Repeated reads + pushes: bag untouched, structure unchanged.
        for _ in 0..<10 {
            #expect(p.nowPlaying.canGoNext)
            p.nowPlaying.sync()
        }
        #expect(backend.applied.count == stableApplies)
        // Linear elapsed movement alone never publishes.
        p.displaySeconds += 4
        p.nowPlaying.sync()
        #expect(backend.applied.count == stableApplies)
        // Explicit resync publishes exactly once more.
        p.nowPlaying.sync(forceElapsedResync: true)
        #expect(backend.applied.count == stableApplies + 1)
        #expect(backend.last?.elapsedSeconds == p.displaySeconds)
        // All the polling left the bag fresh: full walk still possible.
        var visited: Set<Int> = []
        while let next = p.queueCoordinator.queue.nextIndex(auto: false) { visited.insert(next) }
        #expect(visited == Set(p.queueCoordinator.queue.queue.indices).subtracting([0]))
        #expect(!p.nowPlaying.canGoNext)
        // Repeat all brings next back (bag refills on demand).
        p.queueCoordinator.queue.repeatMode = .all
        #expect(p.nowPlaying.canGoNext)
    }

    // MARK: - Snapshot content (state, rate, names, clear)

    @Test @MainActor func snapshotsTrackStateRateNamesAndClear() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let backend = FakeNowPlayingBackend()
        p.nowPlaying.attach(backend: backend)
        // The queue must hold a song so clearQueue() runs its full path.
        let url = try h.song("a.mid")
        p.queueCoordinator.appendToQueue(urls: [url])
        await p.load(url: url)
        #expect(await waitForState(p, .ready))
        #expect(p.hasSong)

        // Playing at 1.5x: rate follows the tempo scale, stop enabled.
        p.transport.playbackState = .playing
        p.transport.tempoScale = 1.5
        p.nowPlaying.sync()
        let playing = try #require(backend.last)
        #expect(playing.state == .playing)
        #expect(playing.playbackRate == 1.5)
        #expect(playing.canStop)
        #expect(playing.canPlayOrPause)

        // Paused at 1.5x: rate 0 so the card does not drift.
        p.transport.playbackState = .paused
        p.nowPlaying.sync()
        let paused = try #require(backend.last)
        #expect(paused.state == .paused)
        #expect(paused.playbackRate == 0.0)

        // Names: song title + app name; never an engine or library name.
        #expect(playing.title == p.songTitle)
        #expect(playing.artist == NowPlayingCoordinator.artistName)
        for banned in ["FluidSynth", "ADLMIDI", "OPL3", "MT-32", "YMFM"] {
            #expect(playing.title?.contains(banned) != true)
            #expect(!playing.artist.contains(banned))
        }

        // Ended: stopped state, rate 0, card stays while the song is loaded.
        p.transport.playbackState = .ended
        p.nowPlaying.sync()
        #expect(backend.last?.state == .stopped)
        #expect(backend.last?.playbackRate == 0.0)

        // Clearing the queue unloads the song: the card clears once (the
        // engine's idle event may land a beat later; poll for it).
        await p.queueCoordinator.clearQueue()
        #expect(await waitFor(backend.clearCount == 1))
        p.nowPlaying.sync()
        #expect(backend.clearCount == 1)
    }

    // MARK: - Command forwarding

    @Test @MainActor func handlersForwardToTransportAndQueue() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let backend = FakeNowPlayingBackend()
        p.nowPlaying.attach(backend: backend)
        let handlers = try #require(backend.installedHandlers)

        // Queue holds songs but nothing is loaded: play auto-loads one.
        // A ~24 s song at the near-realtime pump outlasts the assertions.
        p.queueCoordinator.appendToQueue(
            urls: [try h.song("a.mid", beats: 47), try h.song("b.mid", beats: 47)])
        #expect(!p.hasSong)
        await handlers.play()
        #expect(await waitForState(p, .playing))
        #expect(p.hasSong)

        await handlers.pause()
        #expect(await waitForState(p, .paused))
        await handlers.togglePlayPause()
        #expect(await waitForState(p, .playing))
        await handlers.stop()
        #expect(await waitForState(p, .ready))  // engine truth: stop parks at ready

        await handlers.nextTrack()
        #expect(await waitFor(p.songTitle == "b"))
    }

    @Test @MainActor func previousTrackHandlerFollowsThreeSecondRule() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let backend = FakeNowPlayingBackend()
        p.nowPlaying.attach(backend: backend)
        let handlers = try #require(backend.installedHandlers)
        let urls = try ["a.mid", "b.mid"].map { try h.song($0, beats: 47) }
        p.queueCoordinator.appendToQueue(urls: urls)
        p.queueCoordinator.queue.play(at: 1)
        await p.load(url: urls[1])
        #expect(await waitForState(p, .ready))

        // Play so position polls flow, let the playhead advance a little,
        // then decide by a fixed elapsed provider (polls must not race a
        // manual displaySeconds value).
        await handlers.togglePlayPause()
        #expect(await waitForState(p, .playing))
        try await Task.sleep(for: .seconds(3))

        // Past 3s: rewind to 0, stay on "b" (playing state untouched).
        p.nowPlaying.elapsedProvider = { 3.01 }
        await handlers.previousTrack()
        #expect(p.songTitle == "b")
        #expect(p.transport.playbackState == .playing)
        // The seek handler aligns the playhead mirror with the target at
        // once (elapsed here reads the fixed 3.01 provider on purpose;
        // the published-elapsed behavior has its own test below).
        #expect(p.displaySeconds == 0)
        #expect(await waitFor(p.position.songSeconds < 0.05, timeout: 8))

        // Within 3s: step back to "a".
        p.nowPlaying.elapsedProvider = { 1 }
        await handlers.previousTrack()
        #expect(await waitFor(p.songTitle == "a"))
    }

    @Test @MainActor func switchingSongsNeverClearsCard() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let backend = FakeNowPlayingBackend()
        p.nowPlaying.attach(backend: backend)
        let urls = try ["a.mid", "b.mid"].map { try h.song($0, beats: 47) }
        p.queueCoordinator.appendToQueue(urls: urls)

        // Every switch path (next/previous/auto-advance) funnels through
        // load(url:): the card must stay up the whole time.
        await p.load(url: urls[0])
        #expect(await waitForState(p, .ready))
        #expect(backend.clearCount == 0)
        await p.load(url: urls[1])
        #expect(await waitForState(p, .ready))
        #expect(backend.clearCount == 0)
        #expect(backend.applied.count >= 2)
        await p.load(url: urls[0])
        #expect(backend.clearCount == 0)

        // A failed load drops back to no song: exactly one clear.
        await p.load(url: h.root.appendingPathComponent("missing.mid"))
        #expect(await waitFor(backend.clearCount == 1))
        p.nowPlaying.sync()
        #expect(backend.clearCount == 1)
    }

    @Test @MainActor func seekPublishesTargetSecondsImmediately() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let backend = FakeNowPlayingBackend()
        p.nowPlaying.attach(backend: backend)
        let handlers = try #require(backend.installedHandlers)
        p.queueCoordinator.appendToQueue(urls: [try h.song("a.mid", beats: 47)])
        await handlers.play()
        #expect(await waitForState(p, .playing))
        await handlers.pause()
        #expect(await waitForState(p, .paused))

        // The engine's confirming poll lags the seek; the card must show
        // the target the moment the command completes (clamped values too).
        await handlers.seek(7)
        #expect(backend.last?.elapsedSeconds == 7)
        await handlers.seek(-3)
        #expect(backend.last?.elapsedSeconds == 0)
        // Past the song length: clamped to the duration, never beyond.
        await handlers.seek(999_999)
        #expect(backend.last?.elapsedSeconds == p.durationSeconds)

        // Previous-track rewind (> 3 s) reports 0 immediately as well.
        p.displaySeconds = 5
        await handlers.previousTrack()
        #expect(backend.last?.elapsedSeconds == 0)
    }

    @Test @MainActor func playingWithoutClockDoesNotRepublishOnPolls() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let backend = FakeNowPlayingBackend()
        p.nowPlaying.attach(backend: backend)
        let handlers = try #require(backend.installedHandlers)
        p.queueCoordinator.appendToQueue(urls: [try h.song("a.mid", beats: 47)])
        await handlers.play()
        #expect(await waitForState(p, .playing))
        try? await Task.sleep(for: .seconds(1))
        await handlers.pause()
        #expect(await waitForState(p, .paused))
        try? await Task.sleep(for: .milliseconds(300))
        // Hidden-window polls, replayed deterministically: with the
        // engine settled, a small linear step (< 0.5 s) stays silent.
        let appliedBefore = backend.applied.count
        let settled = p.displaySeconds
        p.applyPosition(SongPosition(segment: 0, tick: 0, songSeconds: settled + 0.3))
        #expect(backend.applied.count == appliedBefore)
        #expect(p.displaySeconds == settled + 0.3)
        // An A-B loop rewind against the same state republishes once.
        p.applyPosition(SongPosition(segment: 0, tick: 0, songSeconds: 0))
        #expect(backend.applied.count == appliedBefore + 1)
        #expect(backend.last?.elapsedSeconds == 0)
        // A real seek still republishes exactly once with the target.
        await handlers.seek(2)
        #expect(backend.applied.count == appliedBefore + 2)
        #expect(backend.last?.elapsedSeconds == 2)
    }

    @Test @MainActor func backgroundLoopJumpRepublishesThroughPolls() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let backend = FakeNowPlayingBackend()
        p.nowPlaying.attach(backend: backend)
        let handlers = try #require(backend.installedHandlers)
        // A ~5 s song: the in-song infinite loop wraps within seconds.
        p.queueCoordinator.appendToQueue(urls: [try h.song("a.mid", beats: 9)])
        await handlers.play()
        #expect(await waitForState(p, .playing))
        // Hidden window (no window reports): position polls flow through
        // notePosition into applyPosition, which must still see the old
        // interpolation base to recognize the wrap as a jump.
        await p.transport.toggleLoop()
        let appliedBefore = backend.applied.count
        // Linear polls stay silent; the wrap republishes the new spot.
        #expect(await waitFor(backend.applied.count > appliedBefore, timeout: 15))
        #expect(backend.last?.elapsedSeconds ?? 999 < 2)
        #expect(p.transport.playbackState == .playing)
    }

    @Test @MainActor func overlappingLoadsKeepCardAlive() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let backend = FakeNowPlayingBackend()
        p.nowPlaying.attach(backend: backend)
        let urls = try ["a.mid", "b.mid"].map { try h.song($0, beats: 47) }
        await p.load(url: urls[0])
        #expect(await waitForState(p, .ready))
        #expect(backend.clearCount == 0)
        // Rapid-fire next-next: two load(url:) calls overlap; whichever
        // finishes first must not drop the card for the other one.
        async let first: Void = p.load(url: urls[1])
        async let second: Void = p.load(url: urls[0])
        await first
        await second
        #expect(backend.clearCount == 0)
        #expect(p.hasSong)
    }
}
