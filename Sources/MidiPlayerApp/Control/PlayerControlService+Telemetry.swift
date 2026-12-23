// SPDX-License-Identifier: GPL-3.0-or-later
// `telemetry` IPC command: the full `status` object plus the live GUI
// state the terminal dashboard renders (spectrum FFT, per-channel
// meters, nearby piano-roll notes, BPM/voices and playback modes).
// Read-only; `status` itself is unchanged.

import Foundation

extension PlayerControlService {
    /// One FFT tap step while no window drives the analyzer, so the
    /// spectrum stays real even when every GUI window is inactive.
    private func spectrumLevels(playing: Bool) -> [Double] {
        if playing, !vm.uiActive, !vm.miniPlayerUIActive {
            vm.analyzer.analyzeOnce()
        }
        return vm.analyzer.frame.cells.map {
            Double(min(max($0, 0), 16)) / 16
        }
    }

    /// Channel rows with peaks/volume/pan clamped to the wire ranges.
    private func telemetryChannels() -> [[String: Any]] {
        channelRows(forMonitor: true).map { row in
            var row = row
            for key in ["peakL", "peakR"] {
                let value = row[key] as? Double ?? 0
                row[key] = value.isFinite ? min(max(value, 0), 1) : 0
            }
            for key in ["volume", "pan"] {
                let value = row[key] as? Int ?? 0
                row[key] = min(max(value, 0), 127)
            }
            return row
        }
    }

    /// Notes and bar lines from one second behind to seven seconds ahead.
    /// Measure buckets bound the scan to nearby measures (plus one
    /// preceding measure so notes held across the window edge appear);
    /// the whole score is never walked per poll.
    private func addRoll(to dict: inout [String: Any], center: Double) {
        dict["notes"] = []
        let center = center.isFinite ? max(center, 0) : 0
        guard
            let snapshot = vm.scoreSnapshot,
            let segment = snapshot.segments.first(where: { $0.index == vm.position.segment }),
            !segment.timeline.notesByMeasure.isEmpty
        else { return }
        let showEmpty = vm.settings.showEmptyChannels
        dict["rollParts"] = segment.timeline.parts.compactMap { part -> [String: Int]? in
            guard showEmpty || part.noteCount > 0 else { return nil }
            return [
                "port": Int(part.destPort) + 1, "channel": Int(part.destChannel) + 1,
                "lowPitch": Int(part.lowPitch), "highPitch": Int(part.highPitch),
            ]
        }
        // Measure seconds are absolute (segment offset included); note
        // spans are segment-local, so shift by the segment offset.
        let offset = segment.measures.first?.seconds ?? 0
        let window = (center - 1)...(center + 7)
        let loLocal = window.lowerBound - offset
        let hiLocal = window.upperBound - offset
        let measures = segment.measures
        func firstMeasureAfter(_ seconds: Double) -> Int {
            var lo = 0
            var hi = measures.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if measures[mid].seconds <= seconds { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        let first = max(0, firstMeasureAfter(window.lowerBound) - 1)
        let end = firstMeasureAfter(window.upperBound)
        dict["barSeconds"] = measures[first..<end].map(\.seconds)
        let lastMeasure = min(max(end - 1, 0), segment.timeline.notesByMeasure.count - 1)
        let firstMeasure = min(max(first - 1, 0), lastMeasure)
        var rows: [[String: Any]] = []
        for measure in firstMeasure...lastMeasure {
            for note in segment.timeline.notesByMeasure[measure]
            where note.endSeconds >= loLocal && note.startSeconds <= hiLocal {
                rows.append([
                    "port": Int(note.destPort) + 1,
                    "channel": Int(note.destChannel) + 1,
                    "pitch": Int(note.pitch),
                    "start": note.startSeconds + offset,
                    "end": note.endSeconds + offset,
                ])
            }
        }
        dict["notes"] = rows
    }

    func telemetryDict() async -> [String: Any] {
        var dict = await statusDict()
        let lcd = RetroLCDFormatting.lines(vm.retroLCDInput)
        let title = vm.hasSong ? lcd.title : "RETRO MUSIC PLAYER"
        if terminalLCD?.title != title {
            terminalLCD = (title, LCDDotRun.terminalRows(title))
        }
        dict["lcdTitle"] = title
        dict["lcdDots"] = terminalLCD?.rows ?? []
        dict["lcdSource"] = lcd.source ?? ""
        dict["lcdStandard"] = lcd.standard
        let playing = dict["isPlaying"] as? Bool == true
        let rawScore = vm.scoreSeconds(at: Date())
        let score = rawScore.isFinite ? max(rawScore, 0) : 0
        let bpm = vm.currentBPM ?? 0
        var voices = 0
        for snap in vm.channels.values {
            voices += snap.activeMaskLo.nonzeroBitCount + snap.activeMaskHi.nonzeroBitCount
        }
        dict["spectrum"] = spectrumLevels(playing: playing)
        dict["spectrumPeaks"] = vm.analyzer.frame.peaks.map {
            Double($0) / Double(SpectrumDSP.cellsPerBand)
        }
        dict["channels"] = telemetryChannels()
        addRoll(to: &dict, center: score)
        dict["scoreSeconds"] = score
        dict["bpm"] = bpm.isFinite ? bpm : 0
        dict["voices"] = voices
        dict["soundStageEnabled"] = vm.mixerEffectsActive
        dict["customTimbre"] =
            (vm.songMetadata?.mt32CustomTimbres ?? false) && vm.activeBackendID == .mt32
        dict["mt32CustomTimbres"] = vm.songMetadata?.mt32CustomTimbres ?? false
        dict["queueRevision"] = vm.queueCoordinator.queue.revision
        dict["libraryRevision"] = vm.library.revision
        dict["playlistRevision"] = vm.playlistStore.revision
        dict["shuffleEnabled"] = vm.queueCoordinator.queue.shuffleEnabled
        dict["repeatMode"] = vm.queueCoordinator.queue.repeatMode.rawValue
        dict["shortTrackSkip"] = shortSkipState()
        return dict
    }
}
