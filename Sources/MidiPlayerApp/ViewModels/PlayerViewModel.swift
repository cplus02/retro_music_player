// SPDX-License-Identifier: GPL-3.0-or-later
// U04: single source of truth — consumes MIDIPlayerEngine API + all six
// AsyncStreams. No optimistic updates (mirrors change only after engine
// calls succeed); never subscribes to spectrum frames (U05 owns that path).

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

/// Fixed vocab (p.13): FluidSynth / OPL3 / MT-32 / AU (/ CoreMIDI).
/// The names themselves live in `BackendDescriptor` (MidiEngineKit).
public func displayName(for backend: BackendID) -> String {
    backend.descriptor.displayName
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
    if name.isEmpty { return "未命名" }
    let illegal = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters)
    name = name.components(separatedBy: illegal).joined(separator: "_")
    name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    while name.hasSuffix(".") { name.removeLast() }
    if name.isEmpty { return "未命名" }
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
    public let engine: MIDIPlayerEngine
    public let settings: SettingsStore
    public let toasts = ToastCenter()
    /// Shared persistence-failure record for the stores this VM owns;
    /// failures surface as toasts (see `PersistenceHealth`).
    public let persistenceHealth = PersistenceHealth()
    public let analyzer: SpectrumAnalyzer
    public let romLibrary: MT32ROMLibrary
    public let demoDirectory: URL
    private var romSetupTask: Task<Void, Never>?
    public var soundFontDefault: [SoundFontEntry]
    public var soundFontOverrides: [String: [SoundFontEntry]]
    public private(set) var soundFontApplying = false
    public private(set) var backendChanging = false
    public private(set) var soundFontReport: ActiveSoundFontReport?
    private var soundFontCommitted: [SoundFontEntry]
    private var soundFontOverridesCommitted: [String: [SoundFontEntry]]
    private var soundFontRevision = 0
    private var soundFontTask: Task<Void, Never>?

    // MARK: Overlays (migrated from U02 ShellState)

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

    public var playbackState: MIDIPlayerState = .idle
    /// False while the main window cannot be seen (closed, minimized, fully
    /// covered, app hidden): its per-frame views pause.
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
    /// P2-06c: 「音色與音場」 state shown by the Inspector (persisted write-through
    /// by `updateSoundStage`; engine gets the latest value, debounced).
    public internal(set) var soundStage = SoundStageSettings()
    /// One line after the in-house OPL3 engine falls back to libADLMIDI.
    public var fmFallbackNotice: String?
    var soundStageTask: Task<Void, Never>?
    public var channels: [DestinationKey: ChannelTelemetrySnapshot] = [:]
    public var channelOrder: [DestinationKey] = []
    public var currentLyric: LyricLine?
    public var lyricTimeline = LyricsTimeline()
    public var diagnostics: [Diagnostic] = []
    public var fileWarningCount = 0
    public var tempoScale = 1.0
    public var transpose = 0
    public var loopMode: LoopMode = .off
    /// Loop band fractions (nil until U06 wires score loop ranges).
    public var loopRange: ClosedRange<Double>?
    public private(set) var loopRanges: [LoopRange] = []
    public var backendSelection: BackendSelection = .automatic
    /// 上次已提醒的「音源＋格式」組合（見 `noteBackendMismatch`）；切換音源時清除。
    var lastBackendHintKey: String?
    public var standardOverride: MIDIStandard?
    /// This song's own standard from song_prefs.sqlite (nil = follow the
    /// global lock / detection). Replaced on every load.
    public private(set) var songStandardOverride: MIDIStandard?
    /// What the song actually interprets with: single song > global lock.
    public var effectiveStandardOverride: MIDIStandard? {
        songStandardOverride ?? standardOverride
    }
    /// The detector's answer for the current song (most specific).
    public var detectedStandard: MIDIStandard? {
        if songMetadata?.container == .play5 { return nil }
        let rank = MIDIStandard.priorityOrder
        guard let standards = songMetadata?.standards else { return nil }
        return rank.first { standards.contains($0) }
    }
    /// Normalised path → per-song standard, refreshed with the catalog.
    public internal(set) var standardOverrideByPath: [String: MIDIStandard] = [:]
    public private(set) var activeROMReport: MT32ROMActiveReport = .notInUse
    public var romMigrationWarning: String?
    public var queueIndex: Int?
    public var queueCount: Int?
    public private(set) var recentFiles: [URL] = []
    public private(set) var exportProgress: Double?
    public private(set) var exportBatchStatus: String?
    /// Short name of the format being exported ("FLAC"…); nil when idle.
    public private(set) var exportFormatLabel: String?
    private var exportTask: Task<Void, Never>?
    private var exportID: UUID?
    // MARK: - Playlist queue (U09–U10)

    public let playlistStore: PlaylistStore
    /// E29 song index (paths + bookmarks only; files are never copied).
    public let library: LibraryStore
    /// 合成器種類 catalog: every song of the saved playlists + the queue,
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
    public let queue = PlaybackQueueCoordinator()
    /// Pending list awaiting save/discard/cancel confirmation.
    public var pendingListDoc: PlaylistDocument?
    /// 播放此清單 awaiting 「清空待播清單」confirmation (queue was not empty).
    public var pendingPlayDoc: PlaylistDocument?
    /// Pending Finder-open URLs awaiting dirty-queue confirmation (U12 D8).
    public var pendingSystemOpenURLs: [URL]?
    /// Last deleted saved list (restored by the toast's 復原 action).
    public private(set) var recentlyDeletedList: PlaylistDocument?
    /// Last deleted queue item (10s undo toast window).
    var queueUndoDeadline: Date?
    /// Source used when ⌘S has no origin (created on demand).
    public var queueIndexMirrorNote = ""
    /// Source keys (port << 8 | channel) muted/soloed this song.
    public var mutedSources = Set<UInt16>()
    public var soloedSources = Set<UInt16>()

    public var hasSong: Bool { songMetadata != nil }
    public var canStep: Bool { queueCount != nil }
    public var isStandardLocked: Bool { standardOverride != nil }
    public var isPlaying: Bool { playbackState == .playing }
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
        guard isPlaying else { return position.songSeconds }
        return interpolatedSeconds(
            base: pollBaseSeconds, baseDate: pollBaseDate, now: date, tempoScale: tempoScale,
            duration: durationSeconds)
    }
    // Written on the main actor (init/start/stop), read once in deinit.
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
    @ObservationIgnored private var pendingTelemetry: [[ChannelTelemetrySnapshot]] = []
    @ObservationIgnored private var displayClockRunning = false
    @ObservationIgnored nonisolated(unsafe) private var displayClockObserver: UUID?
    @ObservationIgnored private var pollBaseSeconds = 0.0
    @ObservationIgnored private var pollBaseDate = Date()
    /// Drops in-flight telemetry after stop/seek/ended/load: sweeps only run
    /// while playing, so anything arriving later is stale and must not
    /// resurrect cleared voices. Released on the next `.playing`.
    private var telemetrySuppressed = false
    /// Per-song remembered settings (tempo today).
    let songPreferences: SongPreferencesStore
    /// Debounced tempo write: the value and the song it belongs to are
    /// captured when scheduled, so a quick song change cannot misfile it.
    private var pendingTempoSave: (url: URL, value: Double, task: Task<Void, Never>)?
    /// Same debounce for the per-song standard (value nil = clear).
    private var pendingStandardSave: (url: URL, value: MIDIStandard?, task: Task<Void, Never>)?
    // Latest requested (not yet engine-confirmed) stepper values, so
    // rapid taps accumulate instead of re-reading the stale confirmed one.
    private var requestedTempo: Double?
    private var requestedTranspose: Int?
    private var masterGainTask: Task<Void, Never>?
    static let tempoSaveDebounce: Duration = .milliseconds(250)
    private var lcdTintOverride: DesignTokens.LCDTint?

    /// - Parameter engine: nil creates a live engine (startAudio: true).
    ///   Tests inject a headless engine instead.
    public init(
        engine: MIDIPlayerEngine? = nil, settings: SettingsStore? = nil,
        playlistStore: PlaylistStore? = nil, romLibrary: MT32ROMLibrary? = nil,
        demoDirectory: URL? = nil, library: LibraryStore? = nil,
        songPreferences: SongPreferencesStore? = nil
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
            toasts.enqueue("歌曲設定無法儲存，僅本次啟動有效")
        }
        self.romLibrary = romLibrary ?? MT32ROMLibrary()
        self.demoDirectory =
            demoDirectory
            ?? AppPaths.applicationSupportDirectory
            .appendingPathComponent("MIDIPlayer/Demos", isDirectory: true)
        let initialProfile = settings.soundFontProfile()
        let initialFonts = settings.soundFontEntries
        let initialOverrides = settings.perStandardEntries
        self.soundFontDefault = initialFonts
        self.soundFontOverrides = initialOverrides
        self.soundFontCommitted = initialFonts
        self.soundFontOverridesCommitted = initialOverrides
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
        self.standardOverride = MIDIStandard(rawValue: settings.standardRaw)
        self.analyzer = SpectrumAnalyzer()
        self.soundStage = settings.soundStage
        self.romSetupTask = Task { [weak self] in
            await self?.prepareROMLibrary()
        }
        if let session = self.playlistStore.loadSession(), !session.items.isEmpty {
            let sourceName = session.sourceListID.flatMap {
                self.playlistStore.loadDocument(id: $0)?.name
            }
            self.queue.restore(session: session, sourceListName: sourceName)
            syncQueueState()
        }
        // Songs of older saved lists / the restored queue that the index has
        // never scanned get their synth category in the background.
        syncPlaylistStandardsToInspector()
        startStreams()
        // The 250 ms debounce must not lose the last speed change on quit.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushPendingTempoSave()
                self?.flushPendingStandardSave()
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
            MainActor.assumeIsolated { self?.refreshMissingCaches() }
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
        appendToQueue(urls: midis)
        toasts.enqueue(DesignTokens.Copy.addedToQueue(midis.count))
    }

    /// Shared ⌘O / file-sheet behavior: one .m3u8 imports as a list; one
    /// MIDI file plays now; several files or folders join the queue and the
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
            appendToQueue(urls: midis)
            toasts.enqueue(DesignTokens.Copy.addedToQueue(midis.count))
            if let first = queue.currentItem, !hasSong { await loadQueueItem(first) }
        }
    }

    /// Plays one file immediately (main-panel drop, recent file ▶). An empty
    /// queue adopts it as a one-song queue; otherwise the queue is untouched.
    public func playNow(url: URL) async {
        library.add(urls: [url])
        let item = playlistStore.makeItem(for: url)
        if queue.queue.isEmpty {
            queue.loadSingle(item)
            syncQueueState()
            await load(url: url)
            if hasSong { await play() }
        } else {
            // Keep queue and player in sync: the song joins right after the
            // current one (queue shows ●) and plays from there.
            queue.appendItems([item])
            queue.moveToPlayNext(from: queue.queue.count - 1)
            guard let idx = queue.queue.firstIndex(where: { $0.id == item.id }) else { return }
            await playQueueItem(at: idx)
        }
    }

    /// Imports an .m3u8/.m3u as a new saved list and loads it as the queue.
    /// A dirty queue asks 儲存／不儲存／取消 first (same gate as the library).
    public func importPlaylist(from url: URL) async {
        let (doc, missing) = playlistStore.importM3U(from: url)
        toasts.enqueue(DesignTokens.Copy.importedList(doc.items.count, missing: missing))
        openList(doc)
        guard pendingListDoc == nil else { return }
        if let first = queue.currentItem { await loadQueueItem(first) }
    }

    public func load(url: URL) async {
        await romSetupTask?.value
        await pushOplControls()
        // A tempo change still waiting for its debounce belongs to the song
        // we are leaving: write it now, before the tempo is replaced.
        flushPendingTempoSave()
        flushPendingStandardSave()
        // Remembered tempo for this song, else 1.0× (a new song never
        // inherits the previous song's speed).
        tempoScale =
            songPreferences.tempoScale(for: url)
            .map { min(max($0, DesignTokens.tempoMin), DesignTokens.tempoMax) } ?? 1.0
        // Per-song standard, else the global lock, else detection. The song
        // value rides in `songStandard`, so it does not stick to the next load.
        let rememberedStandard = songPreferences.standardOverride(for: url)
        var options = LoadOptions()
        options.backend = backendSelection
        options.standardOverride = standardOverride
        options.songStandard = rememberedStandard
        options.transpose = Int8(transpose)
        options.tempoScale = tempoScale
        options.loopMode = loopMode
        options.trimLeadingSilence = settings.trimLeadingSilence
        options.forcedEncoding = forcedTextEncoding
        resetSongState()
        songStandardOverride = rememberedStandard
        do {
            try await engine.load(url: url, options: options)
            if settings.masterGainDB != 0 {
                do { try await engine.setMasterGainDB(Float(settings.masterGainDB)) } catch {
                    report(error)
                }
            }
            // The load awaited seconds; any previous song's in-flight
            // telemetry landed during it (stream latency is ~ms). Release so
            // this song's pre-play backend polls flow (subtitle completeness).
            telemetrySuppressed = false
            songMetadata = await engine.currentSongMetadata()
            recentFiles.removeAll { $0 == url }
            recentFiles.insert(url, at: 0)
            if recentFiles.count > 10 { recentFiles.removeLast() }
            settings.recentFilePaths = recentFiles.map(\.path)
            lyricTimeline = await engine.currentLyricsTimeline() ?? LyricsTimeline()
            scoreSnapshot = await engine.currentScoreSnapshot()
            loopRanges = await engine.currentLoopRanges()
            soundFontReport = await engine.activeSoundFontReport()
            activeROMReport = await engine.activeMT32ROMReport()
            songTitle = songMetadata?.title
            durationSeconds = songMetadata?.durationSeconds
            refreshEngineLine()
            await noteFMFallback()
            noteBackendMismatch()
        } catch {
            report(error)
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
                    romMigrationWarning = "原 MT-32 ROM 路徑不存在，請重新匯入"
                }
                settings.mt32ROMDirectory = nil
            }
            await romLibrary.refresh()
            await engine.setMT32ROM(
                directory: romLibrary.directory, machineID: settings.mt32MachineID)
        } catch {
            toasts.enqueue("MT-32 ROM 資料庫準備失敗：\(error.localizedDescription)")
        }
    }

    public func selectMT32Machine(_ machineID: String?) async {
        await romSetupTask?.value
        settings.mt32MachineID = machineID
        await engine.setMT32ROM(directory: romLibrary.directory, machineID: machineID)
        if case .active = await engine.activeMT32ROMReport() {
            toasts.enqueue("已選擇 MT-32 機型", action: .applyMT32)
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

    public func applyMT32Selection() async {
        guard !backendChanging else { return }
        await waitForSoundFontEdits()
        guard !backendChanging else { return }
        backendChanging = true
        defer { backendChanging = false }
        do {
            let result = try await engine.applyMT32ROMSelection()
            activeROMReport = await engine.activeMT32ROMReport()
            toasts.enqueue(result == .cancelledBySongChange ? "曲目已變更，請重新套用" : "MT-32 設定已套用")
        } catch { report(error) }
    }

    public func exportWAV(
        to output: URL, format: WAVFormat, rounds: Int, fade: Double, limit: Double?
    ) {
        guard let url = songMetadata?.url else { return }
        let target = ExportTarget(title: songTitle ?? "MIDI", url: url)
        exportWAV(
            targets: [target], to: output, format: format, rounds: rounds,
            fade: fade, limit: limit, applyCurrentPerformance: true)
    }

    /// WAV-only entry point kept for existing callers; same as
    /// `exportMedia(... mediaFormat: .wav ...)`.
    public func exportWAV(
        targets: [ExportTarget], to destination: URL, format: WAVFormat,
        rounds: Int, fade: Double, limit: Double?, applyCurrentPerformance: Bool = false
    ) {
        exportMedia(
            targets: targets, to: destination, mediaFormat: .wav,
            quality: ExportQuality(bitDepth: ExportBitDepth(wav: format)),
            rounds: rounds, fade: fade, limit: limit,
            applyCurrentPerformance: applyCurrentPerformance)
    }

    /// Exports one or more resolved targets in any `ExportMediaFormat`.
    /// Single target writes straight to `destination` (file); multiple
    /// targets treat it as a folder and render each song in turn (never in
    /// parallel). File names are sanitized and auto-numbered (` (2)`,
    /// ` (3)`) so nothing is silently overwritten. Progress is
    /// `(completed + currentSong) / total` with a per-song status line;
    /// `cancelExport()` stops between or inside songs. Non-WAV formats
    /// render a temporary 24-bit WAV first (0–75 %) and transcode it
    /// (75–100 %); the temporary files are always removed.
    public func exportMedia(
        targets: [ExportTarget], to destination: URL, mediaFormat: ExportMediaFormat,
        quality: ExportQuality, rounds: Int, fade: Double, limit: Double?,
        applyCurrentPerformance: Bool = false,
        videoSettings: VideoExportSettings = VideoExportSettings()
    ) {
        guard exportTask == nil, !targets.isEmpty else { return }
        // A just-made per-song standard change must ride in the export.
        flushPendingStandardSave()
        let total = targets.count
        let isBatch = total > 1
        let quality = quality.normalized(for: mediaFormat)
        exportProgress = 0
        exportFormatLabel = mediaFormat.shortName
        exportBatchStatus = isBatch ? "1 / \(total) · \(targets[0].title)" : nil
        let id = UUID()
        exportID = id
        let liveTempo = tempoScale
        let liveTranspose = Int8(transpose)
        let liveMuted = mutedSources
        let liveSoloed = soloedSources
        let backend = backendSelection
        let standard = standardOverride
        let trim = settings.trimLeadingSilence
        let encoding = forcedTextEncoding
        let renderFormat: WAVFormat =
            mediaFormat.needsTranscode ? .pcm24 : quality.bitDepth.wavFormat
        let renderShare = mediaFormat.isVideo ? 0.40 : (mediaFormat.needsTranscode ? 0.75 : 1.0)
        // MP4 cards show each song's own standard / sound source, resolved
        // here on the main actor (the export task itself runs off it).
        let videoInfos: [UUID: VideoSongInfo] =
            mediaFormat.isVideo
            ? Dictionary(uniqueKeysWithValues: targets.map { ($0.id, videoSongInfo(for: $0)) })
            : [:]

        /// Renders one song into `dest` in the chosen format. `report` takes
        /// that song's own 0...1 progress.
        func renderOne(
            _ target: ExportTarget, to dest: URL, overwrite: Bool,
            report: @escaping @Sendable (Double) -> Void
        ) async throws {
            var loadOptions = LoadOptions()
            loadOptions.backend = backend
            loadOptions.standardOverride = standard
            // P3: each exported song uses its own playlist standard when set.
            loadOptions.songStandard = songPreferences.standardOverride(for: target.url)
            loadOptions.trimLeadingSilence = trim
            loadOptions.forcedEncoding = encoding
            if applyCurrentPerformance {
                loadOptions.transpose = liveTranspose
                loadOptions.tempoScale = liveTempo
            }
            func options(_ overwrite: Bool, _ share: Double) -> ExportOptions {
                ExportOptions(
                    format: renderFormat, maxOutputSeconds: limit,
                    loopMode: .count(max(1, rounds), fadeOutSeconds: max(0, fade)),
                    overwrite: overwrite,
                    tempoScale: applyCurrentPerformance ? liveTempo : 1.0,
                    transpose: applyCurrentPerformance ? liveTranspose : 0,
                    mutedSources: applyCurrentPerformance ? liveMuted : [],
                    soloedSources: applyCurrentPerformance ? liveSoloed : [],
                    progress: { report($0 * share) })
            }
            guard mediaFormat.needsTranscode else {
                try await engine.renderOffline(
                    url: target.url, loadOptions: loadOptions,
                    to: dest, exportOptions: options(overwrite, 1.0))
                return
            }
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("midiplayer-export-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let tempWAV = tempDir.appendingPathComponent("render.wav")
            try await engine.renderOffline(
                url: target.url, loadOptions: loadOptions,
                to: tempWAV, exportOptions: options(true, renderShare))
            try Task.checkCancellation()
            report(renderShare)
            if mediaFormat.isVideo {
                let settings = videoSettings
                let info = videoInfos[target.id] ?? VideoSongInfo(title: target.title)
                let videoWork = Task.detached(priority: .userInitiated) {
                    try MP4VideoExporter.export(
                        wav: tempWAV, to: dest, settings: settings, info: info,
                        overwrite: overwrite,
                        progress: { report(renderShare + $0 * (1 - renderShare)) })
                }
                try await withTaskCancellationHandler {
                    try await videoWork.value
                } onCancel: {
                    videoWork.cancel()
                }
                return
            }
            let work = Task.detached(priority: .userInitiated) {
                try AudioFileTranscoder.transcode(
                    source: tempWAV, to: dest, format: mediaFormat, quality: quality,
                    overwrite: overwrite,
                    progress: { report(renderShare + $0 * (1 - renderShare)) })
            }
            try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
        }

        exportTask = Task { [weak self] in
            guard let self else { return }
            if !isBatch, let target = targets.first {
                do {
                    try await renderOne(target, to: destination, overwrite: true) {
                        [weak self] progress in
                        Task { @MainActor in
                            guard let self, self.exportID == id else { return }
                            self.exportProgress = progress
                        }
                    }
                    toasts.enqueue("\(mediaFormat.shortName) 匯出完成")
                } catch is CancellationError {
                    toasts.enqueue("已取消匯出")
                } catch { report(error) }
            } else {
                var completed = 0
                var failed = 0
                var taken = Set<String>()
                var stopped = false
                for (index, target) in targets.enumerated() {
                    if Task.isCancelled {
                        stopped = true
                        break
                    }
                    exportBatchStatus = "\(index + 1) / \(total) · \(target.title)"
                    let base = sanitizedExportBaseName(target.title)
                    let dest = Self.uniqueBatchURL(
                        in: destination, base: base, fileExtension: mediaFormat.fileExtension,
                        taken: &taken)
                    let fileIndex = index
                    do {
                        try await renderOne(target, to: dest, overwrite: false) {
                            [weak self] progress in
                            Task { @MainActor in
                                guard let self, self.exportID == id else { return }
                                self.exportProgress = (Double(fileIndex) + progress) / Double(total)
                            }
                        }
                        completed += 1
                        taken.insert(dest.lastPathComponent.lowercased())
                        exportProgress = Double(completed) / Double(total)
                    } catch is CancellationError {
                        stopped = true
                        break
                    } catch {
                        failed += 1
                        report(error)
                    }
                }
                if stopped || Task.isCancelled {
                    toasts.enqueue("已取消匯出")
                } else if failed > 0 {
                    toasts.enqueue("批次匯出完成（\(completed) 首，\(failed) 首失敗）")
                } else {
                    toasts.enqueue("批次匯出完成（\(completed) 首）")
                }
            }
            exportProgress = nil
            exportBatchStatus = nil
            exportFormatLabel = nil
            exportID = nil
            exportTask = nil
        }
    }

    /// Picks a non-colliding `base.<ext>` inside `directory` (existing files
    /// and earlier batch siblings both reserve names; appends ` (2)`…).
    nonisolated static func uniqueBatchURL(
        in directory: URL, base: String, fileExtension: String = "wav",
        taken: inout Set<String>
    ) -> URL {
        func candidate(_ n: Int) -> URL {
            let name = n == 1 ? "\(base).\(fileExtension)" : "\(base) (\(n)).\(fileExtension)"
            return directory.appendingPathComponent(name)
        }
        var n = 1
        while true {
            let url = candidate(n)
            let key = url.lastPathComponent.lowercased()
            if !taken.contains(key) && !FileManager.default.fileExists(atPath: url.path) {
                return url
            }
            n += 1
        }
    }

    public func cancelExport() { exportTask?.cancel() }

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
    public func importSoundFonts(_ urls: [URL], target: String) async {
        do {
            for url in urls {
                guard SoundFontFile.extensions.contains(url.pathExtension.lowercased()) else {
                    throw EngineError.fileReadFailed("不支援的音色庫格式")
                }
                _ = try await MIDIPlayerEngine.inspectSoundFont(at: url)
            }
            var defaults = soundFontDefault
            var overrides = soundFontOverrides
            var list = target == "default" ? defaults : overrides[target] ?? defaults
            for url in urls {
                let canonical = url.resolvingSymlinksInPath().standardizedFileURL
                if list.contains(where: { item in
                    var copy = item
                    let resolved =
                        settings.resolveSoundFont(&copy) ?? URL(fileURLWithPath: item.fallbackPath)
                    return resolved.resolvingSymlinksInPath().standardizedFileURL == canonical
                }) {
                    toasts.enqueue("音色庫已存在：\(url.lastPathComponent)")
                } else {
                    list.append(SoundFontEntry(url: url, isEnabled: false))
                }
            }
            if target == "default" { defaults = list } else { overrides[target] = list }
            editSoundFonts(defaultStack: defaults, overrides: overrides)
        } catch { toasts.enqueue("音色庫無效：\(error.localizedDescription)") }
    }

    public func editSoundFonts(
        defaultStack: [SoundFontEntry], overrides: [String: [SoundFontEntry]]
    ) {
        soundFontDefault = defaultStack
        soundFontOverrides = overrides.filter { !$0.value.isEmpty }
        settings.soundFontEntries = soundFontDefault
        settings.perStandardEntries = soundFontOverrides
        soundFontRevision += 1
        let revision = soundFontRevision
        soundFontTask?.cancel()
        soundFontTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(300))
                guard let self, revision == soundFontRevision else { return }
                while backendChanging {
                    try await Task.sleep(for: .milliseconds(20))
                    guard revision == soundFontRevision else { return }
                }
                soundFontApplying = true
                var result = try await engine.setSoundFontProfile(settings.soundFontProfile())
                if result == .cancelledBySongChange, revision == soundFontRevision {
                    result = try await engine.setSoundFontProfile(settings.soundFontProfile())
                }
                guard revision == soundFontRevision else { return }
                guard result != .cancelledBySongChange else { throw EngineError.cancelled }
                soundFontCommitted = settings.soundFontEntries
                soundFontOverridesCommitted = settings.perStandardEntries
                soundFontDefault = soundFontCommitted
                soundFontOverrides = soundFontOverridesCommitted
                soundFontReport = await engine.activeSoundFontReport()
                soundFontApplying = false
                toasts.enqueue("音色庫設定已更新")
            } catch {
                guard let self, revision == soundFontRevision else { return }
                soundFontDefault = soundFontCommitted
                soundFontOverrides = soundFontOverridesCommitted
                settings.soundFontEntries = soundFontCommitted
                settings.perStandardEntries = soundFontOverridesCommitted
                soundFontApplying = false
                if !(error is CancellationError) {
                    toasts.enqueue("音色庫套用失敗：\(error.localizedDescription)")
                }
            }
        }
    }

    public func play() async {
        // Queue/engine sync (清空後加歌仍播舊歌)：沒有載入歌曲但佇列有歌時，
        // 先載入佇列目前曲目再播，避免殘留舊引擎狀態或空播。
        if !hasSong, let item = queue.currentItem {
            await loadQueueItem(item)
            guard hasSong else { return }
        }
        do {
            try await engine.play()
        } catch {
            report(error)
        }
    }

    public func togglePlay() async {
        if playbackState == .playing {
            await pause()
        } else {
            await play()
        }
    }

    public func pause() async {
        do {
            try await engine.pause()
        } catch {
            report(error)
        }
    }

    public func stop() async {
        do {
            try await engine.stop()
            // Engine truth, not a guess: stop releases all voices, and no
            // telemetry sweep can report it (sweeps only run while playing).
            clearVoices()
        } catch {
            report(error)
        }
    }

    public func seek(to seconds: Double) async {
        do {
            try await engine.seek(to: seconds)
            analyzer.clearTransient()
            clearVoices()  // new cursor, new voices; stale ones must not linger
            // Seeking while playing never re-enters `.playing`, so nothing
            // would lift the suppression: without this every sweep stays
            // dropped and the score lamps stay dark until the next pause/play.
            if isPlaying { telemetrySuppressed = false }
        } catch {
            report(error)
        }
    }

    public func seek(fraction: Double) async {
        guard let duration = durationSeconds, duration > 0 else { return }
        await seek(to: min(max(fraction, 0), 1) * duration)
    }

    public func seekBy(seconds: Double) async {
        await seek(to: displaySeconds + seconds)
    }

    public func setTempo(_ value: Double) async {
        let clamped = min(max(value, DesignTokens.tempoMin), DesignTokens.tempoMax)
        requestedTempo = clamped
        let songURL = songMetadata?.url
        do {
            try await engine.setTempoScale(clamped)
            tempoScale = clamped
            // Only remember it if the song did not change while we awaited.
            if let songURL, songMetadata?.url == songURL {
                scheduleTempoSave(clamped, for: songURL)
            }
        } catch {
            requestedTempo = tempoScale
            report(error)
        }
    }

    /// Back to 1.0× and forget the remembered speed of the current song.
    public func resetTempoToDefault() async {
        await setTempo(1.0)
    }

    /// True while the current song plays at a non-default (remembered) speed.
    public var tempoIsCustom: Bool {
        abs(tempoScale - 1.0) >= SongPreferencesStore.defaultTempoTolerance
    }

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
        let songURL = songMetadata?.url
        do {
            try await engine.setSongStandard(standard)
            songStandardOverride = standard
            if let songURL, songMetadata?.url == songURL {
                scheduleStandardSave(standard, for: songURL)
            }
            refreshEngineLine()
            refreshSynthCatalog()
            toasts.enqueue(
                standard.map { "此曲已指定 \(displayName(for: $0))" } ?? "此曲已恢復自動偵測"
            )
        } catch {
            report(error)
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
            case .library: label = "曲庫資料"
            case .playlists: label = "播放清單"
            case .songPreferences: label = "歌曲設定"
            }
            toasts.enqueue("\(label)儲存失敗：\(message)")
        }
    }

    /// Per-song standard resolved from the cached fingerprints (nil = auto).
    public func standardOverride(for item: PlaylistItem) -> MIDIStandard? {
        standardOverrideByPath[SynthTrackCatalog.key(for: item)]
    }

    public func setTranspose(_ value: Int) async {
        let clamped = min(max(value, DesignTokens.transposeMin), DesignTokens.transposeMax)
        requestedTranspose = clamped
        do {
            try await engine.setTranspose(Int8(clamped))
            transpose = clamped
        } catch {
            requestedTranspose = transpose
            report(error)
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
    public func scheduleMasterGain(_ db: Double) {
        masterGainTask?.cancel()
        masterGainTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            await self?.setMasterGain(db)
        }
    }

    public func toggleLoop() async {
        let next: LoopMode = loopMode == .off ? .infinite : .off
        do {
            try await engine.setLoopMode(next)
            loopMode = next
        } catch {
            report(error)
        }
    }

    public func setMute(sourcePort: UInt8, sourceChannel: UInt8, muted: Bool) async {
        do {
            try await engine.setMute(
                sourcePort: sourcePort, sourceChannel: sourceChannel, muted: muted
            )
            let key = UInt16(sourcePort) << 8 | UInt16(sourceChannel)
            if muted {
                mutedSources.insert(key)
            } else {
                mutedSources.remove(key)
            }
        } catch {
            report(error)
        }
    }

    public func setSolo(sourcePort: UInt8, sourceChannel: UInt8, soloed: Bool) async {
        do {
            try await engine.setSolo(
                sourcePort: sourcePort, sourceChannel: sourceChannel, soloed: soloed
            )
            let key = UInt16(sourcePort) << 8 | UInt16(sourceChannel)
            if soloed {
                soloedSources.insert(key)
            } else {
                soloedSources.remove(key)
            }
        } catch {
            report(error)
        }
    }

    public func setBackend(_ selection: BackendSelection) async {
        await romSetupTask?.value
        guard !backendChanging else { return }
        await waitForSoundFontEdits()
        guard !backendChanging else { return }
        backendChanging = true
        defer { backendChanging = false }
        do {
            await pushOplControls()
            try await engine.setBackend(selection)
            scoreSnapshot = await engine.currentScoreSnapshot()
            activeROMReport = await engine.activeMT32ROMReport()
            soundFontReport = await engine.activeSoundFontReport()
            if case .fixed = selection, let live = await engine.liveBackendID() {
                backendSelection = .fixed(live)
            } else {
                backendSelection = selection
            }
            settings.backendSelection = backendSelection
            refreshEngineLine()
            await noteFMFallback(fallbackToast: "後端已切換")
            lastBackendHintKey = nil
            if hasSong { noteBackendMismatch() }
        } catch {
            report(error)
        }
    }

    public func setFMEngine(_ choice: FMEngineChoice) async {
        settings.fmEngine = choice
        guard case .fixed(let id) = backendSelection, id.descriptor.isFMEngine else {
            await pushOplControls()
            return
        }
        let target: BackendID = choice == .opl3 ? .opl3 : .adlmidi
        guard id != target else { return }
        await setBackend(.fixed(target))
    }

    public func setOplSmart(_ value: Double) async {
        settings.oplSmartClarity = value
        do { try await engine.setOplSmartClarity(Float(value)) } catch { report(error) }
    }

    public func setOplHonkyTrim(_ enabled: Bool) async {
        settings.oplHonkyTrim = enabled
        do { try await engine.setOplHonkyTrim(enabled) } catch { report(error) }
    }

    public func setOplModTremoloTrim(_ enabled: Bool) async {
        settings.oplModTremoloTrim = enabled
        do { try await engine.setOplModTremoloTrim(enabled) } catch { report(error) }
    }

    private func pushOplControls() async {
        await engine.setOplControls(
            smart: Float(settings.oplSmartClarity),
            honky: settings.oplHonkyTrim,
            modTremolo: settings.oplModTremoloTrim
        )
    }

    /// Shows the fallback line once. `fallbackToast` is used when nothing failed.
    private func noteFMFallback(fallbackToast: String? = nil) async {
        let notice = await engine.fmFallbackNotice()
        if let notice {
            let changed = fmFallbackNotice != notice
            fmFallbackNotice = notice
            settings.fmEngine = .adlmidi
            if case .fixed(.opl3) = backendSelection {
                backendSelection = .fixed(.adlmidi)
                settings.backendSelection = .fixed(.adlmidi)
            }
            if changed { toasts.enqueue(notice) }
        } else if case .fixed(.opl3) = backendSelection {
            fmFallbackNotice = nil
            if let fallbackToast { toasts.enqueue(fallbackToast) }
        } else if let fallbackToast {
            toasts.enqueue(fallbackToast)
        }
    }

    private func waitForSoundFontEdits() async {
        while let task = soundFontTask {
            let revision = soundFontRevision
            await task.value
            if revision == soundFontRevision { return }
        }
    }

    public func setStandardOverride(_ standard: MIDIStandard?) async {
        do {
            try await engine.setStandardOverride(standard)
            standardOverride = standard
            settings.standardRaw = standard?.rawValue ?? "auto"
            refreshEngineLine()
            toasts.enqueue(standard.map { "已鎖定 \(displayName(for: $0))" } ?? "已切換至自動偵測")
        } catch {
            report(error)
        }
    }

    public func setMasterGain(_ db: Double) async {
        do {
            try await engine.setMasterGainDB(Float(db))
            settings.masterGainDB = db
        } catch { report(error) }
    }

    // MARK: - Queue / playlist coordination (U09–U10)

    func syncQueueState() {
        if queue.queue.isEmpty {
            queueIndex = nil
            queueCount = nil
        } else {
            queueCount = queue.queue.count
            if let cur = queue.currentIndex {
                queueIndex = cur + 1  // 1-based display ("3 / 12")
            } else {
                queueIndex = nil
            }
        }
        playlistStore.saveSession(queue.snapshot())
    }

    public func openList(_ doc: PlaylistDocument, force: Bool = false) {
        indexDocumentFilesForDurationScan(doc)
        if force {
            queue.forceLoad(doc)
        } else if queue.loadListCopy(doc) == .needsConfirm {
            pendingListDoc = doc
            return
        }
        syncQueueState()
    }

    public func confirmPendingList(saveFirst: Bool?) async {
        guard let doc = pendingListDoc else { return }
        pendingListDoc = nil
        if saveFirst == true {
            await saveQueue()
        }
        queue.forceLoad(doc)
        syncQueueState()
    }

    /// 載入播放清單時，把它的曲目送進曲庫背景掃描：沒掃過的檔案不會有時長，
    /// 掃描完成後佇列與清單明細都經由 durationLookup 補上顯示。
    private func indexDocumentFilesForDurationScan(_ doc: PlaylistDocument) {
        let urls = doc.items.compactMap { BookmarkResolver.resolve($0).url }
        guard !urls.isEmpty else { return }
        library.add(urls: urls)
    }

    public func playQueueItem(at index: Int) async {
        queue.play(at: index)
        syncQueueState()
        guard let item = queue.currentItem else { return }
        // 記下期望的 URL：載入失敗或缺檔時不續播舊歌（loadQueueItem 缺檔會先卸載）。
        let expected = BookmarkResolver.resolve(item).url?.standardizedFileURL
        await loadQueueItem(item)
        if hasSong, let expected, songMetadata?.url?.standardizedFileURL == expected {
            await play()
        }
    }

    public func stepNext() async {
        guard let nxt = queue.nextIndex(auto: false) else { return }
        await playQueueItem(at: nxt)
    }

    public func stepPrevious() async {
        guard let prev = queue.previousIndex() else { return }
        await playQueueItem(at: prev)
    }

    public func toggleShuffle() {
        queue.setShuffle(!queue.shuffleEnabled)
        syncQueueState()
    }

    public func cycleQueueRepeat() {
        queue.cycleRepeat()
        syncQueueState()
    }

    /// Re-sorts the queue after files were added, per the 自動排序 setting
    /// (default A → Z). 播放中的歌曲位置指標由 coordinator 追蹤。
    /// `wasEmpty`: the queue had no songs before this add (current = new first).
    func applyAutoSort(wasEmpty: Bool = false) {
        switch settings.queueAutoSort {
        case .off: return
        case .ascending: queue.sort(ascending: true, selectFirst: wasEmpty)
        case .descending: queue.sort(ascending: false, selectFirst: wasEmpty)
        }
    }

    public func appendToQueue(urls: [URL], listID: UUID? = nil) {
        library.add(urls: urls)
        let items = urls.map { playlistStore.makeItem(for: $0) }
        if let listID, playlistStore.loadDocument(id: listID) != nil {
            playlistStore.addFiles(urls, to: listID)
            if queue.sourceListID == listID {
                let wasEmpty = queue.queue.isEmpty
                queue.appendItems(items)
                applyAutoSort(wasEmpty: wasEmpty)
                syncQueueState()
            }
        } else {
            let wasEmpty = queue.queue.isEmpty
            queue.appendItems(items)
            applyAutoSort(wasEmpty: wasEmpty)
            playlistStore.refreshMissing(for: queue.queue)
            syncQueueState()
        }
        if urls.count == 1, queue.queue.count == 1 {
            playlistVisible = false
        }
        syncPlaylistStandardsToInspector()
        // 不在此自動載入：載入是 latest-wins，一個 fire-and-forget 的背景載入會
        // 與隨後的 playQueueItem/play() 互cancel（測試與快速連點都會遇到）。
        // 清空後加歌的情境由 play() 的 fallback（awaited）負責載入目前曲目。
    }

    // MARK: - Library index playback (E29)

    /// Opens the file/folder picker from a library page; picked songs join
    /// the queue (single file plays now) and are indexed automatically.
    public func addLibraryFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = MIDIFileIntake.contentTypes(includePlaylists: false)
        guard panel.runModal() == .OK else { return }
        Task { await open(urls: panel.urls) }
    }

    /// Double-click in the library: plays now, stays in the index.
    public func playLibraryEntry(_ entry: LibraryEntry) async {
        guard let url = BookmarkResolver.resolve(entry.item).url else {
            toasts.enqueue(DesignTokens.Copy.missingFile)
            return
        }
        await playNow(url: url)
    }

    /// Adds indexed songs to the end of the queue (missing files skipped).
    public func appendLibraryEntriesToQueue(_ entries: [LibraryEntry]) {
        let urls = entries.compactMap { BookmarkResolver.resolve($0.item).url }
        let missing = entries.count - urls.count
        guard !urls.isEmpty else {
            toasts.enqueue(missing > 0 ? "找不到檔案，已略過 \(missing) 首" : DesignTokens.Copy.noMIDIFound)
            return
        }
        appendToQueue(urls: urls)
        var note = DesignTokens.Copy.addedToQueue(urls.count)
        if missing > 0 { note += "（\(missing) 首找不到，已略過）" }
        toasts.enqueue(note)
    }

    public func saveQueue() async {
        defer { syncPlaylistStandardsToInspector() }
        if let sid = queue.sourceListID,
            var doc = playlistStore.loadDocument(id: sid)
        {
            doc.items = queue.queue
            playlistStore.save(doc)
            queue.markSaved(sourceID: doc.id, name: doc.name)
        } else {
            let doc = playlistStore.createPlaylist(
                named: queue.sourceListName ?? "未命名清單", items: queue.queue)
            queue.markSaved(sourceID: doc.id, name: doc.name)
        }
        syncQueueState()
    }

    public func saveQueueAs(name: String) async {
        defer { syncPlaylistStandardsToInspector() }
        let doc = playlistStore.createPlaylist(named: name, items: queue.queue)
        queue.markSaved(sourceID: doc.id, name: doc.name)
        syncQueueState()
    }

    public func playNext(at index: Int) {
        queue.moveToPlayNext(from: index)
        syncQueueState()
    }

    public func moveQueue(from source: IndexSet, to destination: Int) {
        queue.move(from: source, to: destination)
        syncQueueState()
    }

    /// Sets the auto-sort applied whenever files are added (A→Z by default).
    public func setQueueAutoSort(_ mode: QueueAutoSort) {
        settings.queueAutoSort = mode
        // 切換到 A→Z／Z→A 時立刻套用一次，讓畫面與選擇一致。
        if mode != .off {
            applyAutoSort()
            syncQueueState()
        }
    }

    /// Sorts the whole queue (alphabetical by title). The playing song keeps
    /// playing; only its position in the list changes.
    public func sortQueue(by key: QueueSortKey = .title, ascending: Bool = true) {
        guard queue.queue.count > 1 else { return }
        queue.sort(by: key, ascending: ascending)
        syncQueueState()
    }

    /// Relinks one queue track to a new file, keeping its place and title
    /// (same as the saved list's relink). When the source list holds the
    /// track it is fixed there too, so the queue stays clean.
    public func relinkQueueItem(_ item: PlaylistItem, to url: URL) {
        guard let idx = queue.queue.firstIndex(where: { $0.id == item.id }) else { return }
        let fixed = BookmarkResolver.relinked(item, newURL: url)
        var syncedToSource = false
        if let sid = queue.sourceListID {
            let inList =
                playlistStore.loadDocument(id: sid)?.items.contains { $0.id == item.id } == true
            playlistStore.relink(item, in: sid, to: url)  // no-op when not in the list
            syncedToSource = inList && !queue.isDirty
        }
        queue.replaceItem(at: idx, with: fixed, markDirty: !syncedToSource)
        playlistStore.refreshMissing(for: [fixed])
        syncQueueState()
        toasts.enqueue(DesignTokens.Copy.relinked)
    }

    /// Appends a saved list's tracks to the end of the queue (no replace).
    public func appendListToQueue(id: UUID) {
        guard let doc = playlistStore.loadDocument(id: id) else {
            toasts.enqueue(DesignTokens.Copy.listUnreadable)
            return
        }
        let wasEmpty = queue.queue.isEmpty
        queue.appendItems(doc.items)
        applyAutoSort(wasEmpty: wasEmpty)
        playlistStore.refreshMissing(for: doc.items)
        syncQueueState()
        syncPlaylistStandardsToInspector()
        toasts.enqueue(DesignTokens.Copy.addedToQueue(doc.items.count))
    }

    /// Deletes a saved list; the toast offers 復原 (restores the same file).
    public func deleteList(id: UUID) {
        guard let doc = playlistStore.delete(id: id) else { return }
        recentlyDeletedList = doc
        toasts.enqueue(DesignTokens.Copy.deletedList(doc.name), action: .undoDeleteList)
    }

    public func restoreDeletedList() {
        guard let doc = recentlyDeletedList else { return }
        playlistStore.restore(doc)
        recentlyDeletedList = nil
        toasts.enqueue(DesignTokens.Copy.restoredList(doc.name))
    }

    public func removeQueue(at offsets: IndexSet) {
        queue.remove(at: offsets)
        queueUndoDeadline = Date().addingTimeInterval(10)
        syncQueueState()
        // 全刪成空佇列時比照清空：卸載引擎、清除殘留歌曲，避免播放鍵續播舊歌。
        // Task 內再檢查一次 isEmpty：若使用者已緊接著加入新歌，就不再卸載。
        if queue.queue.isEmpty {
            resetSongState()
            clearVoices()
            Task { [weak self] in
                guard let self else { return }
                guard self.queue.queue.isEmpty else { return }
                await self.engine.unload()
            }
        }
    }

    public func undoQueueRemove() {
        queue.undoRemove()
        syncQueueState()
        // 不在此自動載入（同 appendToQueue 的 latest-wins 考量）；
        // 復原後按播放會由 play() fallback 載入目前曲目。
    }

    /// Clears the whole pending queue: keeps an undo snapshot, saves the
    /// empty session, stops/unloads the current song (so nothing keeps
    /// sounding in the background), and shows an undoable toast.
    public func clearQueue() async {
        guard !queue.queue.isEmpty else {
            toasts.enqueue("待播清單本來就是空的")
            return
        }
        queue.clear()
        syncQueueState()
        await engine.unload()
        resetSongState()
        clearVoices()
        toasts.enqueue("已清空待播清單", action: .undoQueue)
    }

    public func removeMissingTracks() {
        queue.removeMissing { playlistStore.isMissing($0) }
        syncQueueState()
        if queue.queue.isEmpty {
            resetSongState()
            clearVoices()
            Task { [weak self] in
                guard let self else { return }
                guard self.queue.queue.isEmpty else { return }
                await self.engine.unload()
            }
        }
    }

    func loadQueueItem(_ item: PlaylistItem) async {
        let resolved = BookmarkResolver.resolve(item)
        guard let url = resolved.url else {
            toasts.enqueue("\(DesignTokens.Copy.missingFile)：\(item.title)")
            // 缺檔時卸載舊歌：否則佇列已指到新歌，播放鍵卻續播舊歌。
            await engine.unload()
            resetSongState()
            clearVoices()
            return
        }
        await load(url: url)
        // Refresh stale bookmark silently (path fallback hit).
        if resolved.isStale, let sid = queue.sourceListID {
            playlistStore.relink(item, in: sid, to: url)
        }
    }

    /// Ended auto-advance: skips missing/corrupt files (one toast), wraps
    /// only when Repeat all/one; otherwise stops at the tail.
    func autoAdvance() async {
        var skipped = 0
        var visited = Set<Int>()
        while let nxt = queue.nextIndex(auto: skipped == 0), visited.insert(nxt).inserted {
            queue.play(at: nxt)
            syncQueueState()
            guard let item = queue.currentItem else { return }
            let resolved = BookmarkResolver.resolve(item)
            guard let url = resolved.url else {
                skipped += 1
                continue
            }
            await load(url: url)
            // Only auto-play when the load actually produced a song.
            if hasSong { await play() }
            if skipped > 0 {
                toasts.enqueue("已跳過 \(skipped) 首找不到的曲目")
            }
            return
        }
        if skipped > 0 { toasts.enqueue("已跳過 \(skipped) 首找不到的曲目") }
        // Tail with Repeat off: stay at the end (engine already ended).
        syncQueueState()
    }

    func report(_ error: Error) {
        let message: String
        if let engineError = error as? EngineError {
            message = String(describing: engineError)
        } else {
            message = error.localizedDescription
        }
        if let engineError = error as? EngineError, engineError == .romUnavailable {
            settingsScrollTarget = "mt32"
            toasts.enqueue(message, action: .openMT32)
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
                    self.noteState(item.payload)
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
                    if item.payload.code == .oplEngineFailed {
                        self.fmFallbackNotice = item.payload.message
                        Task { [weak self] in
                            await self?.setBackend(.fixed(.adlmidi))
                            self?.settings.fmEngine = .adlmidi
                        }
                    }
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
        // The interpolation base follows every poll; the observable mirrors
        // wait for the display tick so one frame is one layout pass.
        pollBaseSeconds = position.songSeconds
        pollBaseDate = Date()
        if displayClockRunning {
            pendingPosition = position
        } else {
            applyPosition(position)
        }
    }

    private func applyPosition(_ position: SongPosition) {
        self.position = position
        if position.segment != positionSegment { positionSegment = position.segment }
        pollBaseSeconds = position.songSeconds
        pollBaseDate = Date()
        displaySeconds = position.songSeconds
        let (bar, meter) = barAndMeter(
            tick: position.tick, snapshot: scoreSnapshot, segment: position.segment
        )
        self.bar = bar
        self.meter = meter
        refreshBPM()
    }

    private func refreshBPM() {
        let bpm = bpmAt(
            tick: position.tick, snapshot: scoreSnapshot, segment: position.segment)
        if bpm != currentBPM { currentBPM = bpm }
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
    /// (a seek that lands while already playing lifts it itself).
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

    private func noteState(_ state: MIDIPlayerState) {
        playbackState = state
        switch state {
        case .playing:
            telemetrySuppressed = false  // fresh sweeps resume; accept them
            analyzer.setRunning(true)
        case .paused:
            analyzer.freeze()  // truth table: hold the last frame
        case .idle, .loading, .ready:
            analyzer.toBaseline()
        case .ended:
            analyzer.toBaseline()
            clearVoices()  // engine silenced backends; no sweep will say so
            Task { [weak self] in await self?.autoAdvance() }
        case .failed(let error):
            analyzer.toBaseline()
            clearVoices()
            toasts.enqueue(String(describing: error))
        }
    }

    private func refreshEngineLine() {
        guard let metadata = songMetadata else {
            engineLine = nil
            backendName = nil
            return
        }
        let standards = Array(Set(metadata.standards.map(displayName))).sorted()
        let standardText =
            metadata.container == .play5
            ? "PLAY5"
            : (effectiveStandardOverride.map(displayName)
                ?? standards.joined(separator: DesignTokens.Copy.listSeparator))
        let prefix = backendSelection == .automatic ? "自動 · " : ""
        let backends = Array(Set(channels.values.map { displayName(for: $0.key.backend) })).sorted()
        // Preserve across stop/seek/ended/rests: empty channels mean "no live
        // voices", not "no backend" (only a new load re-resolves the backend).
        if let resolved = backends.first {
            backendName = resolved
            activeBackendID = channels.values.map(\.key.backend)
                .min { displayName(for: $0) < displayName(for: $1) }
        }
        var parts = [prefix + standardText]
        if let backendName {
            parts.append(backendName)
        }
        engineLine = parts.joined(separator: DesignTokens.Copy.listSeparator)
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
            : (effectiveStandardOverride.map(displayName)
                ?? standards.joined(separator: "/"))
        var voices = 0
        for snap in channels.values {
            voices += snap.activeMaskLo.nonzeroBitCount + snap.activeMaskHi.nonzeroBitCount
        }
        // Sample rate is engine-locked 48 kHz (§7.3); voices counted live.
        lcdStatus = "\(standardText) · 48kHz · \(voices)"
    }

    private func refreshWarningCount() {
        fileWarningCount = diagnostics.filter { $0.severity == .warning }.count
    }

    private func resetSongState() {
        songStandardOverride = nil
        songMetadata = nil
        lyricTimeline = LyricsTimeline()
        scoreSnapshot = nil
        loopRanges = []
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
        mutedSources = []
        soloedSources = []
        position = SongPosition(segment: 0, tick: 0, songSeconds: 0)
        pollBaseSeconds = 0
        pollBaseDate = Date()
        displaySeconds = 0
        positionSegment = 0
        bar = nil
        meter = nil
        analyzer.toBaseline()
    }

    // MARK: - Display clock (poll corrections + wall-clock glide)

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
    private func displayTick() {
        if let position = pendingPosition {
            pendingPosition = nil
            applyPosition(position)
        }
        if !pendingTelemetry.isEmpty {
            let batches = pendingTelemetry
            pendingTelemetry = []
            for snapshots in batches { applyTelemetry(snapshots) }
        }
        if playbackState == .playing {
            displaySeconds = interpolatedSeconds(
                base: pollBaseSeconds, baseDate: pollBaseDate,
                now: Date(), tempoScale: tempoScale,
                duration: durationSeconds
            )
        }
        analyzer.flushPendingFrame()
    }
}
