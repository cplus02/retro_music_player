// SPDX-License-Identifier: GPL-3.0-or-later

import MidiAudio
import MidiEngineKit

extension MixerSettings {
    /// Shared mixer v1 band order, also used by the CLI status response.
    public static let bandTitles = [
        "31.25 Hz", "62.5 Hz", "125 Hz", "250 Hz", "500 Hz",
        "1 kHz", "2 kHz", "4 kHz", "8 kHz", "16 kHz",
    ]
}

extension PlayerViewModel {
    public func updateMixerSettings(_ change: (inout MixerSettings) -> Void) {
        var next = mixerSettings
        change(&next)
        next = next.sanitized()
        guard next != mixerSettings else { return }
        mixerSettings = next
        settings.mixerSettings = next
        pushMixerSettings()
    }

    /// Keep one engine update in flight. During a drag, sample the latest
    /// value every 30 ms instead of waiting for the slider to stop moving.
    func pushMixerSettings() {
        guard mixerSettingsTask == nil else { return }
        mixerSettingsTask = Task { [weak self] in
            guard let self else { return }
            defer { self.mixerSettingsTask = nil }
            while true {
                let value = self.mixerSettings
                do { try await self.engine.setMixerSettings(value) } catch { self.report(error) }
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                if self.mixerSettings == value { return }
            }
        }
    }
}
