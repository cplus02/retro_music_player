// SPDX-License-Identifier: GPL-3.0-or-later
// Transport extracted from the view model: playback commands and the
// per-song performance parameters (tempo, transpose, loop, mute/solo and
// standard overrides). Song-position, telemetry and score state stay with
// the view model's streams and display clock, which update them in the
// same frame; this controller reaches that state only through the weak
// closures supplied by the view model at composition time.

import Foundation
import MidiEngineKit

@MainActor
@Observable
public final class TransportController {
    static let tempoSaveDebounce: Duration = .milliseconds(250)

    public var playbackState: MIDIPlayerState = .idle
    public var tempoScale = 1.0
    public var transpose = 0
    public var loopMode: LoopMode = .off
    public var loopRange: ClosedRange<Double>?
    public internal(set) var loopRanges: [LoopRange] = []
    public var mutedSources = Set<UInt16>()
    public var soloedSources = Set<UInt16>()
    public var standardOverride: MIDIStandard?
    public internal(set) var songStandardOverride: MIDIStandard?
    public internal(set) var standardOverrideByPath: [String: MIDIStandard] = [:]
    /// Per-song playback-source cache by normalised path (nil/absent = follow
    /// the global/session selection). Mirrors standardOverrideByPath; rebuilt
    /// by refreshSynthCatalog() and updated by setPlaybackSource writes.
    public internal(set) var playbackSourceByPath: [String: String] = [:]
    /// The loaded song's remembered playback source, passed to the engine
    /// verbatim at load (nil only when none is remembered, so the song then
    /// follows the global/session selection). A remembered source that the
    /// engine cannot apply stays recorded here and is reported through
    /// `songPlaybackSourceFellBack`; set by the view model's load and
    /// cleared with the song state.
    public internal(set) var songPlaybackSource: String?
    /// True when the engine reported the loaded song's per-song source
    /// fell back to the original routing (invalid/unavailable exact model).
    public internal(set) var songPlaybackSourceFellBack = false

    public var isPlaying: Bool { playbackState == .playing }
    public var isStandardLocked: Bool { standardOverride != nil }
    public var effectiveStandardOverride: MIDIStandard? {
        songStandardOverride ?? standardOverride
    }
    /// The loaded song's routing exactly as applied at load: the
    /// remembered playback source first (verbatim - a fell-back source
    /// stays recorded here alongside songPlaybackSourceFellBack, so
    /// comparing against it still detects clearing/replacing it), then
    /// the per-song standard, else automatic. Live routing switches
    /// diff a batch's complete routing against this snapshot - never
    /// against the menu dimension (toast) that produced the batch.
    public var liveRouting: ItemRouting {
        if let songPlaybackSource { return .source(songPlaybackSource) }
        if let songStandardOverride { return .standard(songStandardOverride) }
        return .automatic
    }
    public var detectedStandard: MIDIStandard? {
        if currentSongMetadata()?.container == .play5 { return nil }
        let rank = MIDIStandard.priorityOrder
        guard let standards = currentSongMetadata()?.standards else { return nil }
        return rank.first { standards.contains($0) }
    }

    private var pendingTempoSave: (url: URL, value: Double, task: Task<Void, Never>)?
    private var pendingStandardSave: (url: URL, value: MIDIStandard?, task: Task<Void, Never>)?
    private var requestedTempo: Double?
    private var requestedTranspose: Int?

    let engine: MIDIPlayerEngine
    let settings: SettingsStore
    let toasts: ToastCenter
    let analyzer: SpectrumAnalyzer
    let persistenceHealth: PersistenceHealth
    let songPreferences: SongPreferencesStore

    var currentQueueItem: () -> PlaylistItem? = { nil }
    var loadQueueItemAction: (PlaylistItem) async -> Void = { _ in }
    /// `!hasSong` 起播（播放鍵／媒體鍵共用）：走佇列起點的合格曲載入
    /// （啟用短曲跳過時跳過起點短曲）。未接線時退回 `loadQueueItemAction`
    /// 保相容。
    var loadInitialQueueTrackAction: (() async -> Bool)?
    var hasSongProvider: () -> Bool = { false }
    var currentSongURL: () -> URL? = { nil }
    var currentSongMetadata: () -> SongMetadata? = { nil }
    var durationProvider: () -> Double? = { nil }
    var displaySecondsProvider: () -> Double = { 0 }
    var reportErrorAction: ((Error) -> Void)?
    var clearVoicesAction: (() -> Void)?
    var liftTelemetrySuppressionAction: (() -> Void)?
    var refreshEngineLineAction: (() -> Void)?
    var refreshLiveSourceAction: (() async -> Void)?
    var refreshSynthCatalogAction: (() -> Void)?
    var onEndedAction: (() -> Void)?
    var onPlaybackStateChanged: ((MIDIPlayerState) -> Void)?
    /// Fired after a successful seek with the seek target in seconds
    /// (Now Playing elapsed resync; the engine's confirming poll lands
    /// later, so the receiver aligns its playhead to the target at once).
    var onSeekCompleted: ((Double) -> Void)?
    /// Fired after a successful tempo change (Now Playing rate resync).
    var onTempoChanged: (() -> Void)?

    init(
        engine: MIDIPlayerEngine, settings: SettingsStore, toasts: ToastCenter,
        analyzer: SpectrumAnalyzer, persistenceHealth: PersistenceHealth,
        songPreferences: SongPreferencesStore
    ) {
        self.engine = engine
        self.settings = settings
        self.toasts = toasts
        self.analyzer = analyzer
        self.persistenceHealth = persistenceHealth
        self.songPreferences = songPreferences
        standardOverride = MIDIStandard(rawValue: settings.standardRaw)
    }

    /// True while the current song plays at a non-default (remembered) speed.
    public var tempoIsCustom: Bool {
        abs(tempoScale - 1.0) >= SongPreferencesStore.defaultTempoTolerance
    }

    /// 零軌檔在引擎層回 `invalidSequenceIndex`（第一批修正保留）；App 佇列
    /// 路徑已靜默略過零軌，這裡僅抑制殘餘競態下同類錯誤顯示給使用者。
    private func reportTransportError(_ error: Error) {
        if let engineError = error as? EngineError,
            case .invalidSequenceIndex(_) = engineError,
            currentSongMetadata()?.segmentCount == 0
        {
            return
        }
        reportErrorAction?(error)
    }

    public func play() async {
        do { try await playOrThrow() } catch { reportTransportError(error) }
    }

    /// Throwing core of `play()` (control surface); a missing queue/song
    /// is not an engine failure, so it simply returns (mirrors `play()`).
    func playOrThrow() async throws {
        // Queue/engine sync (清空後加歌仍播舊歌)：沒有載入歌曲但佇列有歌時，
        // 先載入起點的合格曲目再播（啟用短曲跳過時跳過起點短曲），避免
        // 殘留舊引擎狀態或空播。
        if !hasSongProvider() {
            if let loadInitial = loadInitialQueueTrackAction {
                guard await loadInitial(), hasSongProvider() else { return }
            } else if let item = currentQueueItem() {
                await loadQueueItemAction(item)
                guard hasSongProvider() else { return }
            }
        }
        try await engine.play()
    }

    public func togglePlay() async {
        if playbackState == .playing {
            await pause()
        } else {
            await play()
        }
    }

    public func pause() async {
        do { try await pauseOrThrow() } catch { reportErrorAction?(error) }
    }

    func pauseOrThrow() async throws { try await engine.pause() }

    public func stop() async {
        do { try await stopOrThrow() } catch { reportTransportError(error) }
    }

    func stopOrThrow() async throws {
        try await engine.stop()
        // Engine truth, not a guess: stop releases all voices, and no
        // telemetry sweep can report it (sweeps only run while playing).
        clearVoicesAction?()
    }

    public func seek(to seconds: Double) async {
        do { try await seekOrThrow(to: seconds) } catch { reportTransportError(error) }
    }

    func seekOrThrow(to seconds: Double) async throws {
        try await engine.seek(to: seconds)
        analyzer.clearTransient()
        clearVoicesAction?()  // new cursor, new voices; stale ones must not linger
        // Seeking while playing never re-enters `.playing`, so nothing
        // would lift the suppression: without this every sweep stays
        // dropped and the score lamps stay dark until the next pause/play.
        if isPlaying { liftTelemetrySuppressionAction?() }
        // Report the effective target, clamped to the song length so
        // the system card never shows elapsed past the duration.
        var reported = max(seconds, 0)
        if let duration = durationProvider(), duration > 0 {
            reported = min(reported, duration)
        }
        onSeekCompleted?(reported)
    }

    public func seek(fraction: Double) async {
        guard let duration = durationProvider(), duration > 0 else { return }
        await seek(to: min(max(fraction, 0), 1) * duration)
    }

    public func seekBy(seconds: Double) async {
        await seek(to: displaySecondsProvider() + seconds)
    }

    /// `persist: false` is the session-only variant (control surface):
    /// the engine and mirror update, but nothing is remembered for this
    /// song, so the next load falls back to the remembered/default speed.
    public func setTempo(_ value: Double, persist: Bool = true) async {
        let clamped = min(max(value, DesignTokens.tempoMin), DesignTokens.tempoMax)
        requestedTempo = clamped
        let songURL = currentSongURL()
        do {
            try await engine.setTempoScale(clamped)
            tempoScale = clamped
            refreshEngineLineAction?()
            onTempoChanged?()
            // Only remember it if the song did not change while we awaited.
            if persist, let songURL, currentSongURL() == songURL {
                scheduleTempoSave(clamped, for: songURL)
            }
        } catch {
            requestedTempo = tempoScale
            reportErrorAction?(error)
        }
    }

    /// Back to 1.0× and forget the remembered speed of the current song.

    public func resetTempoToDefault() async {
        await setTempo(1.0)
    }

    /// True while the current song plays at a non-default (remembered) speed.

    private func scheduleTempoSave(_ value: Double, for url: URL) {
        pendingTempoSave?.task.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(for: Self.tempoSaveDebounce)
            guard !Task.isCancelled else { return }
            self?.flushPendingTempoSave()
        }
        pendingTempoSave = (url, value, task)
    }

    /// Writes the waiting tempo now (also on song change and app quit).

    public func flushPendingTempoSave() {
        guard let pending = pendingTempoSave else { return }
        pending.task.cancel()
        pendingTempoSave = nil
        do {
            try songPreferences.setTempoScale(pending.value, for: pending.url)
        } catch {
            persistenceHealth.record(.songPreferences, error)
        }
    }

    /// 指定這首歌的音源種類（nil = 恢復自動）。套用後與速度一樣 debounce 寫入。

    public func setSongStandard(_ standard: MIDIStandard?) async {
        let songURL = currentSongURL()
        do {
            try await engine.setSongStandard(standard)
            songStandardOverride = standard
            if let songURL, currentSongURL() == songURL {
                scheduleStandardSave(standard, for: songURL)
            }
            await refreshLiveSourceAction?()
            refreshEngineLineAction?()
            refreshSynthCatalogAction?()
            toasts.enqueue(
                standard.map { L10n.tr("ui.4c01695d40", "\(displayName(for: $0))") }
                    ?? L10n.tr("ui.e9e653ae96")
            )
        } catch {
            reportErrorAction?(error)
        }
    }

    private func scheduleStandardSave(_ value: MIDIStandard?, for url: URL) {
        pendingStandardSave?.task.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(for: Self.tempoSaveDebounce)
            guard !Task.isCancelled else { return }
            self?.flushPendingStandardSave()
        }
        pendingStandardSave = (url, value, task)
    }

    /// Writes the waiting per-song standard now (song change / app quit).

    public func flushPendingStandardSave() {
        guard let pending = pendingStandardSave else { return }
        pending.task.cancel()
        pendingStandardSave = nil
        do {
            try songPreferences.setStandardOverride(pending.value, for: pending.url)
        } catch {
            persistenceHealth.record(.songPreferences, error)
        }
    }

    /// Watches the shared persistence record and toasts new failures
    /// (throttled per source+message by `PersistenceHealth`).
    /// Re-registers after every change; stops when the VM goes away.

    public func setTranspose(_ value: Int) async {
        let clamped = min(max(value, DesignTokens.transposeMin), DesignTokens.transposeMax)
        requestedTranspose = clamped
        do {
            try await engine.setTranspose(Int8(clamped))
            transpose = clamped
        } catch {
            requestedTranspose = transpose
            reportErrorAction?(error)
        }
    }

    /// Synchronous stepper entry points: accumulate onto the latest
    /// requested (not yet confirmed) value so rapid taps are not lost
    /// while an earlier set is still awaiting the engine.

    public func stepTempo(by delta: Double) {
        let base = requestedTempo ?? tempoScale
        let next = min(max(base + delta, DesignTokens.tempoMin), DesignTokens.tempoMax)
        requestedTempo = next
        Task { await setTempo(next) }
    }

    public func stepTranspose(by delta: Int) {
        let base = requestedTranspose ?? transpose
        let next = min(max(base + delta, DesignTokens.transposeMin), DesignTokens.transposeMax)
        requestedTranspose = next
        Task { await setTranspose(next) }
    }

    /// Coalescing master-gain push for slider drags (latest value wins);
    /// views call this synchronously per tick.

    public func toggleLoop() async {
        do {
            try await setLoopMode(loopMode == .off ? .infinite : .off)
        } catch {
            reportErrorAction?(error)
        }
    }

    /// Apply first, then remember only a successful change for the same song.
    public func setLoopMode(_ mode: LoopMode) async throws {
        let url = currentSongURL()
        try await engine.setLoopMode(mode)
        guard currentSongURL() == url else { return }
        loopMode = mode
        guard let url else { return }
        do {
            try songPreferences.setLoopMode(mode, for: url)
        } catch {
            persistenceHealth.record(.songPreferences, error)
        }
    }

    public func setMute(sourcePort: UInt8, sourceChannel: UInt8, muted: Bool) async {
        do {
            try await setMuteOrThrow(
                sourcePort: sourcePort, sourceChannel: sourceChannel, muted: muted)
        } catch { reportErrorAction?(error) }
    }

    func setMuteOrThrow(sourcePort: UInt8, sourceChannel: UInt8, muted: Bool) async throws {
        try await engine.setMute(
            sourcePort: sourcePort, sourceChannel: sourceChannel, muted: muted
        )
        let key = UInt16(sourcePort) << 8 | UInt16(sourceChannel)
        if muted { mutedSources.insert(key) } else { mutedSources.remove(key) }
    }

    public func setSolo(sourcePort: UInt8, sourceChannel: UInt8, soloed: Bool) async {
        do {
            try await setSoloOrThrow(
                sourcePort: sourcePort, sourceChannel: sourceChannel, soloed: soloed)
        } catch { reportErrorAction?(error) }
    }

    func setSoloOrThrow(sourcePort: UInt8, sourceChannel: UInt8, soloed: Bool) async throws {
        try await engine.setSolo(
            sourcePort: sourcePort, sourceChannel: sourceChannel, soloed: soloed
        )
        let key = UInt16(sourcePort) << 8 | UInt16(sourceChannel)
        if soloed { soloedSources.insert(key) } else { soloedSources.remove(key) }
    }

    /// Clears every per-song mute/solo (control surface `channel reset`).
    public func resetChannelMuteSolo() async throws {
        for key in mutedSources.union(soloedSources).sorted() {
            let port = UInt8(key >> 8)
            let channel = UInt8(key & 0xff)
            if mutedSources.contains(key) {
                try await setMuteOrThrow(sourcePort: port, sourceChannel: channel, muted: false)
            }
            if soloedSources.contains(key) {
                try await setSoloOrThrow(sourcePort: port, sourceChannel: channel, soloed: false)
            }
        }
    }

    public func setStandardOverride(_ standard: MIDIStandard?) async {
        do {
            try await engine.setStandardOverride(standard)
            standardOverride = standard
            settings.standardRaw = standard?.rawValue ?? "auto"
            await refreshLiveSourceAction?()
            refreshEngineLineAction?()
            toasts.enqueue(
                standard.map { L10n.tr("ui.4361b2561a", "\(displayName(for: $0))") }
                    ?? L10n.tr("ui.5313eb278e"))
        } catch {
            reportErrorAction?(error)
        }
    }

    func noteState(_ state: MIDIPlayerState) {
        playbackState = state
        switch state {
        case .playing:
            liftTelemetrySuppressionAction?()  // fresh sweeps resume; accept them
            analyzer.setRunning(true)
        case .paused:
            analyzer.freeze()  // truth table: hold the last frame
        case .idle, .loading, .ready:
            analyzer.toBaseline()
        case .ended:
            analyzer.toBaseline()
            clearVoicesAction?()  // engine silenced backends; no sweep will say so
            onEndedAction?()
        case .failed(let error):
            analyzer.toBaseline()
            clearVoicesAction?()
            toasts.enqueue(String(describing: error))
        }
        onPlaybackStateChanged?(state)
    }
}
