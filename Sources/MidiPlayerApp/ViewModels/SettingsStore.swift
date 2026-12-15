// SPDX-License-Identifier: GPL-3.0-or-later
// U04: persisted user preferences (UserDefaults, write-through: every change
// applies immediately and persists — no Apply button, p.6). Never persists
// the Playlist drawer state (pinned by test).

import Foundation
import MidiAudio
import MidiEngineCore
import MidiEngineKit

/// SoundFont container extensions accepted by importers and panels.
enum SoundFontFile {
    static let extensions = ["sf2", "sf3", "dls"]
}

/// LCD hardware family preference (display + dot-matrix flavor).
public enum LCDModel: String, Sendable, CaseIterable {
    case mt32
    case sc88
    case mu100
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

/// Which FM synth the single 「OPL3」 sound-source row uses.
public enum FMEngineChoice: String, Sendable, CaseIterable {
    case adlmidi
    case opl3
}

@MainActor
@Observable
public final class SettingsStore {
    private let defaults: UserDefaults
    private enum Key {
        static let backend = "backendSelection"
        static let sf2Stack = "soundFontStack"
        static let perStandard = "perStandardStacks"
        static let structuredStack = "soundFontEntriesV2"
        static let structuredPerStandard = "perStandardEntriesV2"
        static let mt32ROMDir = "mt32ROMDirectory"
        static let mt32Machine = "mt32MachineID"
        static let polyphony = "polyphony"
        static let trimLeading = "trimLeadingSilence"
        static let backendMismatchHint = "backendMismatchHintEnabled"
        static let lcdModel = "lcdModel"
        static let lcdTint = "lcdTint"
        static let showEmptyChannels = "showEmptyChannels"
        static let encodingRegion = "encodingRegion"
        static let scoreZoom = "scoreZoom"
        static let queueAutoSort = "queueAutoSort"
        static let soundStage = "soundStageSettingsV1"
        static let fmEngine = "fmEngine"
        static let oplSmart = "oplSmartClarity"
        static let oplHonky = "oplHonkyTrim"
        static let oplModTrem = "oplModTremoloTrim"
    }

    /// Production uses `.standard`; tests inject an ephemeral suite.
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        queueAutoSort =
            QueueAutoSort(rawValue: defaults.string(forKey: Key.queueAutoSort) ?? "") ?? .ascending
    }

    /// Stored (not computed) so SwiftUI menus that show it refresh on change.
    public var queueAutoSort: QueueAutoSort = .ascending {
        didSet { defaults.set(queueAutoSort.rawValue, forKey: Key.queueAutoSort) }
    }

    /// "auto" or a BackendID raw value.
    public var backendRaw: String {
        get { defaults.string(forKey: Key.backend) ?? "auto" }
        set { defaults.set(newValue, forKey: Key.backend) }
    }

    public var backendSelection: BackendSelection {
        get {
            guard backendRaw != "auto", let id = BackendID(rawValue: backendRaw) else {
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

    public var sf2Stack: [String] {
        get {
            defaults.stringArray(forKey: Key.sf2Stack) ?? [Self.bundledGUPath()]
        }
        set { defaults.set(newValue, forKey: Key.sf2Stack) }
    }

    /// Per-standard stacks keyed by MIDIStandard raw value.
    public var perStandardStacks: [String: [String]] {
        get {
            (defaults.dictionary(forKey: Key.perStandard) as? [String: [String]]) ?? [:]
        }
        set { defaults.set(newValue, forKey: Key.perStandard) }
    }

    /// Legacy paths are retained until both structured values have been saved.
    public var soundFontEntries: [SoundFontEntry] {
        get {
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
            self.soundFontEntries = entries
            return entries
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Key.structuredStack)
            }
        }
    }

    public var perStandardEntries: [String: [SoundFontEntry]] {
        get {
            if let data = defaults.data(forKey: Key.structuredPerStandard),
                let entries = try? JSONDecoder().decode([String: [SoundFontEntry]].self, from: data)
            {
                return entries
            }
            let entries = perStandardStacks.mapValues {
                $0.map { SoundFontEntry(url: URL(fileURLWithPath: $0)) }
            }
            self.perStandardEntries = entries
            return entries
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Key.structuredPerStandard)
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
        return SoundFontProfile(defaultStack: defaultStack, perStandard: perStandard)
    }

    public var mt32ROMDirectory: URL? {
        get {
            defaults.string(forKey: Key.mt32ROMDir).map { URL(fileURLWithPath: $0) }
        }
        set { defaults.set(newValue?.path, forKey: Key.mt32ROMDir) }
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

    /// Persisted only (no engine API yet; applied when FluidSynth exposes it).
    public var polyphony: Int {
        get {
            let value = defaults.integer(forKey: Key.polyphony)
            return value > 0 ? value : 512
        }
        set { defaults.set(newValue, forKey: Key.polyphony) }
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

    public var lcdModel: LCDModel {
        get {
            access(keyPath: \.lcdModel)
            return LCDModel(rawValue: defaults.string(forKey: Key.lcdModel) ?? "") ?? .mt32
        }
        set {
            withMutation(keyPath: \.lcdModel) {
                defaults.set(newValue.rawValue, forKey: Key.lcdModel)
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

    /// "auto" or an encoding region tag (U11 maps it to forcedEncoding).
    public var encodingRegion: String {
        get { defaults.string(forKey: Key.encodingRegion) ?? "auto" }
        set { defaults.set(newValue, forKey: Key.encodingRegion) }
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
        get { defaults.stringArray(forKey: "recentFilePaths") ?? [] }
        set { defaults.set(Array(newValue.prefix(10)), forKey: "recentFilePaths") }
    }

    public var standardRaw: String {
        get { defaults.string(forKey: "standardOverride") ?? "auto" }
        set { defaults.set(newValue, forKey: "standardOverride") }
    }

    /// P2-06c: whole 「音色與音場」 state as one JSON blob (tolerant decoding:
    /// a missing / damaged / newer value falls back to the default, which is
    /// the bit-exact 原音 bypass). Write-through like every other setting.
    public var soundStage: SoundStageSettings {
        get {
            guard let data = defaults.data(forKey: Key.soundStage),
                let value = try? JSONDecoder().decode(SoundStageSettings.self, from: data)
            else { return SoundStageSettings() }
            return value
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Key.soundStage)
            }
        }
    }

    public var masterGainDB: Double {
        get { defaults.double(forKey: "masterGainDB") }
        set { defaults.set(newValue, forKey: "masterGainDB") }
    }

    /// FM engine behind the OPL3 sound-source row. Default is libADLMIDI.
    public var fmEngine: FMEngineChoice {
        get { FMEngineChoice(rawValue: defaults.string(forKey: Key.fmEngine) ?? "") ?? .adlmidi }
        set { defaults.set(newValue.rawValue, forKey: Key.fmEngine) }
    }

    /// 0 is the chip algorithm. 1 opens smart clarity all the way.
    public var oplSmartClarity: Double {
        get {
            let raw = defaults.object(forKey: Key.oplSmart) as? Double ?? 0
            guard raw.isFinite else { return 0 }
            return min(1, max(0, raw))
        }
        set { defaults.set(min(1, max(0, newValue)), forKey: Key.oplSmart) }
    }

    /// Honky-tonk modulator ×0.75. Missing key stays on, matching the verified renders.
    public var oplHonkyTrim: Bool {
        get {
            if defaults.object(forKey: Key.oplHonky) == nil { return true }
            return defaults.bool(forKey: Key.oplHonky)
        }
        set { defaults.set(newValue, forKey: Key.oplHonky) }
    }

    /// Modulator tremolo at half depth. Missing key stays on.
    public var oplModTremoloTrim: Bool {
        get {
            if defaults.object(forKey: Key.oplModTrem) == nil { return true }
            return defaults.bool(forKey: Key.oplModTrem)
        }
        set { defaults.set(newValue, forKey: Key.oplModTrem) }
    }

    // MARK: - Bundled SoundFont lookup (mirrors midi-cli candidates)

    /// Vendored GeneralUser-GS path (dev + installed layouts; U12 adds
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
