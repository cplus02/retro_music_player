// SPDX-License-Identifier: GPL-3.0-or-later
// single source of truth — consumes MIDIPlayerEngine API + all six
// AsyncStreams. No optimistic updates (mirrors change only after engine
// calls succeed); never subscribes to spectrum frames (visualizer owns that path).

import Foundation
import MidiAudio
import MidiEngineKit
import SwiftUI
import UniformTypeIdentifiers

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
    /// Async-verified playback-source availability (`playbackSources`
    /// lists only what this snapshot verified, plus the MT-32 sets
    /// `romLibrary` already scanned). Seeded in init from configured
    /// built-ins, then confirmed by `refreshPlaybackSources()`.
    public internal(set) var playbackSourceAvailability = PlaybackSourceAvailability()
    let playbackSourceProbe: PlaybackSourceProbe
    @ObservationIgnored var playbackSourceRefreshTask: Task<Void, Never>?
    @ObservationIgnored var playbackSourceRefreshGeneration: UInt64 = 0
    @ObservationIgnored var playbackSourceInputKey: String?
    public private(set) var backendChanging = false
    /// True while an FM mode switch is being applied by the engine
    /// (the settings picker disables itself on this, like backendChanging).
    public private(set) var oplModeChanging = false
    /// True while FluidSynth option toggles are being applied by the engine.
    public private(set) var fluidOptionsChanging = false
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
    private(set) var lcdSource: String?
    public var lcdText: String?
    private(set) var activeVoiceCount = 0
    /// Song-tempo BPM at the playhead (1.0x; nil without a tempo map).
    public var currentBPM: Double?
    /// Hardware family of the last real SysEx display event (nil = none seen).
    public var lcdDisplaySource: DisplaySource?
    /// Backend that currently owns the live channels (nil until resolved).
    public private(set) var activeBackendID: BackendID?
    /// Shared by the settings pane, quick controls and effect indicators.
    /// Per-song loudness balance (cached measurement + background meter).
    let loudness = LoudnessBalanceRunner()

    /// Toggles the per-song loudness balance and applies it to the live song.
    public func setLoudnessBalanceEnabled(_ enabled: Bool) async {
        guard settings.loudnessBalanceEnabled != enabled else { return }
        settings.loudnessBalanceEnabled = enabled
        guard enabled, let url = songMetadata?.url else {
            await loudness.disable(engine: engine)
            return
        }
        await loudness.songDidLoad(
            url: url, enabled: true, duration: songMetadata?.durationSeconds ?? 0,
            engine: engine)
    }
    public internal(set) var mixerSettings: MixerSettings
    public var mixerEffectsActive: Bool {
        mixerSettings.reverbMix > 0 || mixerSettings.width != 1 || mixerSettings.crossfeed
            || mixerSettings.eqDB.contains { $0 != 0 }
    }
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
    var sliderGainDB: Double { sessionMasterGainDB ?? settings.masterGainDB }
    /// Gain actually sounding: mute wins, then the session override,
    /// then the persisted level.
    public var effectiveMasterGainDB: Double {
        isMasterMuted ? DesignTokens.muteGainDB : sliderGainDB
    }
    @ObservationIgnored var mixerSettingsTask: Task<Void, Never>?
    public var channels: [DestinationKey: ChannelTelemetrySnapshot] = [:] {
        didSet {
            // Meter changes shouldn't invalidate the whole LCD.
            let count = channels.values.reduce(0) {
                $0 + $1.activeMaskLo.nonzeroBitCount + $1.activeMaskHi.nonzeroBitCount
            }
            if count != activeVoiceCount { activeVoiceCount = count }
        }
    }
    public var channelOrder: [DestinationKey] = []
    public var currentLyric: LyricLine?
    public var lyricTimeline = LyricsTimeline()
    public var diagnostics: [Diagnostic] = []
    public var fileWarningCount = 0
    /// Loop band fractions (nil until score view wires score loop ranges).
    public var backendSelection: BackendSelection = .automatic
    /// 上次已提醒的「音源＋格式」組合（見 `noteBackendMismatch`）；切換音源時清除。
    var lastBackendHintKey: String?
    /// "<normalised path>|<source id>" pairs already prompted this launch:
    /// an unavailable remembered source warns once per song+source and
    /// then stays quiet (the stored setting itself is always retained).
    var warnedInvalidPlaybackSources: Set<String> = []
    /// Sequence segment of the current load (Type 2 single-segment loads),
    /// so an in-place playback-source switch reloads the same segment.
    private var currentLoadSequence: Int?
    /// UUID of the queue row whose per-item routing governs the current
    /// load (the real loading row, captured before the engine load
    /// starts; queue copies get fresh UUIDs when a list is loaded, so
    /// this is never a saved-list item id). Nil for loads that did not
    /// come from a queue row — those resolve routing from the file
    /// preferences via ItemRouting.resolved on a routing-nil item.
    /// Cleared with the song state; reloads re-resolve the latest copy
    /// of this row instead of re-reading the file preference.
    public private(set) var activeRoutingItemID: UUID?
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
    /// Item UUID → effective routing, rebuilt once per catalog refresh
    /// (PlayerViewModel+SynthCatalog). cachedRouting(for:) is a pure
    /// dictionary read so list rows never scan every playlist or hash
    /// a file per row.
    var synthRoutingByItemID: [UUID: ItemRouting] = [:]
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
    private var loadRequest: UInt64 = 0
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
        updates: UpdateCoordinator? = nil,
        playbackSourceProbe: PlaybackSourceProbe? = nil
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
        self.playbackSourceProbe = playbackSourceProbe ?? .live(settings: settings)
        // Built-ins need no ROM: seed from what is already configured
        // (a resolved SoundFont stack, the bundled FM bank unless the
        // user bank still has to validate, the system instrument).
        // ROM-backed rows (MU-2000 / Roland / MT-32) stay unlisted
        // until their async verification lands.
        self.playbackSourceAvailability = PlaybackSourceAvailability(
            fluidSynth: !initialProfile.defaultStack.isEmpty,
            ymf262: settings.resolvedOplBankPath == nil,
            audioUnit: true,
            mu2000: false,
            rolandModels: [])
        self.playlistStore = playlistStore ?? PlaylistStore(health: persistenceHealth)
        // Same rule for the library index: a headless-engine (test) view
        // model must never file its temp files in the user's real library.json.
        self.library = library ?? LibraryStore(persists: engine == nil, health: persistenceHealth)
        if let engine {
            self.engine = engine
        } else {
            self.engine = MIDIPlayerEngine(
                soundFontProfile: initialProfile, startAudio: true,
                fluidOptions: settings.fluidSynthOptions
            )
        }
        self.recentFiles = settings.recentFilePaths.map { URL(fileURLWithPath: $0) }
        self.backendSelection = settings.backendSelection
        self.analyzer = SpectrumAnalyzer()
        self.mixerSettings = settings.mixerSettings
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
        self.playbackSourceRefreshTask = Task { [weak self] in
            await self?.refreshPlaybackSources()
        }
        self.exports.contextProvider = { [weak self] in
            guard let self else { return ExportCoordinator.Context() }
            return ExportCoordinator.Context(
                tempoScale: transport.tempoScale, transpose: transport.transpose,
                mutedSources: transport.mutedSources, soloedSources: transport.soloedSources,
                backendSelection: backendSelection, standardOverride: transport.standardOverride,
                currentSongURL: songMetadata?.url, songTitle: songTitle,
                currentItem: activeRoutingItemID.flatMap { id in
                    queueCoordinator.queue.queue.first { $0.id == id }
                },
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
            guard let self else { return false }
            return self.backendChanging || self.oplModeChanging || self.fluidOptionsChanging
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
        self.transport.refreshLiveSourceAction = { [weak self] in await self?.refreshLiveSource() }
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
        self.queueCoordinator.restoreSession()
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
        if mixerSettings != MixerSettings() { pushMixerSettings() }
        // Settings-page changes (ROM folders, SoundFont stack, FM bank)
        // persist through UserDefaults.standard; re-verify the catalog
        // in the background instead of ever scanning from a menu.
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestPlaybackSourceRefresh() }
        }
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
        _ = await playNowReportingError(url: url, sequence: sequence)
    }

    func playNowReportingError(url: URL, sequence: Int?) async -> EngineError? {
        // 零軌檔靜默略過：不入佇列、不載入；直接跳到目前曲目之後第一首
        // 可播曲（無下一首則維持播放中歌曲原狀），不提示任何錯誤。
        if await queueCoordinator.isZeroTrackFile(url) {
            if let next = await queueCoordinator.firstPlayableIndexAfterCurrentSkippingZeroTracks()
            {
                await queueCoordinator.playQueueItem(at: next)
            }
            return nil
        }
        // Keep the segment and failure local to this request, even while a probe awaits.
        var failure: EngineError?
        await queueCoordinator.enqueueAndPlay(url) { target in
            failure = await self.loadReportingError(url: target, sequence: sequence)
        }
        return failure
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
        _ = await loadReportingError(url: url, sequence: sequence)
    }

    func loadReportingError(url: URL, sequence: Int?, routingItemID: UUID? = nil) async -> EngineError? {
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
        // Per-row routing governs queue loads: resolve the latest copy
        // of the real loading row (by UUID) rather than the file, so two
        // rows of the same URL with different settings never mix. A row
        // with routing set wins outright (.automatic included — it does
        // not fall back to the remembered file value); a routing-nil row
        // (old data) resolves from the file preferences, source first.
        // Loads without a row resolve the same way from the file.
        // The standard rides in songStandard and the source in
        // playbackSource, so neither sticks to the next load; a source
        // that is no longer available prompts once, falls back to the
        // global selection and stays stored.
        let rowID = effectiveRoutingItemID(explicit: routingItemID, url: url)
        let routing = resolvedRouting(for: url, routingItemID: rowID)
        let rememberedStandard = routing.standard
        let rememberedSource = routing.source
        var options = LoadOptions()
        if let sequence { options.sequenceMode = .single(sequence) }
        options.backend = backendSelection
        options.playbackSource = rememberedSource
        options.standardOverride = transport.standardOverride
        options.songStandard = rememberedStandard
        options.transpose = Int8(transport.transpose)
        options.tempoScale = transport.tempoScale
        let rememberedLoop = songPreferences.loopMode(for: url) ?? .off
        options.loopMode = rememberedLoop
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
        let request = loadRequest
        activeRoutingItemID = rowID
        transport.songStandardOverride = rememberedStandard
        transport.songPlaybackSource = rememberedSource
        transport.songPlaybackSourceFellBack = false
        currentLoadSequence = sequence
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
            let summary = await engine.diagnosticsSummary()
            let metadata = await engine.currentSongMetadata()
            let lyrics = await engine.currentLyricsTimeline()
            let score = await engine.currentScoreSnapshot()
            let loops = await engine.currentLoopRanges()
            let soundFont = await engine.activeSoundFontReport()
            let rom = await engine.activeMT32ROMReport()
            let source = await engine.liveSourceName()
            let playbackReport = await engine.currentPlaybackSourceReport()
            guard request == loadRequest else { return .cancelled }
            telemetrySuppressed = false
            songMetadata = metadata
            // Measured after this song's metadata is installed so the 90%
            // completeness gate uses the new duration, not the previous one.
            await loudness.songDidLoad(
                url: url, enabled: settings.loudnessBalanceEnabled,
                duration: metadata?.durationSeconds ?? 0, engine: engine)
            recentFiles.removeAll { $0 == url }
            recentFiles.insert(url, at: 0)
            if recentFiles.count > 10 { recentFiles.removeLast() }
            settings.recentFilePaths = recentFiles.map(\.path)
            lyricTimeline = lyrics ?? LyricsTimeline()
            scoreSnapshot = score
            transport.loopMode = rememberedLoop
            transport.loopRanges = loops
            soundFontEditor.soundFontReport = soundFont
            activeROMReport = rom
            lcdSource = source
            songTitle = songMetadata?.title
            durationSeconds = songMetadata?.durationSeconds
            refreshEngineLine()
            noteLoadDiagnostics(summary)
            // The source passed above was re-validated by the engine
            // (exact model unavailable / GM2-incompatible falls back);
            // prompt once on fallback, keep the specified source
            // reported alongside the fell-back flag, and never clear
            // the stored setting.
            transport.songPlaybackSourceFellBack = playbackReport?.fellBack ?? false
            if playbackReport?.fellBack == true, let requested = playbackReport?.requested {
                noteInvalidPlaybackSource(requested, for: url)
            }
            noteBackendMismatch()
            loadSucceeded = true
            // Force: reloading a same-length song must move the card's
            // elapsed back to 0 even without a structural change.
            nowPlaying.sync(forceElapsedResync: true)
            // A routing change for this row that landed while this load
            // was in flight was skipped by the batch setter (songMetadata
            // is nil mid-load, so its reload guard saw no current song).
            // Re-resolve the latest routing of the active row before
            // finishing: if it moved since load start (standard or
            // source), reload in place with it instead of letting the
            // stale value win. A newer load superseding this one owns
            // the final check.
            if request == loadRequest,
                resolvedRouting(for: url, routingItemID: rowID) != routing {
                await reloadCurrentSongPreservingState(url: url)
            }
            return nil
        } catch {
            guard request == loadRequest else { return .cancelled }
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
            return error as? EngineError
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
            await refreshLiveSource()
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

    /// Per-song standard from the item's cached routing (nil = auto).
    /// Delegates to cachedRouting(for:) so every row of the same URL
    /// reports its own setting instead of a by-path file lookup.
    public func standardOverride(for item: PlaylistItem) -> MIDIStandard? {
        cachedRouting(for: item).standard
    }

    /// Per-song playback source from the item's cached routing
    /// (nil = follows the global/session selection). Mirrors standardOverride(for:).
    public func playbackSource(for item: PlaylistItem) -> String? {
        cachedRouting(for: item).source
    }

    /// The queue row that governs a load about to start, by UUID.
    /// Priority: the explicit caller id, then the row QueueCoordinator
    /// is handing to the loader right now (pendingRoutingItemID), then
    /// the active row when this is a URL-only reload of the currently
    /// loaded song. Each candidate is re-checked against the live
    /// queue, so a stale or list-side id never governs a load.
    private func effectiveRoutingItemID(explicit: UUID?, url: URL) -> UUID? {
        for candidate in [explicit, queueCoordinator.pendingRoutingItemID] {
            if let candidate,
                queueCoordinator.queue.queue.contains(where: { $0.id == candidate })
            {
                return candidate
            }
        }
        if let activeRoutingItemID,
            let item = queueCoordinator.queue.queue.first(where: { $0.id == activeRoutingItemID }),
            BookmarkResolver.resolve(item).url?.standardizedFileURL == url.standardizedFileURL
        {
            return activeRoutingItemID
        }
        return nil
    }

    /// Latest routing for a load: the live queue copy of the governing
    /// row resolved through ItemRouting.resolved (routing-nil rows fall
    /// back to the file preferences, source first). Without a row the
    /// same resolution runs on a routing-nil item for the file, which
    /// is exactly the old-data path. A specified source is passed to
    /// the engine verbatim: the engine re-validates availability at
    /// load and reports any fallback, which `load` turns into the
    /// one-time prompt while the specified source stays reported.
    /// Internal (not private) so the batch setter and the control
    /// layer resolve the latest routing exactly as a load would when
    /// deciding whether/how to apply a routing change live.
    func resolvedRouting(for url: URL, routingItemID: UUID?) -> ItemRouting {
        if let routingItemID,
            let item = queueCoordinator.queue.queue.first(where: { $0.id == routingItemID })
        {
            return ItemRouting.resolved(item, preferences: songPreferences)
        }
        let fileItem = PlaylistItem(
            title: url.deletingPathExtension().lastPathComponent,
            bookmark: Data(), fallbackPath: url.path)
        return ItemRouting.resolved(fileItem, preferences: songPreferences)
    }

    private func noteInvalidPlaybackSource(_ sourceID: String, for url: URL) {
        let key = "\(SynthTrackCatalog.normalizedPath(url.path))|\(sourceID)"
        guard warnedInvalidPlaybackSources.insert(key).inserted else { return }
        toasts.enqueue(L10n.tr("ui.77be3f5eca84", sourceID))
    }

    /// Reloads the current song in place after its remembered playback
    /// source changed (the batch setter's instant switch). Position,
    /// play state, tempo (incl. session-only), transpose, loop, mute/solo,
    /// the MIDI standard and the global backend selection all survive:
    /// the load re-resolves the active row's latest routing (pending
    /// tempo/standard saves flush first) and only that routing differs.
    func reloadCurrentSongPreservingState(url: URL) async {
        guard songMetadata?.url == url else { return }
        // Engine truth, not the stream mirror: play()/pause() transition
        // the engine synchronously, but the mirrored playbackState lags
        // behind its stream delivery, so a switch issued right after a
        // pause (or a fresh load's .ready) could capture the stale
        // state and resume/stop against the user's intent.
        let wasPlaying = await engine.currentState() == .playing
        guard songMetadata?.url == url else { return }
        let seconds = displaySeconds
        let tempo = transport.tempoScale
        let muted = transport.mutedSources
        let soloed = transport.soloedSources
        let sequence = currentLoadSequence
        let routingItemID = activeRoutingItemID
        let failure = await loadReportingError(url: url, sequence: sequence, routingItemID: routingItemID)
        guard failure == nil, songMetadata?.url == url else { return }
        // A session-only tempo differs from the remembered one the load
        // just restored; reapply it without persisting.
        if abs(transport.tempoScale - tempo) > 0.0005 {
            await transport.setTempo(tempo, persist: false)
        }
        for key in muted.sorted() {
            await transport.setMute(
                sourcePort: UInt8(key >> 8), sourceChannel: UInt8(key & 0xff), muted: true)
        }
        for key in soloed.sorted() {
            await transport.setSolo(
                sourcePort: UInt8(key >> 8), sourceChannel: UInt8(key & 0xff), soloed: true)
        }
        if seconds > 0 { await transport.seek(to: seconds) }
        if wasPlaying { await transport.play() }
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
        guard !backendChanging, !oplModeChanging, !fluidOptionsChanging else { return false }
        backendChanging = true
        defer { backendChanging = false }
        await pushOplControls()
        try await engine.setBackend(selection)
        scoreSnapshot = await engine.currentScoreSnapshot()
        await refreshLiveSource()
        soundFontEditor.soundFontReport = await engine.activeSoundFontReport()
        // An applied per-song source wins this song's engine rebuilds;
        // adopting the live (per-song) backend here would clobber the
        // global selection with a per-song choice.
        let perSongSourceApplied =
            transport.songPlaybackSource != nil && !transport.songPlaybackSourceFellBack
        if case .fixed = selection, !perSongSourceApplied, let live = await engine.liveBackendID() {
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
        guard !oplModeChanging, !backendChanging, !fluidOptionsChanging else {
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
        guard !oplModeChanging, !backendChanging, !fluidOptionsChanging else {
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

    public func setFluidProFXEnabled(_ enabled: Bool) async {
        var next = settings.fluidSynthOptions
        next.proFXEnabled = enabled
        do { try await applyFluidSynthOptions(next) } catch { report(error) }
    }

    public func setFluidGeneralUserMappingEnabled(_ enabled: Bool) async {
        var next = settings.fluidSynthOptions
        next.generalUserMappingEnabled = enabled
        do { try await applyFluidSynthOptions(next) } catch { report(error) }
    }

    /// 一般 / 高音質. Changing this rebuilds the live FluidSynth instance
    /// (the interpolator is fixed at note-on), exactly like the ProFX toggle.
    public func setFluidQuality(_ quality: FluidSynthQuality) async {
        var next = settings.fluidSynthOptions
        next.quality = quality
        do { try await applyFluidSynthOptions(next) } catch { report(error) }
    }

    func applyFluidSynthOptions(_ options: FluidSynthOptions) async throws {
        guard !fluidOptionsChanging, !oplModeChanging, !backendChanging else {
            throw ControlError.busy("FluidSynth settings are changing")
        }
        let previous = settings.fluidSynthOptions
        guard previous != options else { return }
        settings.fluidProFXEnabled = options.proFXEnabled
        settings.fluidGeneralUserMappingEnabled = options.generalUserMappingEnabled
        settings.fluidQuality = options.quality
        fluidOptionsChanging = true
        defer { fluidOptionsChanging = false }
        do {
            try await engine.applyFluidSynthOptions(options)
        } catch {
            guard settings.fluidSynthOptions == options else { return }
            settings.fluidProFXEnabled = previous.proFXEnabled
            settings.fluidGeneralUserMappingEnabled = previous.generalUserMappingEnabled
            settings.fluidQuality = previous.quality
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
                    if item.payload == .ended {
                        await self.loudness.finish(engine: self.engine)
                    }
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

    private func refreshLiveSource() async {
        let request = loadRequest
        let rom = await engine.activeMT32ROMReport()
        let source = await engine.liveSourceName()
        guard request == loadRequest, hasSong else { return }
        activeROMReport = rom
        lcdSource = source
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
        // Empty telemetry during rests, seeks or stop must preserve the last source.
        if let backend = primaryBackend(in: channels.keys) {
            backendName = backend.name
            activeBackendID = backend.id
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

    private func noteLoadDiagnostics(_ summary: DiagnosticsSummary) {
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
        loadRequest &+= 1
        transport.songStandardOverride = nil
        transport.songPlaybackSource = nil
        transport.songPlaybackSourceFellBack = false
        currentLoadSequence = nil
        activeRoutingItemID = nil
        songMetadata = nil
        lyricTimeline = LyricsTimeline()
        scoreSnapshot = nil
        transport.loopMode = .off
        transport.loopRanges = []
        silentChannels = [:]
        staffKeys = []
        songTitle = nil
        durationSeconds = nil
        engineLine = nil
        backendName = nil
        lcdSource = nil
        lcdText = nil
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
