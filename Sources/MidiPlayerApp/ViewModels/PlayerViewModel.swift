// SPDX-License-Identifier: GPL-3.0-or-later
// single source of truth — consumes MIDIPlayerEngine API + all six
// AsyncStreams. No optimistic updates (mirrors change only after engine
// calls succeed); never subscribes to spectrum frames (visualizer owns that path).

import Foundation
import MidiAudio
import MidiEngineKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Pure helpers (unit-tested without an engine)

/// Fixed vocab (p.13): GM / GM2 / GS / XG / MT-32.
public func displayName(for standard: MIDIStandard) -> String {
    switch standard {
    case .gm1: "GM"
    case .gm2: "GM2"
    case .gs: "GS"
    case .xg: "XG"
    case .mt32: "MT-32"
    }
}

/// Plain-language sound-source names (GM/GS 音源、FM 音源（OPL3）…).
/// The names themselves live in `BackendDescriptor` (MidiEngineKit);
/// engine/library names never reach the UI from here.
public func displayName(for backend: BackendID) -> String {
    backend.descriptor.displayName
}

/// Plain-language toast text for an engine error. Payloads are dropped
/// on purpose: they can contain internal engine/library strings that
/// must never reach the user.
public func userFacingMessage(for error: EngineError) -> String {
    switch error {
    case .fileReadFailed: L10n.tr("PlayerViewModel.fileReadFailed")
    case .invalidMIDIFormat: L10n.tr("PlayerViewModel.invalidMIDIFormat")
    case .limitExceeded: L10n.tr("PlayerViewModel.limitExceeded")
    case .noSoundFont: L10n.tr("PlayerViewModel.noSoundFont")
    case .romUnavailable: L10n.tr("PlayerViewModel.romUnavailable")
    case .mu2000ROMUnavailable: L10n.tr("PlayerViewModel.mu2000ROMUnavailable")
    case .cancelled: L10n.tr("PlayerViewModel.cancelled")
    case .invalidSequenceIndex: L10n.tr("PlayerViewModel.invalidSequenceIndex")
    case .invalidStateTransition: L10n.tr("PlayerViewModel.invalidStateTransition")
    case .backendInitFailed: L10n.tr("PlayerViewModel.backendInitFailed")
    case .audioDeviceUnavailable: L10n.tr("PlayerViewModel.audioDeviceUnavailable")
    case .exportFailed: L10n.tr("PlayerViewModel.exportFailed")
    }
}

/// Interpolated 1.0x song seconds between 30 Hz corrections.
public func interpolatedSeconds(
    base: Double, baseDate: Date, now: Date, tempoScale: Double, duration: Double?
) -> Double {
    let advanced = base + now.timeIntervalSince(baseDate) * tempoScale
    if let duration, duration > 0 {
        return min(max(advanced, 0), duration)
    }
    return max(advanced, 0)
}

/// One displayTick correction of the playhead toward a fresh engine poll.
/// Small errors slew: only 35% of the remaining error is applied this frame
/// (repeated per frame, the residual decays by ×0.65 and converges without
/// a visible jump). Errors past the threshold are not poll jitter — seek,
/// loop, segment change — and snap to the target at once.
public func blendedPosition(predicted: Double, target: Double) -> (value: Double, blended: Bool) {
    let error = target - predicted
    if abs(error) <= 0.25 {
        return (predicted + error * 0.35, true)
    }
    return (target, false)
}

/// Predicted playhead at `now`: interpolated from the poll base while
/// playing (a hidden window stops the display clock, so the mirrored
/// stale value falls behind plain linear progress), else the stale value.
public func expectedPlayhead(
    state: MIDIPlayerState, baseSeconds: Double, baseDate: Date, now: Date,
    tempoScale: Double, duration: Double?, staleSeconds: Double
) -> Double {
    guard state == .playing else { return staleSeconds }
    return interpolatedSeconds(
        base: baseSeconds, baseDate: baseDate, now: now,
        tempoScale: tempoScale, duration: duration)
}

/// True when a fresh engine poll is far from the predicted playhead —
/// an A-B loop rewind or a segment jump, not plain linear progress.
public func isNonLinearJump(predicted: Double, polled: Double) -> Bool {
    abs(polled - predicted) > 0.5
}

/// Merges a telemetry table, reporting whether anything actually changed
/// (the VM skips assignment — and thus redraws — when nothing did).
public func mergedTelemetry(
    current: [DestinationKey: ChannelTelemetrySnapshot],
    incoming: [ChannelTelemetrySnapshot]
) -> (merged: [DestinationKey: ChannelTelemetrySnapshot], changed: Bool) {
    var merged = current
    var changed = current.count != incoming.count
    var seen = Set<DestinationKey>()
    for snap in incoming {
        seen.insert(snap.key)
        if merged[snap.key] != snap {
            merged[snap.key] = snap
            changed = true
        }
    }
    for key in merged.keys where !seen.contains(key) {
        merged.removeValue(forKey: key)
        changed = true
    }
    return (merged, changed)
}

/// Bar number + meter at a tick from the score snapshot (nil without one).
public func barAndMeter(
    tick: Int64, snapshot: ScoreTimelineSnapshot?, segment: Int
) -> (bar: Int?, meter: String?) {
    guard let seg = snapshot?.segments.first(where: { $0.index == segment }) else {
        return (nil, nil)
    }
    let measures = seg.measures
    guard !measures.isEmpty else { return (nil, nil) }
    // Binary searches keep the 30 Hz transport poll independent of song length.
    func upperBound(_ count: Int, includes: (Int) -> Bool) -> Int {
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if includes(mid) { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
    let bar = max(1, upperBound(measures.count) { Int64(measures[$0].tick) <= tick })
    let changes = seg.timeline.timeSigChanges
    let end = upperBound(changes.count) { changes[$0].measure <= bar }
    guard end > 0 else { return (bar, nil) }
    let change = changes[end - 1]
    let meter = "\(change.numerator)/\(change.denominator)"
    return (bar, meter)
}

/// Song-tempo BPM (1.0x) at a segment-local tick from the score snapshot
/// (nil without a snapshot / segment / tempo map). O(log N) like
/// `barAndMeter`, so the 30 Hz transport poll is independent of song length.
public func bpmAt(tick: Int64, snapshot: ScoreTimelineSnapshot?, segment: Int) -> Double? {
    guard let seg = snapshot?.segments.first(where: { $0.index == segment }) else { return nil }
    let tempos = seg.tempoSegments
    guard !tempos.isEmpty else { return nil }
    var lo = 0
    var hi = tempos.count
    while lo < hi {
        let mid = (lo + hi) / 2
        if Int64(tempos[mid].startTick) <= tick { lo = mid + 1 } else { hi = mid }
    }
    let active = tempos[max(0, lo - 1)]
    guard active.microsPerQuarter > 0 else { return nil }
    return 60_000_000.0 / Double(active.microsPerQuarter)
}

// MARK: - Export targets (single / batch WAV)

/// One exportable song (already resolved to a readable file URL).
public struct ExportTarget: Identifiable, Sendable, Equatable {
    public var id: UUID
    public var title: String
    public var url: URL

    public init(id: UUID = UUID(), title: String, url: URL) {
        self.id = id
        self.title = title
        self.url = url
    }

    /// Resolves playlist items to file-backed targets. Missing files are
    /// counted in `skipped` and left out — the rest still export.
    public static func resolve(items: [PlaylistItem]) -> (targets: [ExportTarget], skipped: Int) {
        var targets: [ExportTarget] = []
        var skipped = 0
        for item in items {
            let resolved = BookmarkResolver.resolve(item)
            if let url = resolved.url {
                targets.append(ExportTarget(id: item.id, title: item.title, url: url))
            } else {
                skipped += 1
            }
        }
        return (targets, skipped)
    }
}

/// Strips characters macOS won't take in a file name (`/`, `:`, …).
public func sanitizedExportBaseName(_ raw: String) -> String {
    var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if name.isEmpty { return L10n.tr("ui.35563060dc") }
    let illegal = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters)
    name = name.components(separatedBy: illegal).joined(separator: "_")
    name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    while name.hasSuffix(".") { name.removeLast() }
    if name.isEmpty { return L10n.tr("ui.35563060dc") }
    if name.count > 120 { name = String(name.prefix(120)) }
    return name
}

// MARK: - ViewModel

/// Playlist drawer tabs.
public enum DrawerTab: Hashable, Sendable {
    case queue
    case library
}

@MainActor
@Observable
public final class PlayerViewModel {
    let engine: MIDIPlayerEngine
    public let settings: SettingsStore
    public let toasts = ToastCenter()
    /// Shared persistence-failure record for the stores this VM owns;
    /// failures surface as toasts (see `PersistenceHealth`).
    public let persistenceHealth = PersistenceHealth()
    public let analyzer: SpectrumAnalyzer
    public let romLibrary: MT32ROMLibrary
    public let demoDirectory: URL
    private var romSetupTask: Task<Void, Never>?
    public private(set) var backendChanging = false
    /// True while an FM mode switch is being applied by the engine
    /// (the settings picker disables itself on this, like backendChanging).
    public private(set) var oplModeChanging = false
    /// SoundFont stack editing (debounced apply + rollback); views read it directly.
    public let soundFontEditor: SoundFontEditor
    /// Phase-1 GitHub Releases update reminder coordinator.
    public let updates: UpdateCoordinator

    // MARK: Overlays (migrated from main window ShellState)

    /// Drawer open (never persisted; always starts closed).
    public var playlistVisible = false
    /// Drawer tab (佇列 / 清單庫); resets with the app like the drawer.
    public var drawerTab: DrawerTab = .queue
    /// File sheet (independent bool #1).
    public var fileSheetShown = false
    /// Settings inspector pinned open (independent bool #2).
    public var settingsPinned = false
    public var settingsScrollTarget: String?

    // MARK: Engine mirrors (event streams + call results only)

    /// False while the main window cannot be seen (closed, minimized, fully
    /// covered, app hidden): its per-frame views transport.pause.
    public var uiActive = true
    /// Same flag for the mini player window (false until it reports visible).
    public private(set) var miniPlayerUIActive = false
    /// True while the mini player is the only visible window: the hidden main
    /// window swaps its content for an empty view so it stops rebuilding.
    public private(set) var mainContentSuspended = false
    /// Last polled position (30 Hz corrections).
    public var position = SongPosition(segment: 0, tick: 0, songSeconds: 0)
    /// Segment changes only (not the 30 Hz tick): ScoreView rebuilds off this.
    public private(set) var positionSegment = 0
    /// Interpolated 1.0x song seconds for time/progress display.
    public var displaySeconds = 0.0
    public var durationSeconds: Double?
    public var bar: Int?
    public var meter: String?
    public var songTitle: String?
    public var engineLine: String?
    public var backendName: String?
    public var lcdText: String?
    public var lcdStatus: String?
    /// Song-tempo BPM at the playhead (1.0x; nil without a tempo map).
    public var currentBPM: Double?
    /// Hardware family of the last real SysEx display event (nil = none seen).
    public var lcdDisplaySource: DisplaySource?
    /// Backend that currently owns the live channels (nil until resolved).
    public private(set) var activeBackendID: BackendID?
    /// 「音色與音場」 state shown by the Inspector (persisted write-through
    /// by `updateSoundStage`; engine gets the latest value, debounced).
    public internal(set) var soundStage = SoundStageSettings()
    /// Master mute (⌥⌘↓ / speaker button). While muted the engine gets
    /// `DesignTokens.muteGainDB`; `settings.masterGainDB` is untouched.
    public private(set) var isMasterMuted = false
    /// Session-only gain override (control surface): applied to the
    /// engine after every load, never written to `settings.masterGainDB`.
    /// Any GUI volume change clears it (see `setMasterGain`).
    public private(set) var sessionMasterGainDB: Double?
    /// Session-only backend override (control surface): mirrors the
    /// effective `backendSelection` while set, never persisted.
    public private(set) var sessionBackendSelection: BackendSelection?
    /// One-shot segment index consumed by the next `load` (control
    /// surface `--sequence`); nil = the default first segment.
    var nextLoadSequence: Int?
    var sliderGainDB: Double { sessionMasterGainDB ?? settings.masterGainDB }
    /// Gain actually sounding: mute wins, then the session override,
    /// then the persisted level.
    public var effectiveMasterGainDB: Double {
        isMasterMuted ? DesignTokens.muteGainDB : sliderGainDB
    }
    var soundStageTask: Task<Void, Never>?
    public var channels: [DestinationKey: ChannelTelemetrySnapshot] = [:]
    public var channelOrder: [DestinationKey] = []
    public var currentLyric: LyricLine?
    public var lyricTimeline = LyricsTimeline()
    public var diagnostics: [Diagnostic] = []
    public var fileWarningCount = 0
    /// Loop band fractions (nil until score view wires score loop ranges).
    public var backendSelection: BackendSelection = .automatic
    /// 上次已提醒的「音源＋格式」組合（見 `noteBackendMismatch`）；切換音源時清除。
    var lastBackendHintKey: String?
    public private(set) var activeROMReport: MT32ROMActiveReport = .notInUse
    public var romMigrationWarning: String?
    public private(set) var recentFiles: [URL] = []
    /// Export flow (progress + rendering); views read it directly.
    public let exports: ExportCoordinator
    /// Playback commands and per-song performance parameters; views read it directly.
    public let transport: TransportController
    /// Queue and saved-playlist coordination; views read it directly.
    public let queueCoordinator: QueueCoordinator
    /// macOS Now Playing coordinator (media keys + Control Center); the
    /// system bridge attaches at app startup (executable layer only).
    public let nowPlaying: NowPlayingCoordinator
    // MARK: - Playlist queueCoordinator.queue

    public let playlistStore: PlaylistStore
    /// LibraryStore song index (paths + bookmarks only; files are never copied).
    public let library: LibraryStore
    /// 合成器種類 catalog: every song of the saved playlists + the queueCoordinator.queue,
    /// grouped by detected standard (rebuilt by `refreshSynthCatalog()`).
    public internal(set) var synthEntries: [SynthTrackEntry] = []
    public internal(set) var synthCounts: [SynthCategory: Int] = [:]
    /// Normalised path → category (playlist pages show it per row).
    public internal(set) var synthCategoryByPath: [String: SynthCategory] = [:]
    /// Parsed saved lists, reused while their `modifiedAt` is unchanged.
    var synthDocCache: [UUID: PlaylistDocument] = [:]
    /// Paths a sync already tried and could not index (missing file).
    var synthSyncSkipped: Set<String> = []
    var synthRefreshTask: Task<Void, Never>?
    var synthSyncTask: Task<Void, Never>?
    /// Pending list awaiting save/discard/cancel confirmation.
    /// 播放此清單 awaiting 「清空待播清單」confirmation (queueCoordinator.queue was not empty).
    /// Pending Finder-open URLs awaiting dirty-queueCoordinator.queue confirmation (app bundle D8).
    /// Last deleted saved list (restored by the toast's 復原 action).
    /// Last deleted queueCoordinator.queue item (10s undo toast window).
    /// Source used when ⌘S has no origin (created on demand).
    /// Source keys (port << 8 | channel) muted/soloed this song.

    public var hasSong: Bool { songMetadata != nil }
    public var canStep: Bool { queueCoordinator.queueCount != nil }
    public var lcdTint: DesignTokens.LCDTint {
        DesignTokens.LCDTint(rawValue: settings.lcdTintRaw) ?? .green
    }

    public internal(set) var songMetadata: SongMetadata?
    private(set) var scoreSnapshot: ScoreTimelineSnapshot? {
        didSet {
            scoreRevision += 1
            refreshBPM()
        }
    }
    private(set) var scoreRevision = 0
    private var silentChannels: [DestinationKey: ChannelTelemetrySnapshot] = [:]
    private(set) var staffKeys: [DestinationKey] = []
    var staffChannels: [DestinationKey: ChannelTelemetrySnapshot] {
        channels.isEmpty ? silentChannels : channels
    }

    func scoreSeconds(at date: Date) -> Double {
        guard transport.isPlaying else { return position.songSeconds }
        return interpolatedSeconds(
            base: pollBaseSeconds, baseDate: pollBaseDate, now: date,
            tempoScale: transport.tempoScale,
            duration: durationSeconds)
    }
    // Written on the main actor (init/start/transport.stop), read once in deinit.
    nonisolated(unsafe) private var streamTasks: [Task<Void, Never>] = []
    /// Windows that can be seen right now; the main one is assumed until its
    /// reporter says otherwise (tests and previews never report).
    @ObservationIgnored private var visibleSurfaces: Set<DisplaySurface> = [.main]
    @ObservationIgnored private var appHidden = false
    @ObservationIgnored private var displayActive = true
    /// Set by the first window report: only then does the display clock run.
    @ObservationIgnored private var windowsReporting = false
    /// Engine stream values waiting for the next display-clock tick (only
    /// while the clock runs; otherwise they apply on arrival).
    @ObservationIgnored private var pendingPosition: SongPosition?
    /// Arrival wall time of `pendingPosition` (poll sample time is unknown;
    /// arrival is the consistent reference the blend extrapolates from).
    @ObservationIgnored private var pendingPositionArrival = Date()
    @ObservationIgnored private var lastPollArrival = Date.distantPast
    @ObservationIgnored private var pendingTelemetry: [[ChannelTelemetrySnapshot]] = []
    @ObservationIgnored private var displayClockRunning = false
    @ObservationIgnored nonisolated(unsafe) private var displayClockObserver: UUID?
    @ObservationIgnored private var pollBaseSeconds = 0.0
    @ObservationIgnored private var pollBaseDate = Date()
    /// Drops in-flight telemetry after transport.stop/transport.seek/ended/load: sweeps only run
    /// while playing, so anything arriving later is stale and must not
    /// resurrect cleared voices. Released on the next `.playing`.
    private var telemetrySuppressed = false
    /// Number of `load(url:)` calls in flight: rapid next/previous taps
    /// overlap their loads, and only the last one to finish may drop the
    /// Now Playing card (an earlier finisher must not clear it).
    private var activeLoadCount = 0
    /// Per-song remembered settings (tempo today).
    let songPreferences: SongPreferencesStore
    /// Debounced tempo write: the value and the song it belongs to are
    /// captured when scheduled, so a quick song change cannot misfile it.
    /// Same debounce for the per-song standard (value nil = clear).
    // Latest requested (not yet engine-confirmed) stepper values, so
    // rapid taps accumulate instead of re-reading the stale confirmed one.
    private var masterGainTask: Task<Void, Never>?
    private var lcdTintOverride: DesignTokens.LCDTint?

    /// - Parameter engine: nil creates a live engine (startAudio: true).
    ///   Tests inject a headless engine instead.
    public init(
        engine: MIDIPlayerEngine? = nil, settings: SettingsStore? = nil,
        playlistStore: PlaylistStore? = nil, romLibrary: MT32ROMLibrary? = nil,
        demoDirectory: URL? = nil, library: LibraryStore? = nil,
        songPreferences: SongPreferencesStore? = nil,
        updates: UpdateCoordinator? = nil
    ) {
        let settings = settings ?? SettingsStore()
        self.settings = settings
        // Tests inject a headless engine: never let them touch the user's
        // real preference database.
        self.songPreferences =
            songPreferences
            ?? (engine == nil
                ? SongPreferencesStore.standard() : SongPreferencesStore.inMemory())
        if self.songPreferences.isDegraded {
            // Degraded (no database): settings will not survive this launch.
            toasts.enqueue(L10n.tr("ui.5c4e3da156"))
        }
        self.romLibrary = romLibrary ?? MT32ROMLibrary()
        self.demoDirectory =
            demoDirectory
            ?? AppPaths.applicationSupportDirectory
            .appendingPathComponent("MIDIPlayer/Demos", isDirectory: true)
        let initialProfile = settings.soundFontProfile()
        self.playlistStore = playlistStore ?? PlaylistStore(health: persistenceHealth)
        // Same rule for the library index: a headless-engine (test) view
        // model must never file its temp files in the user's real library.json.
        self.library = library ?? LibraryStore(persists: engine == nil, health: persistenceHealth)
        if let engine {
            self.engine = engine
        } else {
            self.engine = MIDIPlayerEngine(
                soundFontProfile: initialProfile, startAudio: true
            )
        }
        self.recentFiles = settings.recentFilePaths.map { URL(fileURLWithPath: $0) }
        self.backendSelection = settings.backendSelection
        self.analyzer = SpectrumAnalyzer()
        self.soundStage = settings.soundStage
        self.transport = TransportController(
            engine: self.engine, settings: settings, toasts: toasts,
            analyzer: self.analyzer, persistenceHealth: persistenceHealth,
            songPreferences: self.songPreferences)
        self.queueCoordinator = QueueCoordinator(
            playlistStore: self.playlistStore, library: self.library,
            engine: self.engine, settings: settings, toasts: toasts)
        self.nowPlaying = NowPlayingCoordinator(queue: self.queueCoordinator.queue)
        self.soundFontEditor = SoundFontEditor(
            engine: self.engine, settings: settings, toasts: toasts)
        self.exports = ExportCoordinator(
            engine: self.engine, settings: settings, toasts: toasts,
            songPreferences: self.songPreferences)
        self.updates = updates ?? UpdateCoordinator(settings: settings)
        self.updates.isBusyProvider = { [weak self] in
            guard let self else { return false }
            return self.transport.isPlaying
                || self.transport.playbackState == .loading
                || self.exports.exportProgress != nil
                || self.queueCoordinator.isAutoAdvancing
        }
        self.updates.canPresentBannerProvider = { [weak self] in
            guard let self else { return false }
            return self.uiActive && !self.mainContentSuspended
        }
        self.transport.onPlaybackStateChanged = { [weak self] _ in
            self?.updates.handleActivityChanged()
            self?.nowPlaying.sync()
        }
        self.transport.onSeekCompleted = { [weak self] targetSeconds in
            guard let self else { return }
            // The engine's confirming position poll has not landed yet;
            // align the interpolation base with the seek target right away
            // so the system card reports the new spot, not the old seconds.
            pollBaseSeconds = targetSeconds
            pollBaseDate = Date()
            displaySeconds = targetSeconds
            nowPlaying.sync(forceElapsedResync: true)
        }
        self.transport.onTempoChanged = { [weak self] in
            self?.nowPlaying.sync(forceElapsedResync: true)
        }
        self.queueCoordinator.onQueueStateChanged = { [weak self] in
            self?.nowPlaying.sync()
        }
        self.exports.onExportActivityChanged = { [weak self] _ in
            self?.updates.handleActivityChanged()
        }
        self.queueCoordinator.onAutoAdvanceFinishedAction = { [weak self] in
            self?.updates.handleActivityChanged()
        }
        self.romSetupTask = Task { [weak self] in
            await self?.prepareROMLibrary()
        }
        self.exports.contextProvider = { [weak self] in
            guard let self else { return ExportCoordinator.Context() }
            return ExportCoordinator.Context(
                tempoScale: transport.tempoScale, transpose: transport.transpose,
                mutedSources: transport.mutedSources, soloedSources: transport.soloedSources,
                backendSelection: backendSelection, standardOverride: transport.standardOverride,
                currentSongURL: songMetadata?.url, songTitle: songTitle,
                synthCategoryByPath: synthCategoryByPath, songMetadata: songMetadata,
                effectiveStandardOverride: transport.effectiveStandardOverride,
                standardOverrideByPath: transport.standardOverrideByPath,
                activeBackendID: activeBackendID, backendName: backendName,
                soundFontReport: soundFontEditor.soundFontReport,
                mt32Title: BackendChoices.mt32Title(self),
                romAvailable: !self.romLibrary.inspection.complete.isEmpty)
        }
        self.exports.flushPendingStandardSaveAction = { [weak self] in
            self?.transport.flushPendingStandardSave()
        }
        self.exports.reportErrorAction = { [weak self] error in self?.report(error) }
        self.soundFontEditor.isBackendChanging = { [weak self] in
            self?.backendChanging ?? false
        }
        self.transport.currentQueueItem = { [weak self] in self?.queueCoordinator.queue.currentItem
        }
        self.transport.loadQueueItemAction = { [weak self] item in
            await self?.queueCoordinator.loadQueueItem(item)
        }
        self.transport.loadInitialQueueTrackAction = { [weak self] in
            guard let self else { return false }
            return await self.queueCoordinator.loadFirstQualifiedTrack(autoPlay: false)
        }
        self.transport.hasSongProvider = { [weak self] in self?.hasSong ?? false }
        self.transport.currentSongURL = { [weak self] in self?.songMetadata?.url }
        self.transport.currentSongMetadata = { [weak self] in self?.songMetadata }
        self.transport.durationProvider = { [weak self] in self?.durationSeconds }
        self.transport.displaySecondsProvider = { [weak self] in self?.displaySeconds ?? 0 }
        self.transport.reportErrorAction = { [weak self] error in self?.report(error) }
        self.transport.clearVoicesAction = { [weak self] in self?.clearVoices() }
        self.transport.liftTelemetrySuppressionAction = { [weak self] in
            self?.telemetrySuppressed = false
        }
        self.transport.refreshEngineLineAction = { [weak self] in self?.refreshEngineLine() }
        self.transport.refreshSynthCatalogAction = { [weak self] in self?.refreshSynthCatalog() }
        self.transport.onEndedAction = { [weak self] in
            Task { [weak self] in await self?.queueCoordinator.autoAdvance() }
        }
        self.queueCoordinator.loadSongAction = { [weak self] url in
            await self?.load(url: url)
        }
        self.queueCoordinator.playAction = { [weak self] in
            await self?.transport.play()
        }
        self.queueCoordinator.hasSongProvider = { [weak self] in self?.hasSong ?? false }
        self.queueCoordinator.currentSongURLProvider = { [weak self] in self?.songMetadata?.url }
        self.queueCoordinator.currentSongDurationProvider = { [weak self] in
            self?.durationSeconds
        }
        self.queueCoordinator.currentSongSegmentCountProvider = { [weak self] in
            self?.songMetadata?.segmentCount
        }
        self.queueCoordinator.resetSongStateAction = { [weak self] in self?.resetSongState() }
        self.queueCoordinator.clearVoicesAction = { [weak self] in self?.clearVoices() }
        self.queueCoordinator.syncPlaylistStandardsAction = { [weak self] in
            self?.syncPlaylistStandardsToInspector()
        }
        self.queueCoordinator.refreshSynthCatalogAction = { [weak self] in
            self?.refreshSynthCatalog()
        }
        self.queueCoordinator.requestSynthRefreshAction = { [weak self] in
            self?.requestSynthRefresh()
        }
        self.queueCoordinator.closePlaylistAction = { [weak self] in
            self?.playlistVisible = false
        }
        self.queueCoordinator.openURLsAction = { [weak self] urls in
            await self?.open(urls: urls)
        }
        self.queueCoordinator.playNowAction = { [weak self] url in
            await self?.playNow(url: url)
        }
        self.nowPlaying.hasSongProvider = { [weak self] in self?.hasSong ?? false }
        self.nowPlaying.isTransportLoadingProvider = { [weak self] in
            guard let self else { return false }
            return self.activeLoadCount > 0 || self.transport.playbackState == .loading
        }
        self.nowPlaying.titleProvider = { [weak self] in self?.songTitle }
        self.nowPlaying.durationProvider = { [weak self] in self?.durationSeconds }
        self.nowPlaying.elapsedProvider = { [weak self] in self?.displaySeconds ?? 0 }
        self.nowPlaying.tempoScaleProvider = { [weak self] in
            self?.transport.tempoScale ?? 1.0
        }
        self.nowPlaying.playbackStateProvider = { [weak self] in
            self?.transport.playbackState ?? .idle
        }
        self.nowPlaying.playAction = { [weak self] in await self?.transport.play() }
        self.nowPlaying.pauseAction = { [weak self] in await self?.transport.pause() }
        self.nowPlaying.togglePlayPauseAction = { [weak self] in
            await self?.transport.togglePlay()
        }
        self.nowPlaying.stopAction = { [weak self] in await self?.transport.stop() }
        self.nowPlaying.nextTrackAction = { [weak self] in
            await self?.queueCoordinator.stepNext()
        }
        self.nowPlaying.canStepNextProvider = { [weak self] in
            self?.queueCoordinator.canStepNextConsideringShortSkip ?? false
        }
        self.nowPlaying.canStepPreviousProvider = { [weak self] in
            self?.queueCoordinator.canStepPreviousConsideringShortSkip ?? false
        }
        self.nowPlaying.previousTrackAction = { [weak self] in
            // 媒體鍵上一首：3 秒規則已在 handlePreviousTrack 判定。這裡
            // 跳過短曲靜態探測（無副作用，不中斷原曲、不閃卡片）；若被更
            // 新的切歌操作取代則靜默結束；找不到合格曲目時回退——有歌且
            // 已播放 → 回本曲開頭（Apple Music 首曲規則，不停播），無歌且
            // 確實跳過短曲 → 補一行短提示。
            guard let self else { return }
            switch await self.queueCoordinator.stepPreviousOutcome(toastIfNoCandidate: false) {
            case .stepped, .superseded:
                return
            case .noCandidate(let skippedShort):
                if self.hasSong {
                    if self.displaySeconds > 0 {
                        await self.transport.seek(to: 0)
                    }
                } else if skippedShort {
                    self.queueCoordinator.enqueueNoneLongerToastIfSkipEnabled()
                }
            }
        }
        self.nowPlaying.seekAction = { [weak self] seconds in
            await self?.transport.seek(to: seconds)
        }
        if let session = self.playlistStore.loadSession(), !session.items.isEmpty {
            let sourceName = session.sourceListID.flatMap {
                self.playlistStore.loadDocument(id: $0)?.name
            }
            self.queueCoordinator.queue.restore(session: session, sourceListName: sourceName)
            self.queueCoordinator.syncQueueState()
        }
        // Songs of older saved lists / the restored queueCoordinator.queue that the index has
        // never scanned get their synth category in the background.
        syncPlaylistStandardsToInspector()
        startStreams()
        // The 250 ms debounce must not lose the last speed change on quit.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.transport.flushPendingTempoSave()
                self?.transport.flushPendingStandardSave()
            }
        }
        // Hiding the app pauses every window's per-frame views (see
        // `refreshDisplayActivity`); window close/cover is reported per window.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didHideNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appHidden = true
                self?.refreshDisplayActivity()
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didUnhideNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appHidden = false
                self?.refreshDisplayActivity()
            }
        }
        // Missing-file caches are refreshed when the app comes back, never from
        // a SwiftUI body. Resolution runs off-main inside the stores.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshMissingCaches()
                Task { [weak self] in await self?.updates.checkInBackgroundIfNeeded() }
            }
        }
        Task { [weak self] in
            guard let self else { return }
            let tap = await self.engine.realtimePCMTap()
            self.analyzer.attach(tap: tap)
        }
        restoreSoundStage()
        observePersistenceHealth()
    }

    deinit {
        streamTasks.forEach { $0.cancel() }
        if let displayClockObserver {
            Task { @MainActor in DisplayClock.shared.stop(observer: displayClockObserver) }
        }
    }

    // Lifetime: app-scoped (owned by the Scene). Stream tasks hold weak
    // self per item and break when it is gone; deinit cancels them and
    // unregisters the display-clock observer.

    // MARK: - Overlays

    public func togglePlaylist() {
        playlistVisible.toggle()
    }

    public func showFileSheet() {
        playlistVisible = false
        fileSheetShown = true
    }

    public func toggleSettings() {
        playlistVisible = false
        settingsPinned.toggle()
    }

    // MARK: - Transport (set-after-success; errors toast + log)

    public func openDocument() async {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = MIDIFileIntake.contentTypes(includePlaylists: true)
        guard panel.runModal() == .OK else { return }
        await open(urls: panel.urls)
    }

    /// ⇧⌘O 加入目前佇列: picks files/folders and only appends (never loads
    /// over the current song).
    public func addFilesToQueue() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = MIDIFileIntake.contentTypes(includePlaylists: false)
        guard panel.runModal() == .OK else { return }
        let midis = MIDIFileIntake.midiFiles(in: panel.urls)
        guard !midis.isEmpty else {
            toasts.enqueue(DesignTokens.Copy.noMIDIFound)
            return
        }
        queueCoordinator.appendToQueue(urls: midis)
        toasts.enqueue(DesignTokens.Copy.addedToQueue(midis.count))
    }

    /// Shared ⌘O / file-sheet behavior: one .m3u8 imports as a list; one
    /// MIDI file plays now; several files or folders join the queueCoordinator.queue and the
    /// first starts only when nothing is loaded yet.
    public func open(urls: [URL]) async {
        guard !urls.isEmpty else { return }
        if urls.count == 1, MIDIFileIntake.isPlaylist(urls[0]) {
            await importPlaylist(from: urls[0])
            return
        }
        let midis = MIDIFileIntake.midiFiles(in: urls)
        guard !midis.isEmpty else {
            toasts.enqueue(DesignTokens.Copy.noMIDIFound)
            return
        }
        if midis.count == 1, urls.count == 1, !urls[0].hasDirectoryPath {
            await playNow(url: midis[0])
        } else {
            queueCoordinator.appendToQueue(urls: midis)
            toasts.enqueue(DesignTokens.Copy.addedToQueue(midis.count))
            if !hasSong {
                // 未載入狀態起播：與播放鍵同一入口，啟用短曲跳過時跳過
                // 起點短曲（單檔直開走 playNow，尊重明確單曲意圖）。
                _ = await queueCoordinator.loadFirstQualifiedTrack(autoPlay: false)
            }
        }
    }

    /// Plays one file immediately (main-panel drop, recent file ▶). An empty
    /// queueCoordinator.queue adopts it as a one-song queueCoordinator.queue; otherwise the queueCoordinator.queue is untouched.
    public func playNow(url: URL, sequence: Int? = nil) async {
        // 零軌檔靜默略過：不入佇列、不載入；直接跳到目前曲目之後第一首
        // 可播曲（無下一首則維持播放中歌曲原狀），不提示任何錯誤。
        if await queueCoordinator.isZeroTrackFile(url) {
            if let next = await queueCoordinator.firstPlayableIndexAfterCurrentSkippingZeroTracks()
            {
                await queueCoordinator.playQueueItem(at: next)
            }
            return
        }
        nextLoadSequence = sequence
        defer { nextLoadSequence = nil }
        library.add(urls: [url])
        let item = playlistStore.makeItem(for: url)
        if queueCoordinator.queue.queue.isEmpty {
            queueCoordinator.queue.loadSingle(item)
            self.queueCoordinator.syncQueueState()
            await load(url: url)
            if hasSong { await transport.play() }
        } else {
            // Keep queueCoordinator.queue and player in sync: the song joins right after the
            // current one (queueCoordinator.queue shows ●) and plays from there.
            queueCoordinator.queue.appendItems([item])
            queueCoordinator.queue.moveToPlayNext(from: queueCoordinator.queue.queue.count - 1)
            guard let idx = queueCoordinator.queue.queue.firstIndex(where: { $0.id == item.id })
            else { return }
            await queueCoordinator.playQueueItem(at: idx)
        }
    }

    /// Imports an .m3u8/.m3u as a new saved list and loads it as the queueCoordinator.queue.
    /// A dirty queueCoordinator.queue asks 儲存／不儲存／取消 first (same gate as the library).
    public func importPlaylist(from url: URL) async {
        let (doc, missing) = playlistStore.importM3U(from: url)
        toasts.enqueue(DesignTokens.Copy.importedList(doc.items.count, missing: missing))
        queueCoordinator.openList(doc)
        guard queueCoordinator.pendingListDoc == nil else { return }
        if !queueCoordinator.queue.queue.isEmpty {
            // 未載入狀態起播：從清單開頭找第一首合格曲目（啟用短曲跳過時
            // 跳過開頭短曲）。
            _ = await queueCoordinator.loadFirstQualifiedTrack(from: 0, autoPlay: false)
        }
    }

    public func load(url: URL, sequence: Int? = nil) async {
        await romSetupTask?.value
        await pushOplControls()
        // A tempo change still waiting for its debounce belongs to the song
        // we are leaving: write it now, before the tempo is replaced.
        transport.flushPendingTempoSave()
        transport.flushPendingStandardSave()
        // Remembered tempo for this song, else 1.0× (a new song never
        // inherits the previous song's speed).
        transport.tempoScale =
            songPreferences.tempoScale(for: url)
            .map { min(max($0, DesignTokens.tempoMin), DesignTokens.tempoMax) } ?? 1.0
        // Per-song standard, else the global lock, else detection. The song
        // value rides in `songStandard`, so it does not stick to the next load.
        let rememberedStandard = songPreferences.standardOverride(for: url)
        var options = LoadOptions()
        let loadSequence = sequence ?? nextLoadSequence
        nextLoadSequence = nil
        if let loadSequence { options.sequenceMode = .single(loadSequence) }
        options.backend = backendSelection
        options.standardOverride = transport.standardOverride
        options.songStandard = rememberedStandard
        options.transpose = Int8(transport.transpose)
        options.tempoScale = transport.tempoScale
        options.loopMode = transport.loopMode
        options.trimLeadingSilence = settings.trimLeadingSilence
        options.forcedEncoding = forcedTextEncoding
        activeLoadCount += 1
        var loadSucceeded = false
        defer {
            activeLoadCount -= 1
            // Only the last finishing (or failing) load may drop the
            // card: an overlapping load is still keeping it alive.
            if !loadSucceeded, activeLoadCount == 0 {
                nowPlaying.sync()
            }
        }
        resetSongState()
        transport.songStandardOverride = rememberedStandard
        do {
            try await engine.load(url: url, options: options)
            if effectiveMasterGainDB != 0 {
                do { try await engine.setMasterGainDB(Float(effectiveMasterGainDB)) } catch {
                    report(error)
                }
            }
            // The load awaited seconds; any previous song's in-flight
            // telemetry landed during it (stream latency is ~ms). Release so
            // this song's pre-transport.play backend polls flow (subtitle completeness).
            telemetrySuppressed = false
            songMetadata = await engine.currentSongMetadata()
            recentFiles.removeAll { $0 == url }
            recentFiles.insert(url, at: 0)
            if recentFiles.count > 10 { recentFiles.removeLast() }
            settings.recentFilePaths = recentFiles.map(\.path)
            lyricTimeline = await engine.currentLyricsTimeline() ?? LyricsTimeline()
            scoreSnapshot = await engine.currentScoreSnapshot()
            transport.loopRanges = await engine.currentLoopRanges()
            soundFontEditor.soundFontReport = await engine.activeSoundFontReport()
            activeROMReport = await engine.activeMT32ROMReport()
            songTitle = songMetadata?.title
            durationSeconds = songMetadata?.durationSeconds
            refreshEngineLine()
            await noteLoadDiagnostics()
            noteBackendMismatch()
            loadSucceeded = true
            // Force: reloading a same-length song must move the card's
            // elapsed back to 0 even without a structural change.
            nowPlaying.sync(forceElapsedResync: true)
        } catch {
            // The defer drops the card when this was the only load in
            // flight (nothing else keeps it alive). Zero-track files fail
            // load with invalidSequenceIndex; the queue paths already skip
            // them silently, so never surface that error to the user.
            var suppressZeroTrackError = false
            if let engineError = error as? EngineError,
                case .invalidSequenceIndex(_) = engineError
            {
                suppressZeroTrackError = await queueCoordinator.isZeroTrackFile(url)
            }
            if !suppressZeroTrackError { report(error) }
        }
    }

    private func prepareROMLibrary() async {
        do {
            try romLibrary.prepare()
            if let old = settings.mt32ROMDirectory {
                if FileManager.default.fileExists(atPath: old.path) {
                    await romLibrary.inspectSelection([old])
                    try await romLibrary.importPreview()
                } else {
                    romMigrationWarning = L10n.tr("ui.6382323f78")
                }
                settings.mt32ROMDirectory = nil
            }
            await romLibrary.refresh()
            await engine.setMT32ROM(
                directory: romLibrary.directory, machineID: settings.mt32MachineID)
        } catch {
            toasts.enqueue(L10n.tr("ui.0e275c06a1", "\(error.localizedDescription)"))
        }
    }

    public func selectMT32Machine(_ machineID: String?) async {
        await romSetupTask?.value
        settings.mt32MachineID = machineID
        await engine.setMT32ROM(directory: romLibrary.directory, machineID: machineID)
        if case .active = await engine.activeMT32ROMReport() {
            toasts.enqueue(L10n.tr("ui.1d319d2802"), action: .applyMT32)
        }
    }

    public func ensureROMLibraryReady() async { await romSetupTask?.value }

    /// Saves the managed ROM directory + selected machine into the engine
    /// (pure settings; never rebuilds or switches the live backend).
    public func saveMT32ROMSettings() async {
        await engine.setMT32ROM(directory: romLibrary.directory, machineID: settings.mt32MachineID)
    }

    /// Header-only SoundFont preflight, forwarded to the engine statics so
    /// views never reach the engine directly.
    public func inspectSoundFont(at url: URL) async throws -> SoundFontInfo {
        try await MIDIPlayerEngine.inspectSoundFont(at: url)
    }

    /// MU-2000 ROM selection, forwarded to the engine statics so views
    /// never reach the engine directly. A validated in-place folder wins;
    /// otherwise the scanned files are imported into `root`. Returns nil
    /// when only a partial set was written.
    private var resolvingMU2000ROM = false

    public func resolveMU2000ROM(at folder: URL, into root: URL) async throws -> URL? {
        guard !resolvingMU2000ROM else { throw EngineError.cancelled }
        resolvingMU2000ROM = true
        defer { resolvingMU2000ROM = false }
        return try await Task.detached(priority: .userInitiated) {
            if folder.hasDirectoryPath, await MIDIPlayerEngine.validateMU2000ROM(at: folder) {
                return Optional(folder)
            }
            let scan = try ROMSource(folder, mu: true)
            return try withExtendedLifetime(scan) {
                try MIDIPlayerEngine.importMU2000ROM(files: scan.files, into: root)
            }
        }.value
    }

    public func applyMT32Selection() async {
        guard !backendChanging else { return }
        await soundFontEditor.waitForSoundFontEdits()
        guard !backendChanging else { return }
        backendChanging = true
        defer { backendChanging = false }
        do {
            let result = try await engine.applyMT32ROMSelection()
            activeROMReport = await engine.activeMT32ROMReport()
            toasts.enqueue(
                result == .cancelledBySongChange
                    ? L10n.tr("ui.99d522311d") : L10n.tr("ui.35cc90d3bf"))
        } catch { report(error) }
    }

    private var forcedTextEncoding: String.Encoding? {
        switch settings.encodingRegion {
        case "UTF-8": .utf8
        case "Big5": EncodingDetector.cjkBig5
        case "Shift-JIS": .shiftJIS
        case "GB18030": EncodingDetector.cjkGB18030
        default: nil
        }
    }

    /// 匯入的音色庫一律先以「未啟用」加入（只有預設那組維持啟用），
    /// 避免一匯入就改變現有音色；要使用時由使用者手動開啟。
    /// Watches the shared persistence record and toasts new failures
    /// (throttled per source+message by `PersistenceHealth`).
    /// Re-registers after every change; stops when the VM goes away.
    private func observePersistenceHealth() {
        withObservationTracking {
            _ = persistenceHealth.lastErrorBySource
            _ = persistenceHealth.failureCount
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.presentPersistenceErrors()
                self.observePersistenceHealth()
            }
        }
    }

    private func presentPersistenceErrors() {
        for (source, message) in persistenceHealth.lastErrorBySource {
            guard persistenceHealth.consumeNotification(source) else { continue }
            let label: String
            switch source {
            case .library: label = L10n.tr("ui.ad5c3e3302")
            case .playlists: label = L10n.tr("copy.playlist")
            case .songPreferences: label = L10n.tr("ui.49b9f6ea37")
            }
            toasts.enqueue(L10n.tr("ui.6d8e4bf2d0", "\(label)", "\(message)"))
        }
    }

    /// Per-song standard resolved from the cached fingerprints (nil = auto).
    public func standardOverride(for item: PlaylistItem) -> MIDIStandard? {
        transport.standardOverrideByPath[SynthTrackCatalog.key(for: item)]
    }

    /// Coalescing master-gain push for slider drags (latest value wins);
    /// views call this synchronously per tick.
    public func scheduleMasterGain(_ db: Double) {
        masterGainTask?.cancel()
        masterGainTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            await self?.setMasterGain(db)
        }
    }

    public func setBackend(_ selection: BackendSelection) async {
        do { _ = try await applyBackend(selection, persist: true) } catch { report(error) }
    }

    /// Session-only backend switch (control surface): same live rebuild
    /// as `setBackend`, but `settings.backendSelection` is untouched, so
    /// the choice dies with this launch. Returns false when a backend
    /// change is already in flight.
    @discardableResult
    public func setSessionBackend(_ selection: BackendSelection) async throws -> Bool {
        try await applyBackend(selection, persist: false)
    }

    private func applyBackend(_ selection: BackendSelection, persist: Bool) async throws -> Bool {
        await romSetupTask?.value
        guard !backendChanging else { return false }
        await soundFontEditor.waitForSoundFontEdits()
        guard !backendChanging, !oplModeChanging else { return false }
        backendChanging = true
        defer { backendChanging = false }
        await pushOplControls()
        try await engine.setBackend(selection)
        scoreSnapshot = await engine.currentScoreSnapshot()
        activeROMReport = await engine.activeMT32ROMReport()
        soundFontEditor.soundFontReport = await engine.activeSoundFontReport()
        if case .fixed = selection, let live = await engine.liveBackendID() {
            backendSelection = .fixed(live)
        } else {
            backendSelection = selection
        }
        if persist {
            sessionBackendSelection = nil
            settings.backendSelection = backendSelection
        } else {
            sessionBackendSelection = backendSelection
        }
        refreshEngineLine()
        lastBackendHintKey = nil
        if hasSong { noteBackendMismatch() }
        return true
    }

    /// User-selected WOPL bank for the ymfm engine: store bookmark +
    /// path, push to the engine, rebuild the live backend to apply.
    /// GUI entry point: failures surface as a toast (see `report`).
    public func setOplBank(url: URL) async {
        do { try await applyOplBank(url) } catch { report(error) }
    }

    /// Back to the bundled DMXOPL3 bank (GUI: failures toast).
    public func clearOplBank() async {
        do { try await applyOplBank(nil) } catch { report(error) }
    }

    /// CLI selections must parse before committing; the GUI allows a bundled fallback.
    func applyOplBank(_ url: URL?, validate: Bool = false) async throws {
        guard !oplModeChanging, !backendChanging else {
            throw ControlError.busy("FM settings are changing")
        }
        oplModeChanging = true
        defer { oplModeChanging = false }
        if validate, let url {
            do {
                try await Task.detached { try OPL3Settings.validateBank(at: url) }.value
            } catch {
                throw ControlError.invalid("Invalid WOPL bank \(url.path): \(error)")
            }
        }
        let bookmark = url.flatMap { try? BookmarkResolver.makeBookmark(for: $0) }
        try await engine.applyOplBankPath(url?.path)
        settings.oplBankBookmark = bookmark
        settings.oplBankPath = url?.path
    }

    /// FM/OPL3 synthesis mode (原版 1 顆 / 專業版 12 顆): persists the
    /// choice, then lets the engine apply it to the live FM backend
    /// (force-rebuild when needed; also covers a load in flight).
    /// The persisted backend selection — including a session-only
    /// choice — is never touched, and non-FM sessions are unaffected.
    /// On failure the engine keeps the mode still sounding, so the
    /// persisted choice reverts to it — unless a newer choice has
    /// since superseded this one, which is never rolled back.
    public func setOplMode(_ mode: OPL3Mode) async {
        do { try await applyOplMode(mode) } catch { report(error) }
    }

    func applyOplMode(_ mode: OPL3Mode) async throws {
        guard !oplModeChanging, !backendChanging else {
            throw ControlError.busy("FM settings are changing")
        }
        guard settings.oplMode != mode else { return }
        let previous = settings.oplMode
        settings.oplMode = mode
        oplModeChanging = true
        defer { oplModeChanging = false }
        do {
            try await engine.applyOplMode(mode)
        } catch {
            guard settings.oplMode == mode else { return }
            settings.oplMode = previous
            throw error
        }
    }

    private func pushOplControls() async {
        await engine.setOplMode(settings.oplMode)
        await engine.setOplBankPath(settings.resolvedOplBankPath)
    }

    /// Applies the gain to the engine without blocking the caller: the
    /// UI state (settings / mute flag) is already updated, and the
    /// engine applies on its command queue right after. Errors surface
    /// as a toast but never roll the UI state back.
    private func applyGainToEngine(_ db: Double) {
        Task { [weak self] in
            guard let self else { return }
            do { try await engine.setMasterGainDB(Float(db)) } catch { report(error) }
        }
    }

    public func setMasterGain(_ db: Double) async {
        sessionMasterGainDB = nil
        settings.masterGainDB = db
        isMasterMuted = false
        applyGainToEngine(db)
    }

    /// Keyboard volume step (⌘↑ / ⌘↓): ±3 dB clamped to −60…+6. Stepping
    /// up while muted unmutes from the pre-mute level.
    public func stepMasterGain(by delta: Double) async {
        let base = sliderGainDB
        sessionMasterGainDB = nil
        let target = min(
            max(base + delta, DesignTokens.volumeMinDB), DesignTokens.volumeMaxDB)
        settings.masterGainDB = target
        isMasterMuted = false
        applyGainToEngine(target)
    }
    /// Session-only gain (control surface): engine + mirror update,
    /// `settings.masterGainDB` is untouched, and every later load
    /// reapplies it (see `load`).
    public func setSessionMasterGain(_ db: Double) async throws {
        masterGainTask?.cancel()
        let clamped = min(max(db, DesignTokens.volumeMinDB), DesignTokens.volumeMaxDB)
        sessionMasterGainDB = clamped
        isMasterMuted = false
        try await engine.setMasterGainDB(Float(clamped))
    }

    /// Drops the session gain and restores the persisted level (or mute).
    public func clearSessionMasterGain() async throws {
        sessionMasterGainDB = nil
        let gain = isMasterMuted ? DesignTokens.muteGainDB : settings.masterGainDB
        try await engine.setMasterGainDB(Float(gain))
    }

    /// Session-aware mute (control surface): unmuting returns to the
    /// session gain when one is active, else the persisted level.
    public func setMasterMuted(_ muted: Bool) async throws {
        guard muted != isMasterMuted else { return }
        if muted {
            isMasterMuted = true
            try await engine.setMasterGainDB(Float(DesignTokens.muteGainDB))
        } else {
            isMasterMuted = false
            let gain = sessionMasterGainDB ?? settings.masterGainDB
            try await engine.setMasterGainDB(Float(gain))
        }
    }

    /// Mute toggle (⌥⌘↓ / speaker button): remembers the current level,
    /// sends the mute gain to the engine without touching the persisted
    /// `settings.masterGainDB`, and restores the level on unmute.
    public func toggleMasterMute() async {
        do { try await setMasterMuted(!isMasterMuted) } catch { report(error) }
    }

    func report(_ error: Error) {
        let message: String
        if let engineError = error as? EngineError {
            message = userFacingMessage(for: engineError)
        } else {
            message = error.localizedDescription
        }
        if let engineError = error as? EngineError, engineError == .romUnavailable {
            settingsScrollTarget = "mt32"
            toasts.enqueue(message, action: .openMT32)
        } else if let engineError = error as? EngineError, engineError == .mu2000ROMUnavailable {
            settingsScrollTarget = "rom"
            toasts.enqueue(message, action: .openROMSettings)
        } else if let engineError = error as? EngineError, engineError == .noSoundFont {
            settingsPinned = true
            settingsScrollTarget = "soundfonts"
            toasts.enqueue(message, action: .openSoundFont)
        } else {
            toasts.enqueue(message)
        }
        diagnostics.append(
            Diagnostic(
                severity: .warning, code: .controlError, message: message
            ))
        refreshWarningCount()
    }

    // MARK: - Streams (one task each; bufferingNewest self-heals staleness)

    private func startStreams() {
        streamTasks.forEach { $0.cancel() }
        streamTasks = [
            Task { [weak self] in
                guard let stream = await self?.engine.playbackPositionStream() else { return }
                for await item in stream {
                    guard let self else { break }
                    self.notePosition(item.payload)
                }
            },
            Task { [weak self] in
                guard let stream = await self?.engine.channelTelemetryStream() else { return }
                for await item in stream {
                    guard let self else { break }
                    self.noteTelemetry(item.payload)
                }
            },
            Task { [weak self] in
                guard let stream = await self?.engine.hardwareDisplayStream() else { return }
                for await item in stream {
                    guard let self else { break }
                    self.noteDisplay(item.payload)
                }
            },
            Task { [weak self] in
                guard let stream = await self?.engine.stateChangesStream() else { return }
                for await item in stream {
                    guard let self else { break }
                    self.transport.noteState(item.payload)
                }
            },
            Task { [weak self] in
                guard let stream = await self?.engine.lyricsStream() else { return }
                for await item in stream {
                    guard let self else { break }
                    self.currentLyric = item.payload
                }
            },
            Task { [weak self] in
                guard let stream = await self?.engine.diagnosticsStream() else { return }
                for await item in stream {
                    guard let self else { break }
                    self.diagnostics.append(item.payload)
                    if self.diagnostics.count > 200 {
                        self.diagnostics.removeFirst(
                            self.diagnostics.count - 200
                        )
                    }
                    self.refreshWarningCount()
                }
            },
        ]
    }

    private func notePosition(_ position: SongPosition) {
        let arrival = Date()
        let pollGap = arrival.timeIntervalSince(lastPollArrival)
        lastPollArrival = arrival
        if displayClockRunning {
            pendingPosition = position
            pendingPositionArrival = arrival
            // While playing in the same segment, keep the interpolation
            // base untouched here: displayTick slews it toward the poll
            // (see there). Hard-resetting the base on every poll injects
            // the engine's stepped position + arrival jitter straight
            // into the playhead as frame-to-frame judder.
            if transport.playbackState == .playing,
                position.segment == positionSegment, pollGap < 1.0
            {
                return
            }
            // The observable mirrors wait for the display tick so one
            // frame is one layout pass; the interpolation base follows
            // every poll that reaches this path.
            pollBaseSeconds = position.songSeconds
            pollBaseDate = arrival
        } else {
            // No display clock (hidden window): applyPosition owns the
            // base update — it must still see the previous base to
            // predict the playhead and catch loop-backs and jumps.
            applyPosition(position)
        }
    }

    private func syncPositionMirrors(_ position: SongPosition) {
        self.position = position
        if position.segment != positionSegment { positionSegment = position.segment }
        let (bar, meter) = barAndMeter(
            tick: position.tick, snapshot: scoreSnapshot, segment: position.segment
        )
        self.bar = bar
        self.meter = meter
        refreshBPM()
    }

    func applyPosition(_ position: SongPosition) {
        let now = Date()
        // Judge against the predicted playhead, not the stale mirror: a
        // hidden window stops the display clock, so plain linear progress
        // would look like a jump otherwise (the media-key hotspot).
        let expected = expectedPlayhead(
            state: transport.playbackState, baseSeconds: pollBaseSeconds,
            baseDate: pollBaseDate, now: now, tempoScale: transport.tempoScale,
            duration: durationSeconds, staleSeconds: displaySeconds)
        // Read before syncPositionMirrors re-points positionSegment.
        let segmentChanged = position.segment != positionSegment
        syncPositionMirrors(position)
        pollBaseSeconds = position.songSeconds
        pollBaseDate = now
        displaySeconds = position.songSeconds
        // Segment jump or non-linear jump (A-B loop back): one explicit
        // elapsed resync; linear flow never publishes.
        if segmentChanged || isNonLinearJump(predicted: expected, polled: position.songSeconds) {
            nowPlaying.sync(forceElapsedResync: true)
        }
    }

    private func refreshBPM() {
        let bpm = bpmAt(
            tick: position.tick, snapshot: scoreSnapshot, segment: position.segment)
        if bpm != currentBPM {
            currentBPM = bpm
            refreshEngineLine()
        }
    }

    private func noteTelemetry(_ snapshots: [ChannelTelemetrySnapshot]) {
        guard !telemetrySuppressed else { return }  // stale in-flight: dropped
        if displayClockRunning {
            pendingTelemetry.append(snapshots)
        } else {
            applyTelemetry(snapshots)
        }
    }

    private func applyTelemetry(_ snapshots: [ChannelTelemetrySnapshot]) {
        guard !telemetrySuppressed else { return }  // suppressed since arrival
        // Part-meter levels ride on every snapshot (peaks change even when the
        // merged channel state doesn't); frames bypass the ViewModel.
        analyzer.updatePartLevels(targetDb: ChannelPartMeter.targetDb(snapshots: snapshots))
        let merged = mergedTelemetry(current: channels, incoming: snapshots)
        guard merged.changed else { return }
        channels = merged.merged
        let order = snapshots.map(\.key)
        if order != channelOrder {
            channelOrder = order
            staffKeys = order
        }
        refreshEngineLine()
        refreshLCDStatus()
    }

    /// Clears voices and suppresses late telemetry until the next `.playing`
    /// (a transport.seek that lands while already playing lifts it itself).
    private func clearVoices() {
        if !channels.isEmpty {
            silentChannels = channels.mapValues { value in
                var c = value
                c.peakL = 0
                c.peakR = 0
                c.activeMaskLo = 0
                c.activeMaskHi = 0
                return c
            }
        }
        channels = [:]
        channelOrder = []
        telemetrySuppressed = true
        pendingTelemetry = []
        refreshEngineLine()
        refreshLCDStatus()
    }

    private func noteDisplay(_ event: HardwareDisplayEvent) {
        lcdDisplaySource = event.source
        switch event {
        case .lcdText(_, let text):
            lcdText = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text  // whole-line replace (never marquee-merge)
        case .dotMatrix(_, _, let matrix):
            analyzer.showHardware(matrix)  // frames bypass the ViewModel
        }
    }

    /// Mini-player subline: clean music facts only (tempo, meter). No
    /// sound-source kinds and no SoundFont names. `backendName` is still
    /// tracked separately for menus that need the plain sound-source name.
    private func refreshEngineLine() {
        guard songMetadata != nil else {
            engineLine = nil
            backendName = nil
            return
        }
        let backends = Array(Set(channels.values.map { displayName(for: $0.key.backend) })).sorted()
        // Preserve across transport.stop/transport.seek/ended/rests: empty channels mean "no live
        // voices", not "no backend" (only a new load re-resolves the backend).
        if let resolved = backends.first {
            backendName = resolved
            activeBackendID = channels.values.map(\.key.backend)
                .min { displayName(for: $0) < displayName(for: $1) }
        }
        var parts: [String] = []
        if let bpm = currentBPM {
            parts.append("\(Int((bpm * transport.tempoScale).rounded())) BPM")
        }
        if let meter {
            parts.append(meter)
        }
        engineLine = parts.isEmpty ? nil : parts.joined(separator: DesignTokens.Copy.listSeparator)
    }

    private func refreshLCDStatus() {
        guard songMetadata != nil else {
            lcdStatus = nil
            return
        }
        let standards = Array(Set((songMetadata?.standards ?? []).map(displayName))).sorted()
        let standardText =
            songMetadata?.container == .play5
            ? "PLAY5"
            : (transport.effectiveStandardOverride.map(displayName)
                ?? standards.joined(separator: "/"))
        var voices = 0
        for snap in channels.values {
            voices += snap.activeMaskLo.nonzeroBitCount + snap.activeMaskHi.nonzeroBitCount
        }
        // Voices counted live; no sample-rate readout on the panel.
        lcdStatus = "\(standardText) · \(voices)"
    }

    private func noteLoadDiagnostics() async {
        let summary = await engine.diagnosticsSummary()
        for diag in summary.diagnostics where !diagnostics.contains(diag) {
            diagnostics.append(diag)
        }
        if diagnostics.count > 200 {
            diagnostics.removeFirst(diagnostics.count - 200)
        }
        refreshWarningCount()
        if let muFallback = summary.diagnostics.first(where: { $0.code == .mu2000ROMFallback }) {
            toasts.enqueue(muFallback.displayMessage, action: .openROMSettings)
        }
    }

    private func refreshWarningCount() {
        fileWarningCount = diagnostics.filter { $0.severity == .warning }.count
    }

    private func resetSongState() {
        transport.songStandardOverride = nil
        songMetadata = nil
        lyricTimeline = LyricsTimeline()
        scoreSnapshot = nil
        transport.loopRanges = []
        silentChannels = [:]
        staffKeys = []
        songTitle = nil
        durationSeconds = nil
        engineLine = nil
        backendName = nil
        lcdText = nil
        lcdStatus = nil
        lcdDisplaySource = nil
        currentBPM = nil
        activeBackendID = nil
        channels = [:]
        channelOrder = []
        telemetrySuppressed = true  // previous song's in-flight stays out
        pendingTelemetry = []
        pendingPosition = nil
        currentLyric = nil
        diagnostics = []
        fileWarningCount = 0
        transport.mutedSources = []
        transport.soloedSources = []
        position = SongPosition(segment: 0, tick: 0, songSeconds: 0)
        pollBaseSeconds = 0
        pollBaseDate = Date()
        displaySeconds = 0
        positionSegment = 0
        bar = nil
        meter = nil
        analyzer.toBaseline()
        nowPlaying.sync()  // song cleared/replaced: the card clears (kept while loading)
    }

    // MARK: - Display clock (poll corrections + wall-clock glide)

    public func beginHeadlessSession() {
        setWindowVisible(.main, false)
    }

    /// A window reporter's visibility change (closed, minimized, covered).
    func setWindowVisible(_ surface: DisplaySurface, _ visible: Bool) {
        let changed =
            visible
            ? visibleSurfaces.insert(surface).inserted
            : visibleSurfaces.remove(surface) != nil
        if changed || !windowsReporting {
            windowsReporting = true
            refreshDisplayActivity()
        }
    }

    /// Per-window UI flags plus the shared work behind them: the 30 Hz clock,
    /// spectrum analysis and the engine's telemetry cadence (5 Hz when no
    /// window can be seen).
    private func refreshDisplayActivity() {
        let main = !appHidden && visibleSurfaces.contains(.main)
        let mini = !appHidden && visibleSurfaces.contains(.miniPlayer)
        if uiActive != main { uiActive = main }
        if miniPlayerUIActive != mini { miniPlayerUIActive = mini }
        let suspended = mini && !visibleSurfaces.contains(.main)
        if mainContentSuspended != suspended { mainContentSuspended = suspended }
        let active = main || mini
        if active != displayActive {
            displayActive = active
            analyzer.setDisplayActive(active)
            Task { await engine.setTelemetryDisplayActive(active) }
        }
        if active && windowsReporting { startDisplayClock() } else { stopDisplayClock() }
        updates.handleActivityChanged()
    }

    /// Runs only once a window has reported, so headless tests keep applying
    /// stream values on arrival.
    private func startDisplayClock() {
        guard !displayClockRunning else { return }
        displayClockRunning = true
        analyzer.setDeferredPublishing(true)
        displayClockObserver = DisplayClock.shared.start { [weak self] in self?.displayTick() }
    }

    private func stopDisplayClock() {
        guard displayClockRunning else { return }
        displayTick()  // nothing pending is lost
        displayClockRunning = false
        analyzer.setDeferredPublishing(false)
        if let displayClockObserver {
            DisplayClock.shared.stop(observer: displayClockObserver)
            self.displayClockObserver = nil
        }
    }

    /// One frame: coalesced stream values, then the interpolated playhead.
    /// All times are the frame's presentation time (the display link's
    /// targetTimestamp via DisplayClock), so the playhead shows the song
    /// position when this frame reaches the screen; direct calls outside a
    /// clock tick (stopDisplayClock) fall back to the wall clock.
    private func displayTick() {
        let frameDate = DisplayClock.shared.currentFrameDate ?? Date()
        if let position = pendingPosition {
            pendingPosition = nil
            var blended = false
            if transport.playbackState == .playing, position.segment == positionSegment {
                let predicted = interpolatedSeconds(
                    base: pollBaseSeconds, baseDate: pollBaseDate, now: frameDate,
                    tempoScale: transport.tempoScale, duration: durationSeconds)
                let target =
                    position.songSeconds
                    + frameDate.timeIntervalSince(pendingPositionArrival) * transport.tempoScale
                let correction = blendedPosition(predicted: predicted, target: target)
                if correction.blended {
                    // Slew part of the remaining error this frame and
                    // re-anchor the base at the corrected value: over a
                    // few frames the playhead converges on the poll
                    // instead of jumping by its step/lag jitter at once.
                    // Large errors (seek, loop) fall through to the snap.
                    pollBaseSeconds = correction.value
                    pollBaseDate = frameDate
                    displaySeconds = correction.value
                    syncPositionMirrors(position)
                    blended = true
                }
            }
            if !blended { applyPosition(position) }
        }
        if !pendingTelemetry.isEmpty {
            let batches = pendingTelemetry
            pendingTelemetry = []
            for snapshots in batches { applyTelemetry(snapshots) }
        }
        if transport.playbackState == .playing {
            displaySeconds = interpolatedSeconds(
                base: pollBaseSeconds, baseDate: pollBaseDate,
                now: frameDate, tempoScale: transport.tempoScale,
                duration: durationSeconds
            )
        }
        analyzer.flushPendingFrame()
    }
}
