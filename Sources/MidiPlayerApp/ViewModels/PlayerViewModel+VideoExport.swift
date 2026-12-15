// SPDX-License-Identifier: GPL-3.0-or-later
// What the MP4 card says about a song: its detected standard badge and the
// sound source. The current song uses the engine's real, live answers; other
// songs use the background scan's category and the selected backend.

import Foundation
import MidiEngineCore
import MidiEngineKit

extension PlayerViewModel {
    /// Info for one export target. Never touches the engine or disk.
    public func videoSongInfo(for target: ExportTarget) -> VideoSongInfo {
        let normalized = SynthTrackCatalog.normalizedPath(target.url.path)
        let isCurrent =
            songMetadata?.url.map {
                SynthTrackCatalog.normalizedPath($0.path) == normalized
            } ?? false
        // P3: a playlist/global standard wins on the card, like in playback.
        let override: MIDIStandard? =
            isCurrent
            ? effectiveStandardOverride
            : standardOverrideByPath[normalized]
        var info = VideoSongInfo(title: target.title, durationSeconds: 0)
        if isCurrent, let meta = songMetadata {
            info.durationSeconds = meta.durationSeconds ?? 0
            info.standardBadge =
                meta.container == .play5
                ? "PLAY5"
                : (override.map { displayName(for: $0) }
                    ?? VideoSongInfo.badge(for: meta.standards))
            info.synthSource = currentSourceLabel()
            return info
        }
        let detected = synthCategoryByPath[normalized]
        let category =
            detected == .play5
            ? detected
            : (override.map { SynthCategory.parse($0.rawValue) } ?? detected)
        info.standardBadge = (category == nil || category == .unidentified) ? nil : category?.title
        info.synthSource = estimatedSourceLabel(category: category)
        return info
    }

    private func soundFontName() -> String? {
        soundFontReport?.perPort.first?.loadedPaths.first.map {
            URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
        }
    }

    /// Label for one fixed backend: ROM-backed engines show their ROM-set
    /// title, SoundFont engines append the stack name, the rest are plain.
    private func sourceLabel(for id: BackendID) -> String {
        let descriptor = id.descriptor
        if descriptor.usesROMSetTitle { return BackendChoices.mt32Title(self) }
        if descriptor.usesSoundFontStack {
            return [descriptor.displayName, soundFontName()].compactMap { $0 }.joined(
                separator: " · ")
        }
        return descriptor.displayName
    }

    /// What is really sounding now.
    private func currentSourceLabel() -> String? {
        guard let id = activeBackendID else { return backendName }
        return sourceLabel(for: id)
    }

    /// Other songs: a fixed backend is exact; in automatic mode this is an
    /// estimate from the song's category (MT-32 songs use the MT-32 emulator
    /// when ROMs exist, everything else FluidSynth).
    private func estimatedSourceLabel(category: SynthCategory?) -> String? {
        switch backendSelection {
        case .fixed(let id):
            return sourceLabel(for: id)
        case .automatic:
            if category == .play5 { return displayName(for: .opna) }
            if category == .mt32, !romLibrary.inspection.complete.isEmpty {
                return BackendChoices.mt32Title(self)
            }
            return [displayName(for: .fluidsynth), soundFontName()].compactMap { $0 }.joined(
                separator: " · ")
        }
    }
}
