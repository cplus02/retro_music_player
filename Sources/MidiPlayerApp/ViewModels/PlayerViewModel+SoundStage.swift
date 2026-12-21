// SPDX-License-Identifier: GPL-3.0-or-later
// 「音色與音場」 state, persistence and hand-off to the engine.

import Foundation
import MidiAudio
import MidiEngineKit

extension PlayerViewModel {
    /// Applies the persisted settings once at start. The default (原音, stage
    /// off) is never sent, so a fresh install leaves the audio path untouched.
    func restoreSoundStage() {
        guard soundStage != SoundStageSettings() else { return }
        pushSoundStage(soundStage, delay: .zero)
    }

    /// Single entry point for every control. Updates the visible state and the
    /// stored copy at once; the engine gets the latest value after a short
    /// coalescing delay (a slider drag sends a handful of snapshots, not one
    /// per pixel). The engine validates everything (finite, in range) before
    /// it reaches the audio thread.
    public func updateSoundStage(_ change: (inout SoundStageSettings) -> Void) {
        var next = soundStage
        change(&next)
        guard next != soundStage else { return }
        soundStage = next
        settings.soundStage = next
        pushSoundStage(next, delay: .milliseconds(30))
    }

    /// Session-only variant for external control (CLI): updates the
    /// visible state and pushes to the engine exactly like
    /// `updateSoundStage`, but never writes `settings.soundStage`, so
    /// nothing is persisted and a relaunch restores the saved values.
    public func updateSoundStageImmediate(_ change: (inout SoundStageSettings) -> Void) {
        var next = soundStage
        change(&next)
        guard next != soundStage else { return }
        soundStage = next
        pushSoundStage(next, delay: .milliseconds(30))
    }

    /// Drops every immediate (session-only) override and returns the
    /// stage to the persisted settings values.
    public func resetSoundStageToSettings() {
        let saved = settings.soundStage
        guard saved != soundStage else { return }
        soundStage = saved
        pushSoundStage(saved, delay: .zero)
    }

    private func pushSoundStage(_ value: SoundStageSettings, delay: Duration) {
        soundStageTask?.cancel()
        soundStageTask = Task { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            do { try await self.engine.setSoundStage(value) } catch { self.report(error) }
        }
    }

    /// Whether the synth backend of the loaded song can lower its own reverb
    /// (only FluidSynth today). Unknown (no song yet) counts as supported so the
    /// notice only appears when a different backend is really active.
    public var songReverbAdjustable: Bool {
        guard let id = activeBackendID else { return true }
        return id.descriptor.canLowerOwnReverb
    }
}
