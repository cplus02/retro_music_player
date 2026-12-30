// SPDX-License-Identifier: GPL-3.0-or-later
// 音源可用清單：只列「已非同步驗證可用」的音源，驗證結果快取在
// PlayerViewModel，選單存取時只讀快取，不掃描。
//
// id 規則：
//  - 一般後端用後端 rawValue（fluidsynth / audiounit / ymf262 / mu2000）；
//  - 機型後端用 emu88:<機型ID>、mt32:<機型ID>，不列裸字串。
// 排除：opna（僅自動路由 PLAY5 曲）、coremidi（Phase 2 尚未實作，
// 後端建構直接失敗，從未成為可選列）。
//
// 驗證方式（沿用設定頁同一套 API）：
//  - MU-2000：MIDIPlayerEngine.validateMU2000ROM(at:) 對設定目錄
//    （MU2000ROMDirectory 或預設 Application Support 目錄）完整驗證；
//  - Roland：RolandROM.scan(目錄) 掃描「全部」可用機型（不只目前選定者），
//    目錄同設定頁（MIDI_PLAYER_ROLAND_ROM > RolandROMDirectory）；
//  - MT-32：romLibrary 非同步掃描的 inspection.complete（完整組才入列），
//    本清單只讀該快取，掃描完成即反映；
//  - FluidSynth：設定 SoundFont 棧中第一個可用檔案通過
//    MIDIPlayerEngine.inspectSoundFont（標頭驗證）；
//  - YMF262：未自選 WOPL 時以內建 DMXOPL 視為可用，自選時以
//    OPL3Settings.validateBank 離線驗證，失敗不入列；
//  - AudioUnit：系統元件列舉找得到 Apple DLSMusicDevice 才入列。
// 掃描／驗證都在背景執行，啟動時與設定變更（UserDefaults.standard
// 寫入，去抖動）時刷新（見 PlayerViewModel init 的觀察者）。

import AVFAudio
import AudioToolbox
import Foundation
import MidiEngineKit

/// 一個可選音源列：id 是穩定識別（後端 rawValue 或 emu88:<機型>／mt32:<機型>），
/// name 是顯示名。
public struct PlaybackSourceOption: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// 非同步驗證後的可用性快照，存於 PlayerViewModel 並隨設定變更刷新。
/// 預設全未驗證：未通過驗證的後端／機型絕不入列（含 MU-2000）。
public struct PlaybackSourceAvailability: Equatable, Sendable {
    public var fluidSynth = false
    public var ymf262 = false
    public var audioUnit = false
    public var mu2000 = false
    /// 已驗證可用的 Roland 機型鍵（掃描順序、去重複，只含已知機型）。
    public var rolandModels: [String] = []

    public init(
        fluidSynth: Bool = false, ymf262: Bool = false, audioUnit: Bool = false,
        mu2000: Bool = false, rolandModels: [String] = []
    ) {
        self.fluidSynth = fluidSynth
        self.ymf262 = ymf262
        self.audioUnit = audioUnit
        self.mu2000 = mu2000
        self.rolandModels = rolandModels
    }
}

/// 驗證閉包組。正式環境用 `.live(settings:)`；測試注入 stub。
/// 閉包在 @MainActor 上被呼叫，耗時工作必須自行丟到背景
/// （live 探針用 Task.detached 或引擎的非同步 API）。
public struct PlaybackSourceProbe: Sendable {
    public var fluidSynthAvailable: @MainActor @Sendable () async -> Bool
    public var ymf262Available: @MainActor @Sendable () async -> Bool
    public var audioUnitAvailable: @MainActor @Sendable () async -> Bool
    public var mu2000Available: @MainActor @Sendable () async -> Bool
    /// 已驗證可用的 Roland 機型鍵（全部可用機型，非僅選定者）。
    public var rolandAvailableModels: @MainActor @Sendable () async -> [String]
    /// 設定輸入指紋：非 nil 時指紋未變就跳過重新掃描（無關的設定寫入
    /// 不重驗）；nil 表示每次刷新都重驗。
    public var inputKey: @MainActor @Sendable () -> String?

    public init(
        fluidSynthAvailable: @escaping @MainActor @Sendable () async -> Bool,
        ymf262Available: @escaping @MainActor @Sendable () async -> Bool,
        audioUnitAvailable: @escaping @MainActor @Sendable () async -> Bool,
        mu2000Available: @escaping @MainActor @Sendable () async -> Bool,
        rolandAvailableModels: @escaping @MainActor @Sendable () async -> [String],
        inputKey: @escaping @MainActor @Sendable () -> String? = { nil }
    ) {
        self.fluidSynthAvailable = fluidSynthAvailable
        self.ymf262Available = ymf262Available
        self.audioUnitAvailable = audioUnitAvailable
        self.mu2000Available = mu2000Available
        self.rolandAvailableModels = rolandAvailableModels
        self.inputKey = inputKey
    }
}

extension PlaybackSourceProbe {
    /// 正式探針：目錄解析與驗證全部沿用設定頁／後端既有 API。
    public static func live(settings: SettingsStore) -> PlaybackSourceProbe {
        PlaybackSourceProbe(
            fluidSynthAvailable: {
                var entries = settings.soundFontEntries
                for index in entries.indices where entries[index].isEnabled {
                    if let url = settings.resolveSoundFont(&entries[index]) {
                        return (try? await MIDIPlayerEngine.inspectSoundFont(at: url)) != nil
                    }
                }
                return false
            },
            ymf262Available: {
                guard let path = settings.resolvedOplBankPath, !path.isEmpty else {
                    return true // 未自選 WOPL：用內建 DMXOPL，恒可用
                }
                return await Task.detached(priority: .userInitiated) {
                    (try? OPL3Settings.validateBank(at: URL(fileURLWithPath: path))) != nil
                }.value
            },
            audioUnitAvailable: {
                await Task.detached(priority: .userInitiated) {
                    let description = AudioComponentDescription(
                        componentType: kAudioUnitType_MusicDevice,
                        componentSubType: kAudioUnitSubType_DLSSynth,
                        componentManufacturer: kAudioUnitManufacturer_Apple,
                        componentFlags: 0, componentFlagsMask: 0)
                    return !AVAudioUnitComponentManager.shared()
                        .components(matching: description).isEmpty
                }.value
            },
            mu2000Available: {
                await MIDIPlayerEngine.validateMU2000ROM(at: Self.liveMU2000Directory)
            },
            rolandAvailableModels: {
                guard let directory = Self.liveRolandDirectory else { return [] }
                return await Task.detached(priority: .userInitiated) {
                    RolandROM.scan(directory)
                }.value
            },
            inputKey: {
                [
                    ProcessInfo.processInfo.environment["MIDI_PLAYER_ROLAND_ROM"] ?? "",
                    ProcessInfo.processInfo.environment["MIDI_PLAYER_ROLAND_MODEL"] ?? "",
                    UserDefaults.standard.string(forKey: "RolandROMDirectory") ?? "",
                    UserDefaults.standard.string(forKey: "MU2000ROMDirectory") ?? "",
                    settings.resolvedOplBankPath ?? "",
                    settings.soundFontEntries.filter(\.isEnabled)
                        .map(\.fallbackPath).joined(separator: ","),
                ].joined(separator: "|")
            })
    }

    /// 與 MU2000Backend／設定頁相同的目錄解析（已存目錄優先，否則預設位置）。
    private static var liveMU2000Directory: URL {
        if let path = UserDefaults.standard.string(forKey: "MU2000ROMDirectory"), !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return AppPaths.applicationSupportDirectory
            .appendingPathComponent("Retro Music Player/MU2000/rom")
    }

    /// 與 RolandROMs／設定頁相同的目錄解析（環境變數優先於已存設定）。
    private static var liveRolandDirectory: URL? {
        let path =
            ProcessInfo.processInfo.environment["MIDI_PLAYER_ROLAND_ROM"]
            ?? UserDefaults.standard.string(forKey: "RolandROMDirectory")
        guard let path, path.hasPrefix("/"), path != "/" else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

/// 純建構器：只把已驗證（或 MT-32 已掃描完成）的項目入列，不做任何 I/O。
public enum PlaybackSourceCatalog {
    /// 一般後端列（id = BackendID.rawValue），名稱沿用既有 descriptor 文案。
    private static func backendOption(_ id: BackendID) -> PlaybackSourceOption {
        PlaybackSourceOption(
            id: id.rawValue,
            name: id.descriptor.menuTitle ?? displayName(for: id))
    }

    /// GS/GM 機型列（僅已驗證機型）。
    public static func emu88Option(modelID: String, name: String) -> PlaybackSourceOption {
        PlaybackSourceOption(
            id: "emu88:\(modelID)", name: name.isEmpty ? modelID : name)
    }

    /// MT-32 機型列（僅完整驗證組）。
    public static func mt32Option(_ set: MT32ROMSetInfo) -> PlaybackSourceOption {
        PlaybackSourceOption(
            id: "mt32:\(set.machineID)",
            name: set.controlDescription.isEmpty ? set.machineID : set.controlDescription)
    }

    /// 組裝清單，順序依 BackendID.allCases 行序（固定列與機型列各自交錯）：
    /// fluidsynth、emu88:*、ymf262、mt32:*、mu2000、audiounit（Apple DLS）。
    /// 可用性旗標為 false 的後端整列不出現（MU-2000 不再固定列出）；
    /// emu88 以機型 ID、mt32 以 machineID 去重複（先出現者保留），空白 ID 跳過。
    public static func build(
        fluidSynthAvailable: Bool = false,
        emu88Models: [(id: String, name: String)] = [],
        ymf262Available: Bool = false,
        mt32CompleteSets: [MT32ROMSetInfo] = [],
        mu2000Available: Bool = false,
        audioUnitAvailable: Bool = false
    ) -> [PlaybackSourceOption] {
        var sources: [PlaybackSourceOption] = []
        var seen = Set<String>()
        func append(_ option: PlaybackSourceOption) {
            guard !option.id.isEmpty, seen.insert(option.id).inserted else { return }
            sources.append(option)
        }

        if fluidSynthAvailable { append(backendOption(.fluidsynth)) }
        for model in emu88Models where !model.id.isEmpty {
            append(emu88Option(modelID: model.id, name: model.name))
        }
        if ymf262Available { append(backendOption(.ymf262)) }
        for set in mt32CompleteSets where !set.machineID.isEmpty {
            append(mt32Option(set))
        }
        if mu2000Available { append(backendOption(.mu2000)) }
        if audioUnitAvailable { append(backendOption(.audiounit)) }
        return sources
    }
}

extension PlayerViewModel {
    /// 當下可用音源清單。只讀快取（非同步驗證的可用性快照＋romLibrary
    /// 已掃描完成的 MT-32 組），選單存取不觸發同步掃描。
    public var playbackSources: [PlaybackSourceOption] {
        PlaybackSourceCatalog.build(
            fluidSynthAvailable: playbackSourceAvailability.fluidSynth,
            emu88Models: playbackSourceAvailability.rolandModels.map {
                (id: $0, name: RolandROM.name($0))
            },
            ymf262Available: playbackSourceAvailability.ymf262,
            mt32CompleteSets: romLibrary.inspection.complete,
            mu2000Available: playbackSourceAvailability.mu2000,
            audioUnitAvailable: playbackSourceAvailability.audioUnit)
    }

    /// 非同步重驗全部音源可用性並更新快取（啟動時自動呼叫；設定變更後
    /// 由 UserDefaults 變更通知去抖呼叫）。逐項驗證完成即更新對應欄位，
    /// 較新的刷新展開時丟棄過期結果。指紋未變時直接跳過（不重掃）。
    public func refreshPlaybackSources() async {
        if let key = playbackSourceProbe.inputKey(), key == playbackSourceInputKey {
            return
        }
        playbackSourceRefreshGeneration &+= 1
        let generation = playbackSourceRefreshGeneration
        let probe = playbackSourceProbe
        async let fluid = probe.fluidSynthAvailable()
        async let ymf262 = probe.ymf262Available()
        async let audioUnit = probe.audioUnitAvailable()
        async let mu2000 = probe.mu2000Available()
        async let roland = probe.rolandAvailableModels()

        // Collect the whole snapshot first, then publish it atomically.
        // Writing field-by-field and checking the generation afterwards
        // let a superseded refresh leak a mix of its (stale) results and
        // the init-time seeds: it wrote one field, saw it was superseded,
        // and returned with the remaining seed values (e.g. ymf262 /
        // audiounit) still listed. A superseded refresh now publishes
        // nothing; only the newest one lands, as one consistent snapshot.
        let fluidValue = await fluid
        let ymf262Value = await ymf262
        let audioUnitValue = await audioUnit
        let mu2000Value = await mu2000
        let verifiedModels = await roland
        guard generation == playbackSourceRefreshGeneration else { return }
        var seen = Set<String>()
        playbackSourceAvailability = PlaybackSourceAvailability(
            fluidSynth: fluidValue,
            ymf262: ymf262Value,
            audioUnit: audioUnitValue,
            mu2000: mu2000Value,
            rolandModels: verifiedModels.filter {
                RolandROM.models.contains($0) && seen.insert($0).inserted
            })
        playbackSourceInputKey = probe.inputKey()
    }

    /// 設定變更後的去抖動刷新（init 以 UserDefaults.didChangeNotification
    /// 觀察標準設定域，命中時呼叫這裡）。
    func requestPlaybackSourceRefresh() {
        playbackSourceRefreshTask?.cancel()
        playbackSourceRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.refreshPlaybackSources()
        }
    }
}
