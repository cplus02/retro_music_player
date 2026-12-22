// SPDX-License-Identifier: GPL-3.0-or-later
// offline WAV exporter — same SequencerEngine + backends + mixer as
// real-time play, driven by fixed windows on a background task (§7.3).
//
// Stateless namespace (one fresh `EngineRenderCore` per export — never the
// live one; MIDIPlayerEngine builds a separate export stack so playback is undisturbed).
// All refusals happen BEFORE any file is created; temp files die on cancel,
// write error, or 4 GiB breach — existing targets stay byte-identical.

import Foundation
import MidiCompat
import MidiEngineCore
import MidiSequencer

/// Export options (MIDIPlayerEngine maps UI/CLI flags into this; rounds fold into
/// `loopMode` upstream — PlaybackClock only enforces infinite-needs-maxSeconds).
/// OfflineExporter adds the live performance state (tempo/transpose/mute/solo), applied
/// to the independent export core after load, before the first render.
public struct ExportOptions: Sendable {
    public var format: WAVFormat
    /// Hard cap in output seconds (tails included); nil = natural end.
    public var maxOutputSeconds: Double?
    /// Effective loop mode for the export (default plays once).
    public var loopMode: LoopMode
    public var overwrite: Bool
    /// Tempo multiplier applied to the export (1.0 = original tempo).
    public var tempoScale: Double
    /// Semitone shift applied to the export (melodic channels only, 0 = none).
    public var transpose: Int8
    /// Muted source channels, packed `sourcePort << 8 | sourceChannel`
    /// (same packing as the live mute sets; unresolvable entries are skipped).
    public var mutedSources: Set<UInt16>
    /// Soloed source channels, same packing (any entry solos its channel).
    public var soloedSources: Set<UInt16>
    /// False exports raw song audio without the listening mixer or its latency.
    public var applySoundStage: Bool
    /// Override the engine snapshot. Standalone exports use mixer defaults when nil.
    public var mixerSettings: MixerSettings?
    /// Processed exports use unity master gain and include crossfeed only on request.
    public var exportHeadphones: Bool
    /// Progress 0...1 on the export thread (exact fraction when capped,
    /// song-time fraction otherwise; MIDIPlayerEngine hops to Main).
    public var progress: (@Sendable (Double) -> Void)?

    public init(
        format: WAVFormat = .pcm16,
        maxOutputSeconds: Double? = nil,
        loopMode: LoopMode = .off,
        overwrite: Bool = false,
        tempoScale: Double = 1.0,
        transpose: Int8 = 0,
        mutedSources: Set<UInt16> = [],
        soloedSources: Set<UInt16> = [],
        applySoundStage: Bool = true,
        mixerSettings: MixerSettings? = nil,
        exportHeadphones: Bool = false,
        progress: (@Sendable (Double) -> Void)? = nil
    ) {
        self.format = format
        self.maxOutputSeconds = maxOutputSeconds
        self.loopMode = loopMode
        self.overwrite = overwrite
        self.tempoScale = tempoScale
        self.transpose = transpose
        self.mutedSources = mutedSources
        self.soloedSources = soloedSources
        self.applySoundStage = applySoundStage
        self.mixerSettings = mixerSettings
        self.exportHeadphones = exportHeadphones
        self.progress = progress
    }
}

public enum OfflineAudioExporter {
    private static let blockFrames = 4096

    /// Resolves one packed source key (`port << 8 | channel`) against the
    /// export routing (same resolution as the live setMute path; dropped
    /// channels resolve to nil and stay silent in the mix by absence).
    private static func exportMute(
        key: UInt16, router: PortRouting, backendCount: Int
    ) -> ChannelMute? {
        let sourcePort = UInt8(key >> 8)
        let sourceChannel = UInt8(key & 0xFF)
        guard let dest = router[sourcePort, sourceChannel],
            Int(dest.backend) < backendCount
        else { return nil }
        return ChannelMute(
            sourcePort: sourcePort, sourceChannel: sourceChannel,
            destBackend: Int(dest.backend), destPort: dest.port,
            destChannel: dest.channel, enabled: true
        )
    }

    /// Renders `payload` to `url` (WAV). Blocking sync loop — MIDIPlayerEngine calls from
    /// a background Task. Throws `CancellationError` (cancelled),
    /// `EngineError.exportFailed` (refused/mixer/write/4 GiB/overwrite).
    public static func export(
        payload: CommitSongPayload,
        to url: URL,
        options: ExportOptions,
        sampleRate: Double = 48_000
    ) throws {
        // Refusals first (no file, not even temp, §9.2):
        if case .infinite = options.loopMode, options.maxOutputSeconds == nil {
            throw EngineError.exportFailed("unbounded infinite loop (set rounds or max seconds)")
        }
        // The WAV header stores both the rounded rate and byte rate as UInt32.
        guard sampleRate.rounded() >= 1,
            sampleRate.rounded() * Double(options.format.bytesPerFrame) <= Double(UInt32.max)
        else {
            throw EngineError.exportFailed("invalid WAV sample rate")
        }
        let maxFrames: Int?
        if let maxSeconds = options.maxOutputSeconds {
            // Finite-positive only, and the seconds→frames product must fit
            // (Double→Int traps on inf/nan/overflow — refuse instead).
            let frames = (maxSeconds * sampleRate).rounded(.down)
            guard maxSeconds > 0, maxSeconds.isFinite, frames < Double(Int.max) else {
                throw EngineError.exportFailed(
                    "max seconds must be finite, positive, and in range"
                )
            }
            maxFrames = Int(frames)
        } else {
            maxFrames = nil
        }
        let totalSeconds = payload.song.prepared.totalSeconds

        let core = EngineRenderCore(
            sampleRate: sampleRate, output: options.applySoundStage ? .processed : .raw
        )
        if options.applySoundStage {
            var settings = options.mixerSettings ?? .init()
            settings.crossfeed = options.exportHeadphones
            core.setMixerStopped(settings)
        }
        guard !core.mixerFailed else {
            throw EngineError.exportFailed("mixer setup failed")
        }
        let audioBackends: [any AudioSynthBackend] = try payload.midiBackends.map { backend in
            guard let audio = backend as? any AudioSynthBackend else {
                throw EngineError.exportFailed("non-synth backend in export payload")
            }
            return audio
        }
        core.loadSongStopped(
            payload.song, backends: audioBackends, engines: payload.engines,
            tracker: payload.tracker, router: payload.router
        )
        _ = core.commands.post(.loopMode(options.loopMode), generation: 0, timeout: 5)
        // OfflineExporter live-state application (independent core, same command
        // vocabulary as the live path; everything drains at the first render
        // block, before .play — the live engine is never touched).
        if options.tempoScale != 1.0 {
            _ = core.commands.post(
                .tempoScale(options.tempoScale), generation: 0, timeout: 5)
        }
        if options.transpose != 0 {
            _ = core.commands.post(
                .transpose(options.transpose), generation: 0, timeout: 5)
        }
        for key in options.mutedSources {
            if let mute = exportMute(
                key: key, router: payload.router,
                backendCount: audioBackends.count)
            {
                _ = core.commands.post(.mute(mute), generation: 0, timeout: 5)
            }
        }
        for key in options.soloedSources {
            if let solo = exportMute(
                key: key, router: payload.router,
                backendCount: audioBackends.count)
            {
                _ = core.commands.post(.solo(solo), generation: 0, timeout: 5)
            }
        }
        _ = core.commands.post(.play, generation: 0, timeout: 5)
        // MT-32 fold freezes (§6.4): no transport monitor exists offline, so
        // the loop polls the drain itself and posts the resume (once per
        // freeze — the flag resets when the freeze lifts).
        var resumePosted = false

        let tempURL = url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).tmp.\(UUID().uuidString)"
        )
        let writer = try WAVWriter(
            url: tempURL, sampleRate: sampleRate, format: options.format
        )
        var left = [Float](repeating: 0, count: blockFrames)
        var right = [Float](repeating: 0, count: blockFrames)
        var latencyRemaining = core.limiterLatencyFrames
        var framesOut = 0
        do {
            exportLoop: while true {
                try Task.checkCancellation()
                let update = left.withUnsafeMutableBufferPointer { lp in
                    right.withUnsafeMutableBufferPointer { rp in
                        core.render(
                            intoLeft: lp.baseAddress!, intoRight: rp.baseAddress!,
                            frameCount: blockFrames
                        )
                    }
                }
                guard !core.mixerFailed else {
                    throw EngineError.exportFailed("mixer render or drain failed")
                }
                let valid = core.renderedFrames
                guard (0...blockFrames).contains(valid), valid > 0 || update?.reachedEnd == true else {
                    throw EngineError.exportFailed("invalid render frame count")
                }
                if let update, update.awaitingPacing {
                    // Frozen pacing fold: muted zeros are the honest output
                    // (realtime matches). Resume once drained.
                    if !resumePosted,
                        audioBackends.allSatisfy({ ($0 as? any PacingBackend)?.isDrained ?? true })
                    {
                        _ = core.commands.post(
                            .resumeFromPacing, generation: 0, timeout: 5
                        )
                        resumePosted = true
                    }
                } else {
                    resumePosted = false
                }
                // The core includes its drain in the valid prefix, even on reachedEnd.
                // Discard only the initial delay; the cap counts actual WAV frames.
                let skip = min(latencyRemaining, valid)
                latencyRemaining -= skip
                var frames = valid - skip
                if let maxFrames { frames = min(frames, maxFrames - framesOut) }
                if frames > 0 {
                    try left.withUnsafeBufferPointer { lp in
                        try right.withUnsafeBufferPointer { rp in
                            try writer.writeFrames(
                                left: lp.baseAddress! + skip, right: rp.baseAddress! + skip,
                                count: frames
                            )
                        }
                    }
                    framesOut += frames
                }
                reportProgress(
                    options.progress, framesOut: framesOut, maxFrames: maxFrames,
                    totalSeconds: totalSeconds, core: core
                )
                if let update, update.reachedEnd { break exportLoop }
                if let maxFrames, framesOut >= maxFrames { break exportLoop }
            }
            _ = try writer.finalize()
        } catch {
            writer.abandon()
            throw error
        }
        // Atomic publish: same-directory replacement is one atomic step (the
        // old file is never observably absent, unlike remove-then-move);
        // without overwrite the plain move still refuses existing targets.
        do {
            if options.overwrite,
                FileManager.default.fileExists(atPath: url.path)
            {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw EngineError.exportFailed("publish: \(error.localizedDescription)")
        }
        options.progress?(1.0)
    }

    private static func reportProgress(
        _ callback: (@Sendable (Double) -> Void)?,
        framesOut: Int, maxFrames: Int?, totalSeconds: Double,
        core: EngineRenderCore
    ) {
        guard let callback else { return }
        if let maxFrames, maxFrames > 0 {
            callback(min(1.0, Double(framesOut) / Double(maxFrames)))
        } else if totalSeconds > 0 {
            callback(min(1.0, core.currentPosition().songSeconds / totalSeconds))
        } else {
            callback(0)
        }
    }

}
