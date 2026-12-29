// SPDX-License-Identifier: GPL-3.0-or-later
// Loudness balance: apply a cached per-song LUFS, measure missing songs while
// they play, and store the result for later plays.
//
// No analysis pass on load: the first play of a song runs at its natural level
// while the background meter accumulates the live mix; the value applies from
// the next play (or the next seek after the song ends). Measurement is one
// memcpy per frame in the render callback plus a task that drains it every
// 250 ms.

import Foundation
import MidiAudio
import MidiEngineKit

@MainActor
final class LoudnessBalanceRunner {
    private let store = LoudnessBalanceStore.shared
    private var meter: LoudnessMeter?
    private var drainTask: Task<Void, Never>?
    private var capturedSeconds: Double = 0
    private var pendingURL: URL?
    private var pendingDuration: Double = 0

    /// Called after a song loads. Applies a cached value immediately, or starts
    /// measuring (without touching the current level).
    func songDidLoad(
        url: URL, enabled: Bool, duration: Double, engine: MIDIPlayerEngine
    ) async {
        await finish(engine: engine)
        pendingURL = url
        pendingDuration = duration
        capturedSeconds = 0
        guard enabled else {
            await engine.setTrackLoudness(nil)
            await engine.setLoudnessCaptureEnabled(false)
            return
        }
        if let record = await store.record(for: url) {
            await engine.setTrackLoudness(record.lufs)
            await engine.setLoudnessCaptureEnabled(false)
            return
        }
        // Unknown song: keep the unmodified level and measure while it plays.
        await engine.setTrackLoudness(nil)
        guard let meter = LoudnessMeter() else { return }
        self.meter = meter
        await engine.setLoudnessCaptureEnabled(true)
        let capture = await engine.loudnessCapture
        drainTask?.cancel()
        drainTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                let frames = meter.add(capture)
                if frames > 0 {
                    self.capturedSeconds += Double(frames) / 48_000
                }
            }
        }
    }

    /// Stops measuring and stores the record when enough of the song was heard.
    func finish(engine: MIDIPlayerEngine) async {
        drainTask?.cancel()
        drainTask = nil
        await engine.setLoudnessCaptureEnabled(false)
        guard let meter, let url = pendingURL else {
            self.meter = nil
            return
        }
        // Drain whatever is still queued before reading.
        let capture = await engine.loudnessCapture
        _ = meter.add(capture)
        let measured = meter.read()
        self.meter = nil
        pendingURL = nil
        // Only trust a near-complete listen (90% of the song, or 60 s for
        // songs whose duration is unknown).
        let required = pendingDuration > 0 ? pendingDuration * 0.9 : 60
        if let measured, capturedSeconds >= required {
            await store.store(
                LoudnessRecord(lufs: measured, seconds: capturedSeconds), for: url)
        }
        capturedSeconds = 0
    }

    /// Clears the applied track gain (setting turned off).
    func disable(engine: MIDIPlayerEngine) async {
        await finish(engine: engine)
        await engine.setTrackLoudness(nil)
    }
}
