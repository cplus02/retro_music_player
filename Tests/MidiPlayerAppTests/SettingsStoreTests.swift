// SPDX-License-Identifier: GPL-3.0-or-later
// U04: SettingsStore acceptance — defaults, round-trips, and the never-
// persist-drawer rule. Uses an ephemeral suite (scrubbed after each test).

import Foundation
import MidiAudio
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

private struct EphemeralDefaults {
    let name = "midi-player-test-\(UUID().uuidString)"
    var defaults: UserDefaults { UserDefaults(suiteName: name)! }
    func scrub() { UserDefaults.standard.removePersistentDomain(forName: name) }
}

@Suite struct SettingsStoreTests {
    @Test @MainActor func languageRoundTrip() {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let store = SettingsStore(defaults: ephemeral.defaults)
        #expect(store.appLanguage == .system)
        for choice in AppLanguage.allCases.reversed() {
            store.appLanguage = choice
            #expect(SettingsStore(defaults: ephemeral.defaults).appLanguage == choice)
        }
        ephemeral.defaults.set("unknown", forKey: "appLanguage")
        #expect(store.appLanguage == .system)
    }

    @Test @MainActor func defaults() {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let store = SettingsStore(defaults: ephemeral.defaults)
        #expect(store.backendSelection == .automatic)
        #expect(store.sf2Stack.count == 1)
        #expect(store.oplMode == .professional)
        #expect(store.fluidProFXEnabled)
        #expect(store.fluidGeneralUserMappingEnabled)
        #expect(store.fluidSynthOptions == .default)
        #expect(store.sf2Stack[0].hasSuffix("GeneralUser-GS.sf2") || store.sf2Stack[0].isEmpty)
        #expect(store.soundFontEntries.allSatisfy { $0.isEnabled && $0.isBundled })
        #expect(store.perStandardStacks.isEmpty)
        #expect(store.mt32ROMDirectory == nil)
        #expect(store.mt32MachineID == nil)
        #expect(store.trimLeadingSilence)
        #expect(store.lcdTintRaw == "green")
        #expect(!store.showEmptyChannels)
        #expect(!store.showTrackPathOnHover)
        #expect(store.encodingRegion == "auto")
        #expect(!store.automaticallyChecksForUpdates)
        #expect(store.lastSuccessfulUpdateCheckAt == nil)
        #expect(store.updateSnoozedUntil == nil)
        #expect(store.skippedUpdateVersion == nil)
        #expect(store.updateConsecutiveFailures == 0)
        #expect(store.updateNextRetryAt == nil)
    }

    @Test @MainActor func roundTrips() {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let store = SettingsStore(defaults: ephemeral.defaults)
        store.backendSelection = .fixed(.mt32)
        store.sf2Stack = ["/a.sf2", "/b.sf2"]
        store.perStandardStacks = ["gs": ["/gs.sf2"]]
        store.mt32ROMDirectory = URL(fileURLWithPath: "/roms")
        store.mt32MachineID = "cm32l_1_02"
        store.trimLeadingSilence = false
        store.lcdTintRaw = "amber"
        store.showEmptyChannels = true
        store.encodingRegion = "Big5"
        let checkedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let snoozeAt = Date(timeIntervalSince1970: 1_700_086_400)
        let retryAt = Date(timeIntervalSince1970: 1_700_000_900)
        store.automaticallyChecksForUpdates = true
        store.lastSuccessfulUpdateCheckAt = checkedAt
        store.updateSnoozedUntil = snoozeAt
        store.skippedUpdateVersion = "1.1.10"
        store.updateConsecutiveFailures = 2
        store.updateNextRetryAt = retryAt
        let reloaded = SettingsStore(defaults: ephemeral.defaults)
        #expect(reloaded.backendSelection == .fixed(.mt32))
        #expect(reloaded.sf2Stack == ["/a.sf2", "/b.sf2"])
        #expect(reloaded.perStandardStacks == ["gs": ["/gs.sf2"]])
        #expect(reloaded.mt32ROMDirectory?.path == "/roms")
        #expect(reloaded.mt32MachineID == "cm32l_1_02")
        #expect(!reloaded.trimLeadingSilence)
        #expect(reloaded.lcdTintRaw == "amber")
        #expect(reloaded.showEmptyChannels)
        #expect(reloaded.encodingRegion == "Big5")
        #expect(reloaded.automaticallyChecksForUpdates)
        #expect(reloaded.lastSuccessfulUpdateCheckAt == checkedAt)
        #expect(reloaded.updateSnoozedUntil == snoozeAt)
        #expect(reloaded.skippedUpdateVersion == "1.1.10")
        #expect(reloaded.updateConsecutiveFailures == 2)
        #expect(reloaded.updateNextRetryAt == retryAt)
        let profile = reloaded.soundFontProfile()
        #expect(profile.defaultStack.isEmpty)  // missing legacy entries remain visible, but are not sent to the engine
        #expect(reloaded.soundFontEntries.map(\.fallbackPath) == ["/a.sf2", "/b.sf2"])
    }

    @Test @MainActor func showTrackPathOnHoverRoundTrips() {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let store = SettingsStore(defaults: ephemeral.defaults)
        #expect(!store.showTrackPathOnHover)

        store.showTrackPathOnHover = true
        #expect(SettingsStore(defaults: ephemeral.defaults).showTrackPathOnHover)

        store.showTrackPathOnHover = false
        #expect(!SettingsStore(defaults: ephemeral.defaults).showTrackPathOnHover)
    }

    /// The General-page toggle label must load from the compiled catalog in
    /// every interface language, not just exist in the source .xcstrings.
    @Test @MainActor func trackPathHoverLabelLoadsInAllLocales() throws {
        let resources = try #require(Bundle.module.resourceURL)
        var titles = Set<String>()
        for language in ["zh-Hant", "en", "ja"] {
            let bundle = try #require(
                Bundle(url: resources.appendingPathComponent(language + ".lproj")))
            L10n.$bundle.withValue(bundle) {
                let title = L10n.tr("ui.f793bb6770")
                #expect(!title.hasPrefix("ui."), "\(language): missing translation")
                titles.insert(title)
            }
        }
        #expect(titles.count == 3)
    }

    @Test @MainActor func legacyFMKeysAreClearedAtLaunch() {
        // WP3-2a: FM options removed; stored legacy keys are cleared
        // once at launch instead of lingering unread.
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        ephemeral.defaults.set("opl3", forKey: "fmEngine")
        ephemeral.defaults.set(0.4, forKey: "oplSmartClarity")
        ephemeral.defaults.set(false, forKey: "oplHonkyTrim")
        ephemeral.defaults.set(false, forKey: "oplModTremoloTrim")
        _ = SettingsStore(defaults: ephemeral.defaults)
        for key in ["fmEngine", "oplSmartClarity", "oplHonkyTrim", "oplModTremoloTrim"] {
            #expect(ephemeral.defaults.object(forKey: key) == nil)
        }
    }

    @Test @MainActor func invalidBackendFallsBackToAutomatic() {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let store = SettingsStore(defaults: ephemeral.defaults)
        store.backendRaw = "bogus-backend"
        #expect(store.backendSelection == .automatic)
    }

    @Test @MainActor func migratesAndFiltersMovedDisabledAndMissingFonts() throws {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.sf2")
        let moved = directory.appendingPathComponent("moved.sf2")
        let disabled = directory.appendingPathComponent("disabled.sf2")
        try Data([1]).write(to: first)
        try Data([2]).write(to: disabled)
        ephemeral.defaults.set(
            [first.path, disabled.path, directory.appendingPathComponent("missing.sf2").path],
            forKey: "soundFontStack")
        let store = SettingsStore(defaults: ephemeral.defaults)
        var entries = store.soundFontEntries
        #expect(entries.count == 3)
        entries[1].isEnabled = false
        store.soundFontEntries = entries
        #expect(store.isLastUsableSoundFont(entries[0].id, in: entries))
        #expect(!store.isLastUsableSoundFont(entries[1].id, in: entries))
        try FileManager.default.moveItem(at: first, to: moved)
        let paths = store.soundFontProfile().defaultStack
        #expect(paths.count == 1)
        #expect(paths.first.map { URL(fileURLWithPath: $0).lastPathComponent } == "moved.sf2")
        #expect(paths.first.map { FileManager.default.fileExists(atPath: $0) } == true)
        let reloaded = SettingsStore(defaults: ephemeral.defaults)
        #expect(reloaded.soundFontEntries[0].fallbackPath == paths.first)
        #expect(reloaded.soundFontEntries.count == 3)
        #expect(!reloaded.soundFontEntries[1].isEnabled)
    }

    @Test @MainActor func drawerStateIsNeverPersisted() {
        // The drawer key must not even exist: startup always begins closed.
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        _ = SettingsStore(defaults: ephemeral.defaults)
        let keys = ephemeral.defaults.dictionaryRepresentation().keys
        #expect(!keys.contains(where: { $0.localizedCaseInsensitiveContains("drawer") }))
        #expect(!keys.contains(where: { $0.localizedCaseInsensitiveContains("playlist") }))
    }

    /// Observation contract: every persisted setting must invalidate
    /// readers when written, whatever its storage pattern. Pure-computed
    /// UserDefaults properties used to skip tracking entirely, so views
    /// reading them could go stale unless a tracked sibling changed too.
    @Test @MainActor func everySettingInvalidatesOnWrite() {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let store = SettingsStore(defaults: ephemeral.defaults)
        // Pre-warm lazy migrations so getter-side writes don't fire early.
        _ = store.soundFontEntries
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() {
                lock.lock()
                value = true
                lock.unlock()
            }
            func get() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        _ = store.perStandardEntries
        func fired<T>(
            _ name: String, _ keyPath: KeyPath<SettingsStore, T>,
            _ mutate: (SettingsStore) -> Void
        ) {
            let box = FlagBox()
            withObservationTracking {
                _ = store[keyPath: keyPath]
            } onChange: {
                box.set()
            }
            mutate(store)
            #expect(box.get(), "\(name) did not invalidate observers on write")
        }
        // Pattern A (stored + didSet) and B (manual access/withMutation)
        // controls — these tracked correctly before the fix.
        fired("queueAutoSort", \.queueAutoSort) { $0.queueAutoSort = .descending }
        fired("mt32MachineID", \.mt32MachineID) { $0.mt32MachineID = "cm32l" }
        fired("scoreZoom", \.scoreZoom) { $0.scoreZoom = 2.0 }
        // Pattern C (pure computed over UserDefaults) — the fix targets.
        fired("masterGainDB", \.masterGainDB) { $0.masterGainDB = -6 }
        fired("oplMode", \.oplMode) { $0.oplMode = .original }
        fired("fluidProFXEnabled", \.fluidProFXEnabled) { $0.fluidProFXEnabled = false }
        fired("fluidGeneralUserMappingEnabled", \.fluidGeneralUserMappingEnabled) {
            $0.fluidGeneralUserMappingEnabled = false
        }
        fired("encodingRegion", \.encodingRegion) { $0.encodingRegion = "Big5" }
        fired("backendRaw", \.backendRaw) { $0.backendRaw = "mt32" }
        fired("showTrackPathOnHover", \.showTrackPathOnHover) {
            $0.showTrackPathOnHover = true
        }
        fired("recentFilePaths", \.recentFilePaths) { $0.recentFilePaths = ["/a.mid"] }
        fired("standardRaw", \.standardRaw) { $0.standardRaw = "gs" }
        fired("mt32ROMDirectory", \.mt32ROMDirectory) {
            $0.mt32ROMDirectory = URL(fileURLWithPath: "/roms")
        }
        fired("sf2Stack", \.sf2Stack) { $0.sf2Stack = ["/a.sf2"] }
        fired("perStandardStacks", \.perStandardStacks) {
            $0.perStandardStacks = ["gs": ["/g.sf2"]]
        }
        fired("soundFontEntries", \.soundFontEntries) { $0.soundFontEntries = [] }
        fired("perStandardEntries", \.perStandardEntries) { $0.perStandardEntries = [:] }
        fired("mixerSettings", \.mixerSettings) { $0.mixerSettings = MixerSettings() }
        fired("automaticallyChecksForUpdates", \.automaticallyChecksForUpdates) {
            $0.automaticallyChecksForUpdates = true
        }
        fired("lastSuccessfulUpdateCheckAt", \.lastSuccessfulUpdateCheckAt) {
            $0.lastSuccessfulUpdateCheckAt = Date(timeIntervalSince1970: 100)
        }
        fired("updateSnoozedUntil", \.updateSnoozedUntil) {
            $0.updateSnoozedUntil = Date(timeIntervalSince1970: 200)
        }
        fired("skippedUpdateVersion", \.skippedUpdateVersion) {
            $0.skippedUpdateVersion = "1.1.10"
        }
        fired("updateConsecutiveFailures", \.updateConsecutiveFailures) {
            $0.updateConsecutiveFailures = 1
        }
        fired("updateNextRetryAt", \.updateNextRetryAt) {
            $0.updateNextRetryAt = Date(timeIntervalSince1970: 300)
        }
    }

    @Test @MainActor func legacySelectionsMigrateToYmf262() {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let store = SettingsStore(defaults: ephemeral.defaults)
        for legacy in ["adlmidi", "opl3"] {
            ephemeral.defaults.set(legacy, forKey: "backendSelection")
            #expect(store.backendSelection == .fixed(.ymf262))
            // Migration persisted: the stored raw is the new value.
            #expect(ephemeral.defaults.string(forKey: "backendSelection") == "ymf262")
        }
        // "auto" and unknown values resolve to automatic and are
        // left untouched on disk (no migration rewrite).
        for raw in ["auto", "bogus-backend"] {
            ephemeral.defaults.set(raw, forKey: "backendSelection")
            #expect(store.backendSelection == .automatic)
            #expect(ephemeral.defaults.string(forKey: "backendSelection") == raw)
        }
        // Other backends and the new value pass through unchanged.
        for (raw, expected) in [
            ("mt32", BackendSelection.fixed(.mt32)),
            ("ymf262", BackendSelection.fixed(.ymf262)),
        ] {
            ephemeral.defaults.set(raw, forKey: "backendSelection")
            #expect(store.backendSelection == expected)
            #expect(ephemeral.defaults.string(forKey: "backendSelection") == raw)
        }
        // Writing after migration stores the new value, never the legacy one.
        store.backendSelection = .fixed(.ymf262)
        #expect(ephemeral.defaults.string(forKey: "backendSelection") == "ymf262")
        store.backendSelection = .fixed(.mt32)
        #expect(store.backendSelection == .fixed(.mt32))
        store.backendSelection = .automatic
        #expect(store.backendSelection == .automatic)
    }

    @Test @MainActor func oplModeRoundTripsAndDefaultsToProfessional() {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let store = SettingsStore(defaults: ephemeral.defaults)
        #expect(store.oplMode == .professional)
        for mode in OPL3Mode.allCases.reversed() {
            store.oplMode = mode
            #expect(SettingsStore(defaults: ephemeral.defaults).oplMode == mode)
            #expect(ephemeral.defaults.string(forKey: "oplMode") == mode.rawValue)
        }
        // Unknown stored values fall back to the professional default.
        ephemeral.defaults.set("bogus-mode", forKey: "oplMode")
        #expect(store.oplMode == .professional)
    }

    @Test @MainActor func fluidQualityDefaultsToNormalAndRoundTrips() {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let store = SettingsStore(defaults: ephemeral.defaults)
        #expect(store.fluidQuality == .normal)
        #expect(store.fluidSynthOptions.quality == .normal)

        store.fluidQuality = .high
        let reloaded = SettingsStore(defaults: ephemeral.defaults)
        #expect(reloaded.fluidQuality == .high)
        #expect(reloaded.fluidSynthOptions.quality == .high)

        // Unknown stored values fall back to the historical tier.
        ephemeral.defaults.set("bogus", forKey: "fluidQuality")
        #expect(SettingsStore(defaults: ephemeral.defaults).fluidQuality == .normal)
    }

    @Test @MainActor func fluidSynthOptionsDefaultOnAndRoundTrip() {
        let ephemeral = EphemeralDefaults()
        defer { ephemeral.scrub() }
        let store = SettingsStore(defaults: ephemeral.defaults)
        #expect(store.fluidProFXEnabled)
        #expect(store.fluidGeneralUserMappingEnabled)
        #expect(store.fluidSynthOptions == .default)

        // false/true must persist and not revert to true.
        store.fluidProFXEnabled = false
        var reloaded = SettingsStore(defaults: ephemeral.defaults)
        #expect(!reloaded.fluidProFXEnabled)
        #expect(reloaded.fluidGeneralUserMappingEnabled)
        #expect(reloaded.fluidSynthOptions == FluidSynthOptions(proFXEnabled: false, generalUserMappingEnabled: true))

        // true/false must persist and not revert to true.
        store.fluidProFXEnabled = true
        store.fluidGeneralUserMappingEnabled = false
        reloaded = SettingsStore(defaults: ephemeral.defaults)
        #expect(reloaded.fluidProFXEnabled)
        #expect(!reloaded.fluidGeneralUserMappingEnabled)
        #expect(reloaded.fluidSynthOptions == FluidSynthOptions(proFXEnabled: true, generalUserMappingEnabled: false))

        // false/false must persist and not revert to true.
        store.fluidProFXEnabled = false
        store.fluidGeneralUserMappingEnabled = false
        reloaded = SettingsStore(defaults: ephemeral.defaults)
        #expect(!reloaded.fluidProFXEnabled)
        #expect(!reloaded.fluidGeneralUserMappingEnabled)
        #expect(reloaded.fluidSynthOptions == .native)

        // true/true round-trips cleanly.
        store.fluidProFXEnabled = true
        store.fluidGeneralUserMappingEnabled = true
        reloaded = SettingsStore(defaults: ephemeral.defaults)
        #expect(reloaded.fluidProFXEnabled)
        #expect(reloaded.fluidGeneralUserMappingEnabled)
        #expect(reloaded.fluidSynthOptions == .default)
    }

}
