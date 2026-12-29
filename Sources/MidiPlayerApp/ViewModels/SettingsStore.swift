// SPDX-License-Identifier: GPL-3.0-or-later
// persisted user preferences (UserDefaults, write-through: every change
// applies immediately and persists — no Apply button, p.6). Never persists
// the Playlist drawer state (pinned by test).

import Foundation
import MidiAudio
import MidiEngineKit

/// SoundFont container extensions accepted by importers and panels.
enum SoundFontFile {
    static let extensions = ["sf2", "sf3", "dls"]
}

public struct SoundFontEntry: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var displayName: String
    public var bookmark: Data?
    public var fallbackPath: String
    public var isEnabled: Bool
    public var isBundled: Bool

    public init(id: UUID = UUID(), url: URL, isEnabled: Bool = true, isBundled: Bool = false) {
        self.id = id
        self.displayName = url.lastPathComponent
        self.bookmark = try? BookmarkResolver.makeBookmark(for: url)
        self.fallbackPath = url.path
        self.isEnabled = isEnabled
        self.isBundled = isBundled
    }
}

/// 待播清單「新增檔案後自動排序」模式（預設 A → Z）。
public enum QueueAutoSort: String, Sendable, CaseIterable {
    case ascending, descending, off
}

@MainActor
@Observable
public final class SettingsStore {
    private let defaults: UserDefaults
    private enum Key {
        static let backend = "backendSelection"
        static let sf2Stack = "soundFontStack"
        static let oplBankPath = "oplBankPath"
        static let oplBankBookmark = "oplBankBookmark"
        static let oplMode = "oplMode"
        static let fluidProFXEnabled = "fluidProFXEnabled"
        static let fluidGeneralUserMappingEnabled = "fluidGeneralUserMappingEnabled"
        static let fluidQuality = "fluidQuality"
        static let loudnessBalance = "loudnessBalanceEnabled"
        static let perStandard = "perStandardStacks"
        static let structuredStack = "soundFontEntriesV2"
        static let structuredPerStandard = "perStandardEntriesV2"
        static let mt32ROMDir = "mt32ROMDirectory"
        static let mt32Machine = "mt32MachineID"
        static let trimLeading = "trimLeadingSilence"
        static let backendMismatchHint = "backendMismatchHintEnabled"
        static let appLanguage = "appLanguage"
        static let lcdTint = "lcdTint"
        static let showEmptyChannels = "showEmptyChannels"
        static let showTrackPathOnHover = "showTrackPathOnHover"
        static let encodingRegion = "encodingRegion"
        static let scoreZoom = "scoreZoom"
        static let queueAutoSort = "queueAutoSort"
        static let queueColumnVisible = "queueColumnVisible"
        static let queueColumnWidth = "queueColumnWidth"
        static let mixerSettings = "mixerSettingsV1"
        static let updateAutoCheck = "updateAutoCheckEnabled"
        static let updateLastSuccessAt = "updateLastSuccessAt"
        static let updateSnoozedUntil = "updateSnoozedUntil"
        static let updateSkippedVersion = "updateSkippedVersion"
        static let updateConsecutiveFailures = "updateConsecutiveFailures"
        static let updateNextRetryAt = "updateNextRetryAt"
        static let shortTrackSkip = "shortTrackSkip"
    }

    /// Production uses `.standard`; tests inject an ephemeral suite.
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // WP3-2a: FM options removed; clear legacy keys once at launch.
        for key in ["fmEngine", "oplSmartClarity", "oplHonkyTrim", "oplModTremoloTrim"] {
            defaults.removeObject(forKey: key)
        }
        queueAutoSort =
            QueueAutoSort(rawValue: defaults.string(forKey: Key.queueAutoSort) ?? "") ?? .ascending
    }

    /// Stored (not computed) so SwiftUI menus that show it refresh on change.
    public var queueAutoSort: QueueAutoSort = .ascending {
        didSet { defaults.set(queueAutoSort.rawValue, forKey: Key.queueAutoSort) }
    }

    /// "auto" or a BackendID raw value.
    public var backendRaw: String {
        get {
            access(keyPath: \.backendRaw)
            return defaults.string(forKey: Key.backend) ?? "auto"
        }
        set {
            withMutation(keyPath: \.backendRaw) {
                defaults.set(newValue, forKey: Key.backend)
            }
        }
    }

    public var backendSelection: BackendSelection {
        get {
            let raw = backendRaw
            // WP3-2b migration: must run on the raw string before
            // BackendID(rawValue:) — the legacy FM cases no longer
            // exist, so decoding first would silently drop those
            // users back to automatic. Persist the new value so the
            // migration happens exactly once.
            if raw == "adlmidi" || raw == "opl3" {
                defaults.set(BackendID.ymf262.rawValue, forKey: Key.backend)
                return .fixed(.ymf262)
            }
            guard raw != "auto", let id = BackendID(rawValue: raw) else {
                return .automatic
            }
            return .fixed(id)
        }
        set {
            switch newValue {
            case .automatic: backendRaw = "auto"
            case .fixed(let id): backendRaw = id.rawValue
            }
        }
    }

    /// User-selected WOPL bank for ymf262 (nil = bundled DMXOPL3).
    /// The plain path is the fallback; the bookmark (when present) is
    /// resolved first so a moved file still loads when possible.
    public var oplBankPath: String? {
        get {
            access(keyPath: \.oplBankPath)
            return defaults.string(forKey: Key.oplBankPath)
        }
        set {
            withMutation(keyPath: \.oplBankPath) {
                if let newValue {
                    defaults.set(newValue, forKey: Key.oplBankPath)
                } else {
                    defaults.removeObject(forKey: Key.oplBankPath)
                }
            }
        }
    }

    public var oplBankBookmark: Data? {
        get {
            access(keyPath: \.oplBankBookmark)
            return defaults.data(forKey: Key.oplBankBookmark)
        }
        set {
            withMutation(keyPath: \.oplBankBookmark) {
                if let newValue {
                    defaults.set(newValue, forKey: Key.oplBankBookmark)
                } else {
                    defaults.removeObject(forKey: Key.oplBankBookmark)
                }
            }
        }
    }

    /// Bookmark-resolved path when available, else the stored path.
    public var resolvedOplBankPath: String? {
        if let data = oplBankBookmark, !data.isEmpty {
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: data, options: [], relativeTo: nil,
                bookmarkDataIsStale: &stale)
            {
                return url.path
            }
        }
        return oplBankPath
    }

    /// FM/OPL3 synthesis mode (`.original` = single-chip ymfmidi,
    /// `.professional` = multi-chip enhanced; default `.professional`).
    public var oplMode: OPL3Mode {
        get {
            access(keyPath: \.oplMode)
            return OPL3Mode(rawValue: defaults.string(forKey: Key.oplMode) ?? "")
                ?? .professional
        }
        set {
            withMutation(keyPath: \.oplMode) {
                defaults.set(newValue.rawValue, forKey: Key.oplMode)
            }
        }
    }

    /// ProFX DSP effects (GS/XG system & insertion effects, Plate/Delay reverb,
    /// per-key drum parameters). Defaults to `true`.
    public var fluidProFXEnabled: Bool {
        get {
            access(keyPath: \.fluidProFXEnabled)
            return defaults.object(forKey: Key.fluidProFXEnabled) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.fluidProFXEnabled) {
                defaults.set(newValue, forKey: Key.fluidProFXEnabled)
            }
        }
    }

    /// GeneralUser GS-specific voice variation tables, virtual SFX recipes,
    /// and XG drum-key mapping. Defaults to `true`.
    public var fluidGeneralUserMappingEnabled: Bool {
        get {
            access(keyPath: \.fluidGeneralUserMappingEnabled)
            return defaults.object(forKey: Key.fluidGeneralUserMappingEnabled) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.fluidGeneralUserMappingEnabled) {
                defaults.set(newValue, forKey: Key.fluidGeneralUserMappingEnabled)
            }
        }
    }

    /// FluidSynth sound-quality tier. `.normal` (default) keeps the historical
    /// 4th-order interpolation; `.high` uses the 17th-order windowed sinc.
    public var fluidQuality: FluidSynthQuality {
        get {
            access(keyPath: \.fluidQuality)
            return FluidSynthQuality(rawValue: defaults.string(forKey: Key.fluidQuality) ?? "")
                ?? .normal
        }
        set {
            withMutation(keyPath: \.fluidQuality) {
                defaults.set(newValue.rawValue, forKey: Key.fluidQuality)
            }
        }
    }

    /// Per-song loudness balance (SharedMixer track gain towards −27 LUFS).
    /// Default off: it changes the relative level of songs.
    public var loudnessBalanceEnabled: Bool {
        get {
            access(keyPath: \.loudnessBalanceEnabled)
            return defaults.object(forKey: Key.loudnessBalance) as? Bool ?? false
        }
        set {
            withMutation(keyPath: \.loudnessBalanceEnabled) {
                defaults.set(newValue, forKey: Key.loudnessBalance)
            }
        }
    }

    public var fluidSynthOptions: FluidSynthOptions {
        FluidSynthOptions(
            proFXEnabled: fluidProFXEnabled,
            generalUserMappingEnabled: fluidGeneralUserMappingEnabled,
            quality: fluidQuality
        )
    }

    public var sf2Stack: [String] {
        get {
            access(keyPath: \.sf2Stack)
            return defaults.stringArray(forKey: Key.sf2Stack) ?? [Self.bundledGUPath()]
        }
        set {
            withMutation(keyPath: \.sf2Stack) {
                defaults.set(newValue, forKey: Key.sf2Stack)
            }
        }
    }

    /// Per-standard stacks keyed by MIDIStandard raw value.
    public var perStandardStacks: [String: [String]] {
        get {
            access(keyPath: \.perStandardStacks)
            return (defaults.dictionary(forKey: Key.perStandard) as? [String: [String]]) ?? [:]
        }
        set {
            withMutation(keyPath: \.perStandardStacks) {
                defaults.set(newValue, forKey: Key.perStandard)
            }
        }
    }

    /// Legacy paths are retained until both structured values have been saved.
    public var soundFontEntries: [SoundFontEntry] {
        get {
            access(keyPath: \.soundFontEntries)
            if let data = defaults.data(forKey: Key.structuredStack),
                let entries = try? JSONDecoder().decode([SoundFontEntry].self, from: data)
            {
                return entries
            }
            let bundled = Self.bundledGUPath()
            let entries = sf2Stack.filter { !$0.isEmpty }.map { path in
                let url = URL(fileURLWithPath: path)
                let bundledURL = URL(fileURLWithPath: bundled)
                let isBundled =
                    !bundled.isEmpty
                    && url.resolvingSymlinksInPath().standardizedFileURL
                        == bundledURL.resolvingSymlinksInPath().standardizedFileURL
                return SoundFontEntry(url: url, isBundled: isBundled)
            }
            // Legacy migration writes straight to defaults: mutating
            // through the setter here would fire observers mid-read.
            if let migrated = try? JSONEncoder().encode(entries) {
                defaults.set(migrated, forKey: Key.structuredStack)
            }
            return entries
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                withMutation(keyPath: \.soundFontEntries) {
                    defaults.set(data, forKey: Key.structuredStack)
                }
            }
        }
    }

    public var perStandardEntries: [String: [SoundFontEntry]] {
        get {
            access(keyPath: \.perStandardEntries)
            if let data = defaults.data(forKey: Key.structuredPerStandard),
                let entries = try? JSONDecoder().decode([String: [SoundFontEntry]].self, from: data)
            {
                return entries
            }
            let entries = perStandardStacks.mapValues {
                $0.map { SoundFontEntry(url: URL(fileURLWithPath: $0)) }
            }
            // Legacy migration writes straight to defaults: mutating
            // through the setter here would fire observers mid-read.
            if let migrated = try? JSONEncoder().encode(entries) {
                defaults.set(migrated, forKey: Key.structuredPerStandard)
            }
            return entries
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                withMutation(keyPath: \.perStandardEntries) {
                    defaults.set(data, forKey: Key.structuredPerStandard)
                }
            }
        }
    }

    /// Resolve bookmark first, then fallback; update stale paths without dropping missing entries.
    public func resolveSoundFont(_ entry: inout SoundFontEntry) -> URL? {
        if entry.isBundled {
            let path = Self.bundledGUPath()
            if !path.isEmpty {
                entry.fallbackPath = path
                return URL(fileURLWithPath: path)
            }
        }
        var stale = false
        var resolved: URL?
        if let bookmark = entry.bookmark {
            resolved = try? URL(
                resolvingBookmarkData: bookmark,
                options: BookmarkResolver.isSandboxed ? .withSecurityScope : [],
                relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        func isFile(_ path: String) -> Bool {
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &directory)
                && !directory.boolValue
        }
        if let url = resolved, isFile(url.path) {
            if stale || entry.fallbackPath != url.path {
                entry.bookmark = try? BookmarkResolver.makeBookmark(for: url)
                entry.fallbackPath = url.path
                entry.displayName = url.lastPathComponent
            }
            return url
        }
        guard !entry.fallbackPath.isEmpty, isFile(entry.fallbackPath) else { return nil }
        let url = URL(fileURLWithPath: entry.fallbackPath)
        entry.bookmark = try? BookmarkResolver.makeBookmark(for: url)
        return url
    }

    public func isLastUsableSoundFont(_ id: UUID, in entries: [SoundFontEntry]) -> Bool {
        let usable = entries.filter { item in
            var copy = item
            return item.isEnabled && resolveSoundFont(&copy) != nil
        }
        return usable.count == 1 && usable[0].id == id
    }

    /// The sole conversion used for initial setup and every runtime reapply.
    public func soundFontProfile() -> SoundFontProfile {
        func paths(_ entries: inout [SoundFontEntry]) -> [String] {
            entries.indices.compactMap { index in
                guard entries[index].isEnabled else { return nil }
                return resolveSoundFont(&entries[index])?.path
            }
        }
        var defaultsEntries = soundFontEntries
        let defaultStack = paths(&defaultsEntries)
        soundFontEntries = defaultsEntries
        var overrides = perStandardEntries
        var perStandard: [MIDIStandard: [String]] = [:]
        for key in Array(overrides.keys) {
            guard let standard = MIDIStandard(rawValue: key), var entries = overrides[key] else {
                continue
            }
            let resolved = paths(&entries)
            overrides[key] = entries
            if !entries.isEmpty { perStandard[standard] = resolved }
        }
        perStandardEntries = overrides
        return SoundFontProfile(
            defaultStack: defaultStack, perStandard: perStandard,
            isDefaultStack: !defaultsEntries.contains { $0.isEnabled && !$0.isBundled })
    }

    public var mt32ROMDirectory: URL? {
        get {
            access(keyPath: \.mt32ROMDirectory)
            return defaults.string(forKey: Key.mt32ROMDir).map { URL(fileURLWithPath: $0) }
        }
        set {
            withMutation(keyPath: \.mt32ROMDirectory) {
                defaults.set(newValue?.path, forKey: Key.mt32ROMDir)
            }
        }
    }

    public var mt32MachineID: String? {
        get {
            access(keyPath: \.mt32MachineID)
            return defaults.string(forKey: Key.mt32Machine)
        }
        set {
            withMutation(keyPath: \.mt32MachineID) {
                defaults.set(newValue, forKey: Key.mt32Machine)
            }
        }
    }

    /// 音源與曲目格式不符時是否提醒（預設開；提醒上的「不再提醒」會關掉，設定頁可重新開啟）。
    public var backendMismatchHintEnabled: Bool {
        get {
            access(keyPath: \.backendMismatchHintEnabled)
            return defaults.object(forKey: Key.backendMismatchHint) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.backendMismatchHintEnabled) {
                defaults.set(newValue, forKey: Key.backendMismatchHint)
            }
        }
    }

    /// Whether the right-hand queue column is shown (default shown).
    public var queueColumnVisible: Bool {
        get {
            access(keyPath: \.queueColumnVisible)
            return defaults.object(forKey: Key.queueColumnVisible) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.queueColumnVisible) {
                defaults.set(newValue, forKey: Key.queueColumnVisible)
            }
        }
    }

    /// 待播清單欄寬的可接受範圍（與下列持久化偏好共用，避免重複常數）。
    public static let queueColumnWidthRange: ClosedRange<Double> = 300...600
    /// 未設定或數值不可用時的欄寬預設值（point）。
    public static let defaultQueueColumnWidth: Double = 360

    /// Width of the right-hand queue column (points, default 360). Read and
    /// write both clamp to `queueColumnWidthRange`; NaN/infinite falls back to
    /// the default so a corrupt value cannot poison layout.
    public var queueColumnWidth: Double {
        get {
            access(keyPath: \.queueColumnWidth)
            let raw =
                defaults.object(forKey: Key.queueColumnWidth) as? Double
                ?? Self.defaultQueueColumnWidth
            return Self.clampedQueueColumnWidth(raw)
        }
        set {
            withMutation(keyPath: \.queueColumnWidth) {
                defaults.set(Self.clampedQueueColumnWidth(newValue), forKey: Key.queueColumnWidth)
            }
        }
    }

    /// Finite values clamp into `queueColumnWidthRange`; NaN/inf → default.
    public static func clampedQueueColumnWidth(_ value: Double) -> Double {
        guard value.isFinite else { return defaultQueueColumnWidth }
        return min(max(value, queueColumnWidthRange.lowerBound), queueColumnWidthRange.upperBound)
    }

    public var trimLeadingSilence: Bool {
        get {
            access(keyPath: \.trimLeadingSilence)
            return defaults.object(forKey: Key.trimLeading) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.trimLeadingSilence) {
                defaults.set(newValue, forKey: Key.trimLeading)
            }
        }
    }

    public var appLanguage: AppLanguage {
        get {
            access(keyPath: \.appLanguage)
            return AppLanguage(rawValue: defaults.string(forKey: Key.appLanguage) ?? "") ?? .system
        }
        set {
            withMutation(keyPath: \.appLanguage) {
                defaults.set(newValue.rawValue, forKey: Key.appLanguage)
            }
        }
    }

    public var lcdTintRaw: String {
        get {
            access(keyPath: \.lcdTintRaw)
            return defaults.string(forKey: Key.lcdTint) ?? DesignTokens.LCDTint.green.rawValue
        }
        set { withMutation(keyPath: \.lcdTintRaw) { defaults.set(newValue, forKey: Key.lcdTint) } }
    }

    public var showEmptyChannels: Bool {
        get {
            access(keyPath: \.showEmptyChannels)
            return defaults.bool(forKey: Key.showEmptyChannels)
        }
        set {
            withMutation(keyPath: \.showEmptyChannels) {
                defaults.set(newValue, forKey: Key.showEmptyChannels)
            }
        }
    }

    /// Hovering a track name shows its full file path (default off).
    public var showTrackPathOnHover: Bool {
        get {
            access(keyPath: \.showTrackPathOnHover)
            return defaults.bool(forKey: Key.showTrackPathOnHover)
        }
        set {
            withMutation(keyPath: \.showTrackPathOnHover) {
                defaults.set(newValue, forKey: Key.showTrackPathOnHover)
            }
        }
    }

    /// "auto" or an encoding region tag (export UI maps it to forcedEncoding).
    public var encodingRegion: String {
        get {
            access(keyPath: \.encodingRegion)
            return defaults.string(forKey: Key.encodingRegion) ?? "auto"
        }
        set {
            withMutation(keyPath: \.encodingRegion) {
                defaults.set(newValue, forKey: Key.encodingRegion)
            }
        }
    }

    /// Score zoom steps (0.5 / 1.0 / 2.0); persisted, snapped on write.
    public var scoreZoom: Double {
        get {
            access(keyPath: \.scoreZoom)
            let raw = defaults.object(forKey: Key.scoreZoom) as? Double ?? 1.0
            return Self.snappedZoom(raw)
        }
        set {
            withMutation(keyPath: \.scoreZoom) {
                defaults.set(Self.snappedZoom(newValue), forKey: Key.scoreZoom)
            }
        }
    }

    public static func snappedZoom(_ value: Double) -> Double {
        let steps = [0.5, 1.0, 2.0]
        return steps.min(by: { abs($0 - value) < abs($1 - value) }) ?? 1.0
    }

    public var recentFilePaths: [String] {
        get {
            access(keyPath: \.recentFilePaths)
            return defaults.stringArray(forKey: "recentFilePaths") ?? []
        }
        set {
            withMutation(keyPath: \.recentFilePaths) {
                defaults.set(Array(newValue.prefix(10)), forKey: "recentFilePaths")
            }
        }
    }

    public var standardRaw: String {
        get {
            access(keyPath: \.standardRaw)
            return defaults.string(forKey: "standardOverride") ?? "auto"
        }
        set {
            withMutation(keyPath: \.standardRaw) {
                defaults.set(newValue, forKey: "standardOverride")
            }
        }
    }

    /// 系統級「跳過短曲」偏好（一個 JSON blob；寫入與讀取皆 clamp
    /// 1...600，損壞值回落預設：關閉、10 秒）。清單未覆寫時即用此值。
    public var shortTrackSkip: ShortTrackSkipPreference {
        get {
            access(keyPath: \.shortTrackSkip)
            guard let data = defaults.data(forKey: Key.shortTrackSkip),
                let value = try? JSONDecoder().decode(
                    ShortTrackSkipPreference.self, from: data)
            else { return ShortTrackSkipPreference() }
            return value
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            withMutation(keyPath: \.shortTrackSkip) {
                defaults.set(data, forKey: Key.shortTrackSkip)
            }
        }
    }

    /// New mixer snapshots never read or replace the legacy SoundStage data.
    public var mixerSettings: MixerSettings {
        get {
            access(keyPath: \.mixerSettings)
            guard let data = defaults.data(forKey: Key.mixerSettings),
                let value = try? JSONDecoder().decode(MixerSettings.self, from: data)
            else { return MixerSettings() }
            return value.sanitized()
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue.sanitized()) else { return }
            withMutation(keyPath: \.mixerSettings) {
                defaults.set(data, forKey: Key.mixerSettings)
            }
        }
    }

    public var masterGainDB: Double {
        get {
            access(keyPath: \.masterGainDB)
            return defaults.double(forKey: "masterGainDB")
        }
        set {
            withMutation(keyPath: \.masterGainDB) {
                defaults.set(newValue, forKey: "masterGainDB")
            }
        }
    }

    // MARK: - 更新檢查設定

    /// 自動檢查更新（預設關閉；須使用者在設定頁主動開啟）。
    public var automaticallyChecksForUpdates: Bool {
        get {
            access(keyPath: \.automaticallyChecksForUpdates)
            return defaults.object(forKey: Key.updateAutoCheck) as? Bool ?? false
        }
        set {
            withMutation(keyPath: \.automaticallyChecksForUpdates) {
                defaults.set(newValue, forKey: Key.updateAutoCheck)
            }
        }
    }

    /// 上次成功向 GitHub 取得有效正式 Release 資訊的時間。
    public var lastSuccessfulUpdateCheckAt: Date? {
        get {
            access(keyPath: \.lastSuccessfulUpdateCheckAt)
            return date(forKey: Key.updateLastSuccessAt)
        }
        set {
            withMutation(keyPath: \.lastSuccessfulUpdateCheckAt) {
                setDate(newValue, forKey: Key.updateLastSuccessAt)
            }
        }
    }

    /// 「明天提醒」延後到期時間（未到期前不主動跳出自動提示）。
    public var updateSnoozedUntil: Date? {
        get {
            access(keyPath: \.updateSnoozedUntil)
            return date(forKey: Key.updateSnoozedUntil)
        }
        set {
            withMutation(keyPath: \.updateSnoozedUntil) {
                setDate(newValue, forKey: Key.updateSnoozedUntil)
            }
        }
    }

    /// 「略過此版」記住的版本字串（例如 "1.1.10"）。
    public var skippedUpdateVersion: String? {
        get {
            access(keyPath: \.skippedUpdateVersion)
            let value = defaults.string(forKey: Key.updateSkippedVersion)
            return value?.isEmpty == true ? nil : value
        }
        set {
            withMutation(keyPath: \.skippedUpdateVersion) {
                if let newValue, !newValue.isEmpty {
                    defaults.set(newValue, forKey: Key.updateSkippedVersion)
                } else {
                    defaults.removeObject(forKey: Key.updateSkippedVersion)
                }
            }
        }
    }

    /// 背景檢查連續失敗次數，用於失敗退避計算。
    public var updateConsecutiveFailures: Int {
        get {
            access(keyPath: \.updateConsecutiveFailures)
            return max(0, defaults.integer(forKey: Key.updateConsecutiveFailures))
        }
        set {
            withMutation(keyPath: \.updateConsecutiveFailures) {
                defaults.set(max(0, newValue), forKey: Key.updateConsecutiveFailures)
            }
        }
    }

    /// 失敗退避下次允許自動重試的最早時間。
    public var updateNextRetryAt: Date? {
        get {
            access(keyPath: \.updateNextRetryAt)
            return date(forKey: Key.updateNextRetryAt)
        }
        set {
            withMutation(keyPath: \.updateNextRetryAt) {
                setDate(newValue, forKey: Key.updateNextRetryAt)
            }
        }
    }

    private func date(forKey key: String) -> Date? {
        guard let seconds = defaults.object(forKey: key) as? Double, seconds.isFinite else {
            return nil
        }
        return Date(timeIntervalSince1970: seconds)
    }

    private func setDate(_ value: Date?, forKey key: String) {
        if let value {
            defaults.set(value.timeIntervalSince1970, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    // MARK: - Bundled SoundFont lookup (mirrors midi-cli candidates)

    /// Vendored GeneralUser-GS path (dev + installed layouts; app bundle adds
    /// Bundle.resources first). Empty string when nothing resolves.
    public static func bundledGUPath() -> String {
        let name = "GeneralUser-GS.sf2"
        if let env = ProcessInfo.processInfo.environment["MIDI_PLAYER_SF2"],
            FileManager.default.fileExists(atPath: env)
        {
            return env
        }
        if let bundled = Bundle.main.url(forResource: "GeneralUser-GS", withExtension: "sf2"),
            FileManager.default.fileExists(atPath: bundled.path)
        {
            return bundled.path
        }
        var candidates = [
            "Vendor/SoundFonts/\(name)",
            "../Vendor/SoundFonts/\(name)",
            "../../Vendor/SoundFonts/\(name)",
        ]
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().path
        candidates += [
            "\(exeDir)/../../Vendor/SoundFonts/\(name)",  // dev .build/debug
            "\(exeDir)/../share/midi-player/\(name)",  // installed prefix
        ]
        for candidate in candidates {
            if FileManager.default.fileExists(atPath: candidate) {
                return candidate
            }
        }
        return ""
    }
}
