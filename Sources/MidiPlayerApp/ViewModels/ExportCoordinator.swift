// SPDX-License-Identifier: GPL-3.0-or-later
// Export flow extracted from the view model: WAV/media rendering, batch
// progress and the per-song video-card info. Live song state is read
// through a weak context snapshot supplied by the view model, so this
// coordinator never holds the view model itself.

import Foundation
import MidiAudio
import MidiEngineKit

@MainActor
@Observable
public final class ExportCoordinator {
    public enum Mix: Hashable, Sendable { case standard, headphones, raw }

    public struct Context {
        public var tempoScale: Double = 1.0
        public var transpose: Int = 0
        public var mutedSources: Set<UInt16> = []
        public var soloedSources: Set<UInt16> = []
        public var backendSelection: BackendSelection = .automatic
        public var standardOverride: MIDIStandard?
        public var currentSongURL: URL?
        public var songTitle: String?
        /// The queue row governing the loaded song (the one the view
        /// model's `activeRoutingItemID` points at), when it was loaded
        /// from the queue. The current-song shortcut attaches it so the
        /// export renders that row's routing instead of the file's
        /// remembered preferences; nil for row-less loads.
        public var currentItem: PlaylistItem?
        public var synthCategoryByPath: [String: SynthCategory] = [:]
        public var songMetadata: SongMetadata?
        public var effectiveStandardOverride: MIDIStandard?
        public var standardOverrideByPath: [String: MIDIStandard] = [:]
        public var activeBackendID: BackendID?
        public var backendName: String?
        public var soundFontReport: ActiveSoundFontReport?
        public var mt32Title: String = L10n.tr("ui.e94b2e92c1")
        public var romAvailable = false
    }

    public internal(set) var exportProgress: Double?
    public internal(set) var exportBatchStatus: String?
    public internal(set) var exportFormatLabel: String?
    private var exportTask: Task<Void, Never>?
    private var exportID: UUID?
    /// Parent of the temporary render workspaces used by transcoding
    /// exports (rendered WAV first, then transcoded). Production keeps the
    /// process temp directory; tests point it at their own fixture root so
    /// parallel suites never observe each other's in-flight folders.
    var temporaryWorkspaceRoot = FileManager.default.temporaryDirectory

    let engine: MIDIPlayerEngine
    let settings: SettingsStore
    let toasts: ToastCenter
    let songPreferences: SongPreferencesStore
    var contextProvider: (() -> Context)?
    var flushPendingStandardSaveAction: (() -> Void)?
    var reportErrorAction: ((Error) -> Void)?
    var onExportActivityChanged: ((Bool) -> Void)?

    /// Outcome of one finished export run (single or batch). Set by the
    /// control service to track CLI jobs; nil for plain GUI exports. Called
    /// on the main actor just before the progress state is cleared, so a
    /// listener can immediately start the next queued job.
    public var onExportFinished: ((ExportOutcome) -> Void)?

    /// A song whose remembered per-song playback source cannot be rendered
    /// offline as specified. Thrown by the render path so the usual export
    /// error reporting prompts the user and the song counts as failed
    /// instead of silently writing another source's audio into the file.
    /// The remembered setting itself is kept untouched.
    public struct ExportPlaybackSourceError: LocalizedError, Sendable, Equatable {
        public var sourceID: String
        public var sourceLabel: String

        public init(sourceID: String, sourceLabel: String) {
            self.sourceID = sourceID
            self.sourceLabel = sourceLabel
        }

        public var errorDescription: String? {
            L10n.tr("ui.580041f4d1", sourceLabel)
        }
    }

    public struct ExportOutcome: Sendable {
        public var cancelled = false
        public var completed = 0
        public var failed = 0
        public var errors: [String] = []

        public init(
            cancelled: Bool = false, completed: Int = 0, failed: Int = 0, errors: [String] = []
        ) {
            self.cancelled = cancelled
            self.completed = completed
            self.failed = failed
            self.errors = errors
        }
    }

    init(
        engine: MIDIPlayerEngine, settings: SettingsStore, toasts: ToastCenter,
        songPreferences: SongPreferencesStore
    ) {
        self.engine = engine
        self.settings = settings
        self.toasts = toasts
        self.songPreferences = songPreferences
    }

    var context: Context { contextProvider?() ?? Context() }

    private var forcedTextEncoding: String.Encoding? {
        switch settings.encodingRegion {
        case "UTF-8": .utf8
        case "Big5": EncodingDetector.cjkBig5
        case "Shift-JIS": .shiftJIS
        case "GB18030": EncodingDetector.cjkGB18030
        default: nil
        }
    }

    public func exportWAV(
        to output: URL, format: WAVFormat, rounds: Int, fade: Double, limit: Double?
    ) {
        guard let url = context.currentSongURL else { return }
        // Attach the governing row (by identity) when it still points
        // at the loaded file, so this renders its ItemRouting rather
        // than the by-URL file preferences a duplicate-path lookup
        // would collapse to.
        let currentItem = context.currentItem.flatMap { item in
            BookmarkResolver.resolve(item).url?.standardizedFileURL
                == url.standardizedFileURL ? item : nil
        }
        let target = ExportTarget(
            title: context.songTitle ?? "MIDI", url: url, item: currentItem)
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
        applyCurrentPerformance: Bool = false, mix: Mix = .standard,
        videoSettings: VideoExportSettings = VideoExportSettings()
    ) {
        guard exportTask == nil, !targets.isEmpty else { return }
        // Per-row identity: repeated rows (the same item, or hand-built
        // targets sharing an id) must not conflate in id-keyed
        // bookkeeping such as the video-info table — later occurrences
        // get a fresh id on this local copy. Order is untouched.
        var targets = targets
        var seenTargetIDs = Set<UUID>()
        for index in targets.indices where !seenTargetIDs.insert(targets[index].id).inserted {
            targets[index].id = UUID()
        }
        // A just-made per-song standard change must ride in the export.
        flushPendingStandardSaveAction?()
        let total = targets.count
        let isBatch = total > 1
        let quality = quality.normalized(for: mediaFormat)
        exportProgress = 0
        exportFormatLabel = mediaFormat.shortName
        exportBatchStatus = isBatch ? "1 / \(total) · \(targets[0].title)" : nil
        onExportActivityChanged?(true)
        let id = UUID()
        exportID = id
        let liveTempo = context.tempoScale
        let liveTranspose = Int8(context.transpose)
        let liveMuted = context.mutedSources
        let liveSoloed = context.soloedSources
        // Freeze the entire batch, including a slider change still waiting on the audio actor.
        let listening = settings.mixerSettings
        let backend = context.backendSelection
        let standard = context.standardOverride
        // Frozen with the batch: whether any complete MT-32 ROM set exists
        // decides if an MT-32 per-song source can render offline at all.
        let mt32ROMsAvailable = context.romAvailable
        let mt32Title = context.mt32Title
        let trim = settings.trimLeadingSilence
        let encoding = forcedTextEncoding
        // One FM snapshot for the whole batch (mode + bank): changing
        // the settings mid-export must not change later songs, and the
        // snapshot is passed explicitly instead of written to the engine.
        let oplSettings = OPL3Settings(
            mode: settings.oplMode, bankPath: settings.resolvedOplBankPath)
        let fluidOptions = settings.fluidSynthOptions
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
            // Per-row routing, resolved for this target alone: a target
            // from a playlist row uses ItemRouting.resolved for that row,
            // so duplicate rows for one file with different settings
            // render differently and never influence each other. A legacy
            // row (routing nil) resolves to the file's remembered
            // preferences (source wins over standard); an automatic row
            // resolves to neither, falling through to the global lock in
            // standardOverride above. Direct-URL targets without a row
            // keep the legacy by-URL preferences (see resolvedRowRouting).
            let rowRouting = resolvedRowRouting(for: target)
            loadOptions.songStandard = rowRouting.standard
            // The row's source likewise. A source that cannot be
            // rendered offline as specified fails this song (with a prompt
            // through the export error path) instead of silently rendering
            // a different source; other batch songs still export.
            let playbackSource = rowRouting.source
            guard
                Self.canRenderOffline(
                    playbackSource: playbackSource, mt32ROMsAvailable: mt32ROMsAvailable)
            else {
                throw ExportPlaybackSourceError(
                    sourceID: playbackSource ?? "",
                    sourceLabel: Self.playbackSourcePromptLabel(
                        for: playbackSource ?? "", mt32Title: mt32Title))
            }
            loadOptions.playbackSource = playbackSource
            loadOptions.trimLeadingSilence = trim
            loadOptions.forcedEncoding = encoding
            loadOptions.fluidOptions = fluidOptions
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
                    applySoundStage: mix != .raw, mixerSettings: listening,
                    exportHeadphones: mix == .headphones,
                    progress: { report($0 * share) })
            }
            // Build-time availability the static pre-check cannot prove
            // (exact emu88 model, MU-2000 ROMs, one MT-32 machine) is
            // enforced by the engine: renderOffline throws instead of
            // rendering the fallback routing. Surface it as the same
            // plain-language ExportPlaybackSourceError as the pre-check.
            func renderOffline(to dest: URL, overwrite: Bool, share: Double) async throws {
                do {
                    try await engine.renderOffline(
                        url: target.url, loadOptions: loadOptions,
                        to: dest, exportOptions: options(overwrite, share),
                        oplSettings: oplSettings)
                } catch let unavailable as PlaybackSourceUnavailableError {
                    throw ExportPlaybackSourceError(
                        sourceID: unavailable.requested,
                        sourceLabel: Self.playbackSourcePromptLabel(
                            for: unavailable.requested, mt32Title: mt32Title))
                }
            }
            guard mediaFormat.needsTranscode else {
                try await renderOffline(to: dest, overwrite: overwrite, share: 1.0)
                return
            }
            let tempDir = temporaryWorkspaceRoot.appendingPathComponent(
                "midiplayer-export-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let tempWAV = tempDir.appendingPathComponent("render.wav")
            try await renderOffline(to: tempWAV, overwrite: true, share: renderShare)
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
            var outcome = ExportOutcome()
            if !isBatch, let target = targets.first {
                do {
                    try await renderOne(target, to: destination, overwrite: true) {
                        [weak self] progress in
                        Task { @MainActor in
                            guard let self, self.exportID == id else { return }
                            self.exportProgress = progress
                        }
                    }
                    outcome.completed = 1
                    toasts.enqueue(L10n.tr("ui.95e5bb42df", "\(mediaFormat.shortName)"))
                } catch is CancellationError {
                    outcome.cancelled = true
                    toasts.enqueue(L10n.tr("ui.5d1725dd18"))
                } catch {
                    outcome.failed = 1
                    outcome.errors = [error.localizedDescription]
                    reportErrorAction?(error)
                }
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
                        outcome.errors.append(error.localizedDescription)
                        reportErrorAction?(error)
                    }
                }
                outcome.completed = completed
                outcome.failed = failed
                outcome.cancelled = stopped || Task.isCancelled
                if stopped || Task.isCancelled {
                    toasts.enqueue(L10n.tr("ui.5d1725dd18"))
                } else if failed > 0 {
                    toasts.enqueue(L10n.tr("ui.00a4b01c1a", "\(completed)", "\(failed)"))
                } else {
                    toasts.enqueue(L10n.tr("ui.cc8eee19e4", Int64(completed)))
                }
            }
            onExportFinished?(outcome)
            exportProgress = nil
            exportBatchStatus = nil
            exportFormatLabel = nil
            exportID = nil
            exportTask = nil
            onExportActivityChanged?(false)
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

    /// Whether a remembered per-song playback source can be rendered
    /// offline exactly as specified, for the cases statically knowable
    /// before preparing the song: malformed IDs, .coremidi (an external
    /// MIDI device - no local audio exists to render) and MT-32 when no
    /// complete ROM set is installed. The parsing and those rules live in
    /// MidiEngineKit (`PlaybackSourceRequest.canRenderOffline`) — the
    /// coordinator only delegates. Availability only the engine can prove
    /// at build time (an exact emu88 model, MU-2000 ROMs, one specific
    /// MT-32 machine) passes this pre-check and is enforced by
    /// `renderOffline`, which throws `PlaybackSourceUnavailableError`
    /// when the specified source was not applied; `renderOne` turns that
    /// into the same friendly `ExportPlaybackSourceError` below. A nil
    /// source follows the global selection exactly as before.
    nonisolated static func canRenderOffline(
        playbackSource sourceID: String?, mt32ROMsAvailable: Bool
    ) -> Bool {
        PlaybackSourceRequest.parse(sourceID)
            .canRenderOffline(mt32ROMsAvailable: mt32ROMsAvailable)
    }

    /// Plain-language label for the not-renderable prompt: a known backend
    /// reads as its display name (MT-32 as the ROM-set title, mirroring
    /// sourceLabel(for:)); an unrecognised ID is shown verbatim, mirroring
    /// the playback prompt for an unavailable remembered source. The
    /// backend is read through the shared `PlaybackSourceRequest` parser,
    /// not by re-splitting the raw string here.
    nonisolated static func playbackSourcePromptLabel(
        for sourceID: String, mt32Title: String
    ) -> String {
        guard let id = PlaybackSourceRequest.parse(sourceID).backendID else {
            return sourceID
        }
        return id == .mt32 ? mt32Title : displayName(for: id)
    }

    /// Standard / playback-source pair used to render one target.
    ///
    /// Targets resolved from a playlist row (ExportTarget.resolve) go
    /// through ItemRouting.resolved for that row: the row's own setting
    /// wins, a legacy row (routing nil) reads the file's remembered
    /// preferences with source taking priority over standard, and an
    /// automatic row yields neither (never the old file value).
    ///
    /// Direct-URL targets without a row keep the legacy fallback exactly
    /// as before: both remembered preferences are read by file URL
    /// (the engine then applies its usual precedence). The current-song
    /// scopes (planner, control `current`, the `exportWAV(to:)`
    /// shortcut) attach the governing queue row, so they land in the
    /// row branch above whenever the song was loaded from the queue;
    /// only row-less loads reach this fallback.
    func resolvedRowRouting(
        for target: ExportTarget
    ) -> (standard: MIDIStandard?, source: String?) {
        if let item = target.item {
            let routing = ItemRouting.resolved(item, preferences: songPreferences)
            return (standard: routing.standard, source: routing.source)
        }
        return (
            standard: songPreferences.standardOverride(for: target.url),
            source: songPreferences.playbackSource(for: target.url))
    }

    public func cancelExport() { exportTask?.cancel() }
    public func videoSongInfo(for target: ExportTarget) -> VideoSongInfo {
        let normalized = SynthTrackCatalog.normalizedPath(target.url.path)
        let isCurrent =
            context.songMetadata?.url.map {
                SynthTrackCatalog.normalizedPath($0.path) == normalized
            } ?? false
        // A target resolved from a playlist row carries that row's own
        // routing: the card must describe the render that will actually
        // happen, not by-path preferences every duplicate of the file
        // shares, and not the live song when a row merely points at the
        // currently playing file. Direct-URL targets (no row) keep the
        // previous live / by-path behaviour below.
        let rowRouting: ItemRouting? = target.item.map {
            ItemRouting.resolved($0, preferences: songPreferences)
        }
        // P3: a playlist/global standard wins on the card, like in playback.
        let override: MIDIStandard? =
            target.item != nil
            ? rowRouting?.standard
            : isCurrent
                ? context.effectiveStandardOverride
                : context.standardOverrideByPath[normalized]
        var info = VideoSongInfo(title: target.title, durationSeconds: 0)
        if isCurrent, target.item == nil, let meta = context.songMetadata {
            info.durationSeconds = meta.durationSeconds ?? 0
            info.standardBadge =
                meta.container == .dk4
                ? "DK4.M (Witch)"
                : meta.container == .play5
                    ? "PLAY5"
                    : (override.map { displayName(for: $0) }
                        ?? VideoSongInfo.badge(for: meta.standards))
            info.synthSource = currentSourceLabel()
            return info
        }
        if isCurrent, let meta = context.songMetadata {
            // A playlist row for the playing file still knows its length.
            info.durationSeconds = meta.durationSeconds ?? 0
        }
        let detected = context.synthCategoryByPath[normalized]
        let category =
            detected == .play5
            ? detected
            : (override.map { SynthCategory.parse($0.rawValue) } ?? detected)
        info.standardBadge = (category == nil || category == .unidentified) ? nil : category?.title
        // The row's own pinned source names the card; anything else
        // (automatic, a standard-only row, an unparseable source) uses
        // the estimate from the global selection as before.
        if let source = rowRouting?.source {
            info.synthSource = sourceLabel(forSourceID: source)
        }
        if info.synthSource == nil {
            info.synthSource = estimatedSourceLabel(category: category)
        }
        return info
    }

    /// Plain-language label for one fixed sound source. SoundFont file
    /// names never appear in exported videos.
    private func sourceLabel(for id: BackendID) -> String {
        let descriptor = id.descriptor
        if descriptor.usesROMSetTitle { return context.mt32Title }
        return descriptor.displayName
    }

    /// Plain-language label for a pinned source ID (a BackendID raw
    /// value or an exact-model form), read through the shared parser.
    /// nil when the ID does not name a known backend.
    private func sourceLabel(forSourceID sourceID: String) -> String? {
        guard let id = PlaybackSourceRequest.parse(sourceID).backendID else { return nil }
        return sourceLabel(for: id)
    }

    /// What is really sounding now.
    private func currentSourceLabel() -> String? {
        guard let id = context.activeBackendID else { return context.backendName }
        return sourceLabel(for: id)
    }

    /// Other songs: a fixed backend is exact; in automatic mode this is an
    /// estimate from the song's category (MT-32 songs use the MT-32 sound
    /// source when ROMs exist, everything else the GM/GS sound source).
    private func estimatedSourceLabel(category: SynthCategory?) -> String? {
        switch context.backendSelection {
        case .fixed(let id):
            return sourceLabel(for: id)
        case .automatic:
            if category == .play5 { return displayName(for: .opna) }
            if category == .mt32, context.romAvailable {
                return context.mt32Title
            }
            return displayName(for: .fluidsynth)
        }
    }
}
