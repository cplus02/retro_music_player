// SPDX-License-Identifier: GPL-3.0-or-later
// SoundFont stack editing extracted from the view model: the default and
// per-standard stacks, the debounced apply-to-engine flow and its
// rollback state. The view model only supplies the engine/settings and a
// backend-changing probe; this coordinator never holds the view model.

import Foundation
import MidiEngineKit

@MainActor
@Observable
public final class SoundFontEditor {
    public var soundFontDefault: [SoundFontEntry]
    public var soundFontOverrides: [String: [SoundFontEntry]]
    public internal(set) var soundFontApplying = false
    public internal(set) var soundFontReport: ActiveSoundFontReport?
    private var soundFontCommitted: [SoundFontEntry]
    private var soundFontOverridesCommitted: [String: [SoundFontEntry]]
    private var soundFontRevision = 0
    private var soundFontTask: Task<Void, Never>?

    let engine: MIDIPlayerEngine
    let settings: SettingsStore
    let toasts: ToastCenter
    var isBackendChanging: () -> Bool = { false }

    init(
        engine: MIDIPlayerEngine, settings: SettingsStore, toasts: ToastCenter
    ) {
        self.engine = engine
        self.settings = settings
        self.toasts = toasts
        let initial = settings.soundFontEntries
        let initialOverrides = settings.perStandardEntries
        soundFontDefault = initial
        soundFontOverrides = initialOverrides
        soundFontCommitted = initial
        soundFontOverridesCommitted = initialOverrides
    }

    public func importSoundFonts(_ urls: [URL], target: String) async {
        do {
            for url in urls {
                guard SoundFontFile.extensions.contains(url.pathExtension.lowercased()) else {
                    throw EngineError.fileReadFailed(L10n.tr("ui.0fd23c2183"))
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
                    toasts.enqueue(L10n.tr("ui.7928d74382", "\(url.lastPathComponent)"))
                } else {
                    list.append(SoundFontEntry(url: url, isEnabled: false))
                }
            }
            if target == "default" { defaults = list } else { overrides[target] = list }
            editSoundFonts(defaultStack: defaults, overrides: overrides)
        } catch { toasts.enqueue(L10n.tr("ui.9d1e951f57", "\(error.localizedDescription)")) }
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
                while isBackendChanging() {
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
                toasts.enqueue(L10n.tr("ui.34dc4c95ee"))
            } catch {
                guard let self, revision == soundFontRevision else { return }
                soundFontDefault = soundFontCommitted
                soundFontOverrides = soundFontOverridesCommitted
                settings.soundFontEntries = soundFontCommitted
                settings.perStandardEntries = soundFontOverridesCommitted
                soundFontApplying = false
                if !(error is CancellationError) {
                    toasts.enqueue(L10n.tr("ui.6dfa18b65e", "\(error.localizedDescription)"))
                }
            }
        }
    }

    func waitForSoundFontEdits() async {
        while let task = soundFontTask {
            let revision = soundFontRevision
            await task.value
            if revision == soundFontRevision { return }
        }
    }
}
