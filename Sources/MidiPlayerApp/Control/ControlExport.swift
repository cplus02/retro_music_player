// SPDX-License-Identifier: GPL-3.0-or-later
// Control-service `export` verb: audio / MP4-video / batch export through
// the shared ExportCoordinator (same GUI state, no settings writes), plus
// job list/status/cancel. Jobs run one at a time (the coordinator allows a
// single render); extra jobs queue in creation order. Existing output
// files are never overwritten: a single-file destination must not exist,
// and batch destinations are auto-numbered by the coordinator.

import Foundation
import MidiAudio

/// Job store for control-service exports. Owned by `PlayerControlService`
/// (`let jobs = ControlJobs()`); all state is main-actor isolated.
@MainActor
public final class ControlJobs {
    public enum State: String, Sendable {
        case queued
        case running
        case completed
        case failed
        case cancelled

        public var isTerminal: Bool {
            switch self {
            case .queued, .running: false
            case .completed, .failed, .cancelled: true
            }
        }
    }

    public struct Job {
        public var id = UUID()
        public var state: State = .queued
        public var progress: Double = 0
        public var status = ""
        public var format = ""
        public var output = ""
        public var total = 0
        public var completed = 0
        public var failed = 0
        public var skipped = 0
        public var errors: [String] = []
        public var cancelRequested = false
        public var createdAt = Date()
        public var updatedAt = Date()
        public var titles: [String] = []

        // Start payload (consumed by the driver; never serialised).
        var targets: [ExportTarget] = []
        var mediaFormat: ExportMediaFormat = .wav
        var quality = ExportQuality()
        var rounds = 1
        var fade: Double = 0
        var limit: Double?
        var applyCurrentPerformance = false
        var videoSettings = VideoExportSettings()

        public init() {}
    }

    private(set) var jobsByID: [UUID: Job] = [:]
    private(set) var order: [UUID] = []
    var driverTask: Task<Void, Never>?
    var activeID: UUID?

    public init() {}

    @discardableResult
    func create(_ job: Job) -> Job {
        jobsByID[job.id] = job
        order.append(job.id)
        return job
    }

    func job(id: UUID) -> Job? { jobsByID[id] }

    func allJobs() -> [Job] { order.compactMap { jobsByID[$0] } }

    func nextQueued() -> Job? {
        order.compactMap { jobsByID[$0] }.first { $0.state == .queued }
    }

    func update(id: UUID, _ mutate: (inout Job) -> Void) {
        guard var job = jobsByID[id] else { return }
        mutate(&job)
        job.updatedAt = Date()
        jobsByID[id] = job
    }

    /// Applies a finished coordinator run to its job record.
    func finish(id: UUID, outcome: ExportCoordinator.ExportOutcome) {
        update(id: id) { job in
            job.completed = outcome.completed
            job.failed = outcome.failed
            if !outcome.errors.isEmpty { job.errors = outcome.errors }
            if outcome.cancelled {
                job.state = .cancelled
                job.status = ""
            } else if outcome.failed > 0 {
                job.state = .failed
                job.progress = 1
                job.status = ""
            } else {
                job.state = .completed
                job.progress = 1
                job.status = ""
            }
        }
        if activeID == id { activeID = nil }
    }

    func jobDictionary(_ job: Job) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        return [
            "id": job.id.uuidString,
            "state": job.state.rawValue,
            "progress": min(1, max(0, job.progress)),
            "status": job.status,
            "format": job.format,
            "output": job.output,
            "total": job.total,
            "completed": job.completed,
            "failed": job.failed,
            "skipped": job.skipped,
            "error": job.errors.joined(separator: "; "),
            "errors": job.errors,
            "cancelRequested": job.cancelRequested,
            "createdAt": iso.string(from: job.createdAt),
            "updatedAt": iso.string(from: job.updatedAt),
            "titles": job.titles,
        ]
    }
}

extension PlayerControlService {
    public static var exportHelp: [String] {
        [
            "export track <id> --output <file> [options]                Export one library track to a new file",
            "export current --output <file> [options]                   Export the currently loaded song",
            "export tracks <id> [<id> ...] --output <dir> [options]     Export several library tracks into a directory",
            "export queue --output <dir> [options]                      Export the whole playback queue",
            "export playlist <id-or-name> --output <dir> [options]      Export a saved playlist",
            "export library --output <dir> [options]                    Export the whole library",
            "export --scope <current|queue|library> --output <path>     Same, with an explicit scope flag",
            "export --playlist <id-or-name> --output <dir>              Playlist scope via flag",
            "export --track <id> --output <file>                        Single-track scope via flag",
            "export jobs | export list                                  List export jobs",
            "export status <job-id>                                     Show one job (state, progress, output)",
            "export cancel <job-id>                                     Cancel a queued or running job",
            "  --format <wav|flac|m4a|aac|alac|aiff|mp4>               Container (default wav; mp4 = video card)",
            "  --bit-depth <16|24|float>                              WAV/FLAC/ALAC/AIFF sample depth",
            "  --bitrate <192|256|320>                                AAC (m4a) or MP4 soundtrack bit rate",
            "  --rounds <1-99>                                        Loop passes (default 1)",
            "  --fade <seconds>                                       Fade-out seconds (default 0)",
            "  --limit <seconds>                                      Cap output length; 0 = unlimited",
            "  --apply-current-performance                            Use live tempo/transpose/mute/solo (default: single-file exports only)",
            "  --resolution <1080p|720p>                              MP4 only: video size (default 1080p)",
            "  --background <image-path> --background-scale <fill|fit>  MP4 only: card background",
            "  --background-dim <0-0.8>                               MP4 only: background dimming",
            "  --title <text> --subtitle <text> --footer <text>         MP4 only: card text",
            "  --show-title --show-badge --show-source                  MP4 only: card elements (all off by default)",
            "  --show-spectrum | --hide-spectrum                        MP4 only: spectrum (on by default)",
            "  --show-progress-bar                                      MP4 only: progress bar on the card",
            "  --accent <lcd-green|lcd-amber|clean-white>               MP4 only: card accent theme",
            "Existing output files are never overwritten; batch files are auto-numbered.",
            "job <job-id>                                               Alias of export status <job-id>",
        ]
    }

    /// `args[0]` is "export". Returns a job dictionary (start / status /
    /// cancel) or `["jobs": [...]]` (list), JSON-serialisation compatible.
    public func export(_ args: [String]) async throws -> Any {
        var tokens = args
        // The dispatcher also routes the bare "job" alias here.
        let isJobAlias = tokens.first == "job"
        if tokens.first == "export" || isJobAlias { tokens.removeFirst() }
        let parsed = Self.exportParse(tokens)
        let positionals = parsed.positionals

        switch positionals.first {
        case "jobs", "list",
            nil where isJobAlias:
            refreshExportJobProgress()
            return ["jobs": jobs.allJobs().map { jobs.jobDictionary($0) }]
        case "status", "job":
            guard positionals.count >= 2 else {
                throw ControlError.invalid("usage: export status <job-id>")
            }
            return jobs.jobDictionary(try exportJob(positionals[1]))
        case "cancel":
            guard positionals.count >= 2 else {
                throw ControlError.invalid("usage: export cancel <job-id>")
            }
            return try cancelExportJob(positionals[1])
        default:
            if isJobAlias, let only = positionals.first, positionals.count == 1,
                UUID(uuidString: only) != nil
            {
                return jobs.jobDictionary(try exportJob(only))
            }
            break
        }

        guard let outputPath = try Self.exportFlagValue(parsed, "output") else {
            throw ControlError.invalid("missing --output <path>")
        }
        let resolved = try exportResolveTargets(positionals: positionals, parsed: parsed)
        let options = try exportParseOptions(
            parsed, targetCount: resolved.targets.count)
        let destination = try exportDestination(
            outputPath: outputPath, targets: resolved.targets, format: options.format)

        var job = ControlJobs.Job()
        job.format = options.format.rawValue
        job.output = destination.path
        job.total = resolved.targets.count
        job.skipped = resolved.skipped
        job.titles = resolved.targets.map(\.title)
        job.targets = resolved.targets
        job.mediaFormat = options.format
        job.quality = options.quality
        job.rounds = options.rounds
        job.fade = options.fade
        job.limit = options.limit
        job.applyCurrentPerformance = options.applyCurrentPerformance
        job.videoSettings = options.videoSettings
        jobs.create(job)
        ensureExportDriver()
        return jobs.jobDictionary(job)
    }

    // MARK: - Job lookup / cancel

    private func exportJob(_ idText: String) throws -> ControlJobs.Job {
        refreshExportJobProgress()
        guard let id = UUID(uuidString: idText), let job = jobs.job(id: id) else {
            throw ControlError.notFound("export job: \(idText)")
        }
        return job
    }

    private func cancelExportJob(_ idText: String) throws -> [String: Any] {
        let job = try exportJob(idText)
        switch job.state {
        case .queued:
            jobs.update(id: job.id) { $0.state = .cancelled }
        case .running:
            jobs.update(id: job.id) { $0.cancelRequested = true }
            vm.exports.cancelExport()
        case .completed, .failed, .cancelled:
            break
        }
        return jobs.jobDictionary(jobs.job(id: job.id) ?? job)
    }

    /// Mirrors the coordinator's live progress onto the running job.
    private func refreshExportJobProgress() {
        guard let id = jobs.activeID, jobs.job(id: id)?.state == .running else { return }
        let progress = vm.exports.exportProgress
        let status = vm.exports.exportBatchStatus
        jobs.update(id: id) { job in
            if let progress { job.progress = progress }
            job.status = status ?? ""
        }
    }

    // MARK: - Driver (one coordinator render at a time, FIFO queue)

    private func ensureExportDriver() {
        guard jobs.driverTask == nil else { return }
        jobs.driverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runExportDriver()
            self.jobs.driverTask = nil
        }
    }

    private func runExportDriver() async {
        while let job = jobs.nextQueued() {
            // Wait out a GUI export already in flight; a queued job the
            // user cancelled meanwhile is skipped by the state check below.
            while vm.exports.exportProgress != nil {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return }
                guard jobs.job(id: job.id)?.state == .queued else { break }
            }
            guard jobs.job(id: job.id)?.state == .queued else { continue }
            let id = job.id
            jobs.update(id: id) { $0.state = .running }
            jobs.activeID = id
            vm.exports.onExportFinished = { [jobs] outcome in
                jobs.finish(id: id, outcome: outcome)
            }
            vm.exports.exportMedia(
                targets: job.targets,
                to: URL(fileURLWithPath: job.output),
                mediaFormat: job.mediaFormat, quality: job.quality,
                rounds: job.rounds, fade: job.fade, limit: job.limit,
                applyCurrentPerformance: job.applyCurrentPerformance,
                videoSettings: job.videoSettings)
            if vm.exports.exportProgress == nil {
                // The coordinator refused to start (should not happen after
                // the checks above); fail the job instead of hanging queued.
                vm.exports.onExportFinished = nil
                jobs.activeID = nil
                jobs.update(id: id) {
                    $0.state = .failed
                    $0.errors = ["export did not start (another export is in progress)"]
                }
                continue
            }
            while let current = jobs.job(id: id), !current.state.isTerminal {
                refreshExportJobProgress()
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { break }
            }
            vm.exports.onExportFinished = nil
            jobs.activeID = nil
        }
    }

    // MARK: - Target resolution

    private struct ExportResolvedTargets {
        var targets: [ExportTarget]
        var skipped: Int
    }

    private func exportResolveTargets(
        positionals: [String], parsed: ExportParsedArgs
    ) throws -> ExportResolvedTargets {
        let scopeWord = positionals.first
        let rest = Array(positionals.dropFirst())
        let scopeFlag = parsed.flags["scope"]?.lowercased()

        func fromItems(_ items: [PlaylistItem], _ emptyMessage: String) throws
            -> ExportResolvedTargets
        {
            let resolved = ExportTarget.resolve(items: items)
            guard !resolved.targets.isEmpty else {
                throw ControlError.notFound(
                    resolved.skipped > 0
                        ? "\(emptyMessage) (\(resolved.skipped) file(s) missing)"
                        : emptyMessage)
            }
            return ExportResolvedTargets(targets: resolved.targets, skipped: resolved.skipped)
        }
        func fromTrackIDs(_ ids: [String]) throws -> ExportResolvedTargets {
            var items: [PlaylistItem] = []
            for id in ids {
                let flat = id.split(separator: ",").map(String.init).filter { !$0.isEmpty }
                for one in flat { items.append(try track(one).item) }
            }
            guard !items.isEmpty else {
                throw ControlError.invalid("no track id given")
            }
            return try fromItems(items, "track file not found")
        }
        func playlistItems(reference: String) throws -> [PlaylistItem] {
            let summaries = vm.playlistStore.summaries
            var match: PlaylistSummary?
            if let id = UUID(uuidString: reference) {
                match = summaries.first { $0.id == id }
            }
            if match == nil {
                let named = summaries.filter { $0.name == reference }
                let ci =
                    named.isEmpty
                    ? summaries.filter { $0.name.lowercased() == reference.lowercased() }
                    : named
                guard ci.count <= 1 else {
                    throw ControlError.invalid("ambiguous playlist name: \(reference)")
                }
                match = ci.first
            }
            guard let match, let doc = vm.playlistStore.loadDocument(id: match.id) else {
                throw ControlError.notFound("playlist: \(reference)")
            }
            return doc.items
        }

        if let playlistRef = parsed.flags["playlist"]
            ?? (scopeWord == "playlist" ? rest.first : nil)
        {
            return try fromItems(playlistItems(reference: playlistRef), "playlist is empty")
        }
        if let trackRef = parsed.flags["track"] ?? parsed.flags["id"] {
            return try fromTrackIDs([trackRef])
        }

        switch scopeWord ?? scopeFlag {
        case "track":
            guard let id = rest.first else {
                throw ControlError.invalid("usage: export track <id> --output <file>")
            }
            return try fromTrackIDs([id])
        case "tracks":
            return try fromTrackIDs(rest)
        case "current":
            guard let url = vm.songMetadata?.url else {
                throw ControlError.notFound("no current song")
            }
            let title = vm.songTitle ?? url.deletingPathExtension().lastPathComponent
            // Attach the governing queue row by identity
            // (`activeRoutingItemID`), never the first row whose path
            // matches the loaded file: duplicate rows for one file may
            // carry different routings, and only the active row's
            // routing is what is sounding. Stale / different-file ids
            // fall back to a row-less target (legacy by-URL prefs).
            let currentItem = vm.activeRoutingItemID
                .flatMap { id in vm.queueCoordinator.queue.queue.first { $0.id == id } }
                .flatMap { item in
                    BookmarkResolver.resolve(item).url?.standardizedFileURL
                        == url.standardizedFileURL ? item : nil
                }
            return ExportResolvedTargets(
                targets: [ExportTarget(title: title, url: url, item: currentItem)],
                skipped: 0)
        case "queue":
            return try fromItems(vm.queueCoordinator.queue.queue, "queue is empty")
        case "playlist":
            guard let ref = rest.first else {
                throw ControlError.invalid("usage: export playlist <id-or-name> --output <dir>")
            }
            return try fromItems(playlistItems(reference: ref), "playlist is empty")
        case "library":
            return try fromItems(vm.library.entries.map(\.item), "library is empty")
        case nil:
            throw ControlError.invalid(
                "missing scope: track <id> | current | tracks <id>... | queue | playlist <ref> | library"
            )
        default:
            throw ControlError.invalid("unknown export scope: \(scopeWord ?? scopeFlag ?? "")")
        }
    }

    // MARK: - Options

    private struct ExportOptions {
        var format: ExportMediaFormat = .wav
        var quality = ExportQuality.default(for: .wav)
        var rounds = 1
        var fade: Double = 0
        var limit: Double?
        var applyCurrentPerformance = false
        var videoSettings = VideoExportSettings()
    }

    private func exportParseOptions(
        _ parsed: ExportParsedArgs, targetCount: Int
    ) throws -> ExportOptions {
        var options = ExportOptions()
        options.applyCurrentPerformance = targetCount <= 1
        options.videoSettings.accentTheme = VideoAccentTheme(lcdTint: vm.lcdTint)

        if let text = parsed.flags["format"] {
            options.format = try Self.exportFormat(text)
        }
        let format = options.format
        var quality = ExportQuality.default(for: format)

        let videoFlags = [
            "resolution", "background", "background-scale", "background-dim",
            "title", "subtitle", "footer", "accent",
        ]
        let videoBools = parsed.bools.intersection([
            "show-title", "hide-title", "show-badge", "hide-badge",
            "show-standard-badge", "hide-standard-badge", "show-source",
            "hide-source", "show-synth-source", "hide-synth-source",
            "show-spectrum", "hide-spectrum", "no-spectrum",
            "show-progress-bar", "hide-progress-bar",
        ])
        if !format.isVideo,
            let bad = (videoFlags.first { parsed.flags[$0] != nil } ?? videoBools.first)
        {
            throw ControlError.invalid("--\(bad) is only valid with --format mp4")
        }

        if let text = parsed.flags["bit-depth"] {
            let depth = try Self.exportBitDepth(text)
            guard format.supportedBitDepths.contains(depth) else {
                throw ControlError.invalid(
                    "--bit-depth \(text) is not supported for \(format.rawValue) (supported: "
                        + format.supportedBitDepths.map(\.rawValue).joined(separator: ", ") + ")")
            }
            quality.bitDepth = depth
        }
        if let text = parsed.flags["bitrate"] ?? parsed.flags["aac-bitrate"] {
            guard let rate = Int(text), format.supportedBitrates.contains(rate) else {
                throw ControlError.invalid(
                    "--bitrate must be one of \(format.supportedBitrates) for \(format.rawValue)")
            }
            quality.aacBitrateKbps = rate
            if format.isVideo { options.videoSettings.audioBitrateKbps = rate }
        }
        options.quality = quality.normalized(for: format)

        if let text = parsed.flags["rounds"] {
            guard let rounds = Int(text), (1...99).contains(rounds) else {
                throw ControlError.invalid("--rounds must be an integer in 1...99")
            }
            options.rounds = rounds
        }
        if let text = parsed.flags["fade"] {
            guard let fade = Double(text), fade.isFinite, fade >= 0 else {
                throw ControlError.invalid("--fade must be a finite number >= 0")
            }
            options.fade = fade
        }
        if let text = parsed.flags["limit"] {
            guard let limit = Double(text), limit.isFinite, limit >= 0 else {
                throw ControlError.invalid("--limit must be a finite number >= 0 (0 = unlimited)")
            }
            options.limit = limit > 0 ? limit : nil
        }
        if parsed.bools.contains("apply-current-performance")
            || parsed.bools.contains("apply-performance")
        {
            options.applyCurrentPerformance = true
        }
        if parsed.bools.contains("no-apply-current-performance")
            || parsed.bools.contains("no-apply-performance")
        {
            options.applyCurrentPerformance = false
        }

        if format.isVideo {
            var video = options.videoSettings
            if let text = parsed.flags["resolution"] {
                video.resolution = try Self.exportResolution(text)
            }
            if let path = parsed.flags["background"] {
                let url = URL(fileURLWithPath: path)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw ControlError.notFound("background image: \(path)")
                }
                video.backgroundImageURL = url
            }
            if let text = parsed.flags["background-scale"] {
                switch text.lowercased() {
                case "fill": video.backgroundScaleMode = .fill
                case "fit": video.backgroundScaleMode = .fit
                default:
                    throw ControlError.invalid("--background-scale must be fill or fit")
                }
            }
            if let text = parsed.flags["background-dim"] {
                guard let dim = Double(text), dim.isFinite,
                    (0...VideoExportSettings.maxDim).contains(dim)
                else {
                    throw ControlError.invalid(
                        "--background-dim must be in 0...\(VideoExportSettings.maxDim)")
                }
                video.backgroundDimOpacity = dim
            }
            if let text = parsed.flags["title"] { video.customTitle = text }
            if let text = parsed.flags["subtitle"] { video.customSubtitle = text }
            if let text = parsed.flags["footer"] { video.customFooter = text }
            if let text = parsed.flags["accent"] { video.accentTheme = try Self.exportAccent(text) }
            if parsed.bools.contains("show-title") { video.showTitle = true }
            if parsed.bools.contains("hide-title") { video.showTitle = false }
            if parsed.bools.contains("show-badge") || parsed.bools.contains("show-standard-badge") {
                video.showStandardBadge = true
            }
            if parsed.bools.contains("hide-badge") || parsed.bools.contains("hide-standard-badge") {
                video.showStandardBadge = false
            }
            if parsed.bools.contains("show-source") || parsed.bools.contains("show-synth-source") {
                video.showSynthSource = true
            }
            if parsed.bools.contains("hide-source") || parsed.bools.contains("hide-synth-source") {
                video.showSynthSource = false
            }
            if parsed.bools.contains("show-spectrum") { video.showSpectrum = true }
            if parsed.bools.contains("hide-spectrum") || parsed.bools.contains("no-spectrum") {
                video.showSpectrum = false
            }
            if parsed.bools.contains("show-progress-bar") { video.showProgressBar = true }
            if parsed.bools.contains("hide-progress-bar") { video.showProgressBar = false }
            options.videoSettings = video.normalized()
        }
        return options
    }

    // MARK: - Destination (never overwrites)

    private func exportDestination(
        outputPath: String, targets: [ExportTarget], format: ExportMediaFormat
    ) throws -> URL {
        let fm = FileManager.default
        let output = URL(fileURLWithPath: outputPath)
        var isDirectory = ObjCBool(false)
        let exists = fm.fileExists(atPath: output.path, isDirectory: &isDirectory)

        if targets.count == 1, let target = targets.first {
            if exists && isDirectory.boolValue {
                // A folder was given for one song: pick a free file name in it.
                var taken = Set<String>()
                return ExportCoordinator.uniqueBatchURL(
                    in: output, base: sanitizedExportBaseName(target.title),
                    fileExtension: format.fileExtension, taken: &taken)
            }
            if exists {
                throw ControlError.failed("output already exists: \(output.path)")
            }
            var dest = output
            if dest.pathExtension.isEmpty {
                dest = output.appendingPathExtension(format.fileExtension)
            } else if dest.pathExtension.lowercased() != format.fileExtension {
                throw ControlError.invalid(
                    "--output extension .\(dest.pathExtension) does not match --format "
                        + "\(format.rawValue) (.\(format.fileExtension))")
            }
            let parent = dest.deletingLastPathComponent()
            do {
                try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            } catch {
                throw ControlError.failed(
                    "cannot create output directory \(parent.path): \(error.localizedDescription)")
            }
            return dest
        }

        // Batch: output is a directory (created on demand).
        if exists && !isDirectory.boolValue {
            throw ControlError.invalid("batch --output must be a directory: \(output.path)")
        }
        do {
            try fm.createDirectory(at: output, withIntermediateDirectories: true)
        } catch {
            throw ControlError.failed(
                "cannot create output directory \(output.path): \(error.localizedDescription)")
        }
        return output
    }

    // MARK: - Value parsers

    private static func exportFormat(_ text: String) throws -> ExportMediaFormat {
        switch text.lowercased() {
        case "wav", "wave": return .wav
        case "flac": return .flac
        case "m4a", "aac", "m4a-aac", "m4aaac": return .m4aAAC
        case "alac": return .alac
        case "aiff": return .aiff
        case "mp4", "mp4-video", "mp4video", "video": return .mp4Video
        default:
            throw ControlError.invalid(
                "unknown --format \(text) (wav|flac|m4a|alac|aiff|mp4)")
        }
    }

    private static func exportBitDepth(_ text: String) throws -> ExportBitDepth {
        switch text.lowercased() {
        case "16", "bits16", "pcm16": return .bits16
        case "24", "bits24", "pcm24": return .bits24
        case "float", "float32": return .float32
        default:
            throw ControlError.invalid("--bit-depth must be 16, 24, or float")
        }
    }

    private static func exportResolution(_ text: String) throws -> VideoResolution {
        switch text.lowercased() {
        case "1080p", "hd1080", "1920x1080", "1920×1080": return .hd1080
        case "720p", "hd720", "1280x720", "1280×720": return .hd720
        default:
            throw ControlError.invalid("--resolution must be 1080p or 720p")
        }
    }

    private static func exportAccent(_ text: String) throws -> VideoAccentTheme {
        switch text.lowercased() {
        case "lcd-green", "lcdgreen", "green": return .lcdGreen
        case "lcd-amber", "lcdamber", "amber": return .lcdAmber
        case "clean-white", "cleanwhite", "white": return .cleanWhite
        default:
            throw ControlError.invalid("--accent must be lcd-green, lcd-amber, or clean-white")
        }
    }

    // MARK: - Flag parsing

    private struct ExportParsedArgs {
        var positionals: [String] = []
        var flags: [String: String] = [:]
        var bools: Set<String> = []
    }

    private static let exportValueFlags: Set<String> = [
        "output", "format", "bit-depth", "bitrate", "aac-bitrate", "rounds",
        "fade", "limit", "scope", "playlist", "track", "id", "resolution",
        "background", "background-scale", "background-dim", "title",
        "subtitle", "footer", "accent",
    ]

    private static func exportParse(_ tokens: [String]) -> ExportParsedArgs {
        var parsed = ExportParsedArgs()
        var index = tokens.startIndex
        while index < tokens.endIndex {
            let token = tokens[index]
            index += 1
            guard token.hasPrefix("--") else {
                parsed.positionals.append(token)
                continue
            }
            let raw = String(token.dropFirst(2))
            if let eq = raw.firstIndex(of: "=") {
                let key = String(raw[..<eq]).lowercased()
                let value = String(raw[raw.index(after: eq)...])
                if exportValueFlags.contains(key) {
                    parsed.flags[key] = value
                } else if !["false", "0", "no"].contains(value.lowercased()) {
                    parsed.bools.insert(key)
                }
                continue
            }
            let key = raw.lowercased()
            if exportValueFlags.contains(key) {
                if index < tokens.endIndex, !tokens[index].hasPrefix("--") {
                    parsed.flags[key] = tokens[index]
                    index += 1
                } else {
                    parsed.flags[key] = ""
                }
            } else {
                parsed.bools.insert(key)
            }
        }
        return parsed
    }

    private static func exportFlagValue(_ parsed: ExportParsedArgs, _ key: String) throws -> String?
    {
        guard let value = parsed.flags[key] else { return nil }
        guard !value.isEmpty else {
            throw ControlError.invalid("--\(key) requires a value")
        }
        return value
    }
}
