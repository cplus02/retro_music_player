// SPDX-License-Identifier: GPL-3.0-or-later
// 主力 SoundFont 合成後端（§7.2 item 1）。
//
// 64 個乾聲立體聲對 + 每埠殘響（原生或指定的替代效果）與 GS 系統效果 → MIDI Master Volume → 加總。
//
// Threading (@unchecked Sendable)：任一時刻只有目前獨占持有者可呼叫（§7.4）。
// 控制端：configure/loadSoundFontStack/loadMemoryDLS/setActiveArena/catalog 查詢。
// RT 端（SequencerEngine/MIDIPlayerEngine-RT）：send/render/reset/set*/allNotesOff/allSoundOff/peaks。
// 兩端不得同時操作同一實例；設定類操作走 releaseBackend/acquireBackend 交接。

import CFluidSynth
import Foundation
import MidiCompat
import MidiEngineCore
import Synchronization

/// 動態載入用的 preset 識別（source 穩定，sfid 重建會變故不用 sfid）。
public struct FluidPresetKey: Sendable, Hashable, Equatable {
    public var sourceRaw: Int
    public var bank: UInt16
    public var program: UInt8

    public init(source: PresetSourceID, bank: UInt16, program: UInt8) {
        self.sourceRaw = source.rawValue
        self.bank = bank
        self.program = program
    }

    public init(sourceRaw: Int, bank: UInt16, program: UInt8) {
        self.sourceRaw = sourceRaw
        self.bank = bank
        self.program = program
    }
}

/// RT 未命中時排入控制端的待載入請求（含要套用的 fluid channel）。
public struct FluidPendingPreset: Sendable, Equatable {
    public var fluidChannel: Int32
    public var key: FluidPresetKey

    public init(fluidChannel: Int32, key: FluidPresetKey) {
        self.fluidChannel = fluidChannel
        self.key = key
    }
}

public final class FluidSynthBackend: PeakReportingBackend, ArenaConsumingBackend,
    @unchecked Sendable
{
    public static let portCount = 4
    public static let channelsPerPort = 16
    public static let fluidChannels = 64
    public static let maxBlockFrames = 4096
    /// Frames the internal buffers must hold (one device-rate block).
    static var bufferFrames: Int { maxBlockFrames }
    private static let polyphony = 512
    /// Memory-DLS source id（與檔案棧 1...N 不重疊）。
    public static let memoryDLSSource = PresetSourceID(rawValue: 1000)

    public let id = "fluidsynth"
    public let listeningTrimDB: Float = 6.8
    public let displayName = "FluidSynth"
    public let supportedPortCount = 4
    public let options: FluidSynthOptions
    public var proFXEnabled: Bool { options.proFXEnabled }
    public var generalUserMappingEnabled: Bool { options.generalUserMappingEnabled }
    /// GS 系統效果獨立於 XG Variation。
    public var capabilities: BackendCapabilities {
        var base: BackendCapabilities = [
            .presetSelection, .masterVolume, .reverb, .chorus,
            .mtsTuning, .sampleAccurate, .masterTuning,
            .nativeSynthParameters,
        ]
        if options.proFXEnabled {
            base.formUnion([.supplementalReverb, .gsSystemEffects, .xgSystemEffects, .drumKeyParameters])
        }
        return base
    }

    private var synth: OpaquePointer?
    private var settings: OpaquePointer?
    private var currentSampleRate: Double = 48_000

    // 每埠原生效果輸出依序為 Reverb L/R、Chorus L/R。
    // Native drum taps follow the 64 dry stereo pairs: reverb, chorus and delay per port.
    private static let outputGroups = fluidChannels + portCount * 6
    private static func drumBus(_ port: Int) -> Int { 2 * (fluidChannels + port * 3) }
    private var dryBufs: [UnsafeMutablePointer<Float>] = []
    private var outTable: [UnsafeMutablePointer<Float>?] = []
    private var fxBufs: [UnsafeMutablePointer<Float>] = []
    private var fxTable: [UnsafeMutablePointer<Float>?] = []
    private let xgEffects = (0..<portCount).map { _ in XGPortEffects() }
    private let systemEffects = (0..<portCount).map { _ in GSSystemEffects() }
    private var gsMode = [Bool](repeating: false, count: portCount)
    private let supplemental = (0..<portCount).map { _ in PortEffectsUnit() }
    private var useSupplement = [Bool](repeating: false, count: portCount)
    // Effective CC91 per channel, including sends received before program selection.
    private var reverbSends = [UInt8](repeating: 0, count: fluidChannels)
    private var masterVols: [LinearSmoothedGain] = []
    private var peaks: [(l: Float, r: Float)] = []


    // 調音影子（master 與頻道 RPN 相加後送出；FluidSynth 每頻道只有一組 RPN）。
    private var masterFine: [Float] = [0, 0, 0, 0]
    private var masterCoarse: [Int8] = [0, 0, 0, 0]
    private var chanFine: [Float] = []
    private var chanCoarse: [Int8]
    /// Channels that received SF2/AWE32 NRPN effects since the last reset / clear.
    private var nativeParameterTouched: [Bool] = []
    /// 0...127，`setTuningTable` 在渲染執行緒用；於 `configure()` 前就備妥，避免在 RT 上才初始化。
    private let allKeys: [Int32] = (0..<128).map { Int32($0) }
    /// Per channel x shaped generator: CC71–75 offset and SF2-NRPN offset. Both write the
    /// same generators (`set_gen` is absolute), so each write applies the SUM and linear
    /// playback and Chase agree whatever the order the two arrived in.
    private var shapingOffset: [Float] = []
    private var nrpnOffset: [Float] = []
    private static let shapedGenCount = 5

    private var stackIDs: [(path: String, sfid: Int32, source: PresetSourceID)] = []
    private var stackPaths: [String] = []
    private var memoryFont: (name: String, sfid: Int32, data: Data)?
    private var arena: PayloadArena?

    // MARK: - 動態載入（§5優先項）

    /// RT 是否走動態路徑（configure 設定；測試可關閉做靜態對照）。
    private var dynamicLoading = false
    /// 已 pin 的集合（控制端在 backend 上線前寫入，上線後唯讀；RT 只讀）。
    private var pinnedKeys: [FluidPresetKey] = []
    /// RT 未命中時的待載入請求（SPSC：RT 生產、控制端消費；零配置零鎖）。
    private static let pendingCapacity = 128
    private let pendingSlots: UnsafeMutablePointer<FluidPendingPreset>
    private let pendingWrite = Atomic<Int>(0)
    private let pendingRead = Atomic<Int>(0)
    /// 滿了丟掉的次數（控制端看；RT 只加）。
    private let pendingDropped = Atomic<Int>(0)
    /// program_select 實際呼叫次數（測試用；證明 RT 未命中時沒碰磁碟）。
    private let programSelectCalls = Atomic<Int>(0)

    public init(options: FluidSynthOptions = .default) {
        self.options = options
        let frames = Self.bufferFrames
        dryBufs = (0..<(Self.outputGroups * 2)).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            p.initialize(repeating: 0, count: frames)
            return p
        }
        outTable = dryBufs.map { Optional($0) }
        fxBufs = (0..<(Self.portCount * 4)).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            p.initialize(repeating: 0, count: frames)
            return p
        }
        fxTable = fxBufs.map { Optional($0) }
        masterVols = (0..<Self.portCount).map { _ in
            LinearSmoothedGain(value: 1.0, sampleRate: 48_000)
        }
        peaks = [(l: Float, r: Float)](repeating: (0, 0), count: Self.fluidChannels)
        chanFine = [Float](repeating: 0, count: Self.fluidChannels)
        chanCoarse = [Int8](repeating: 0, count: Self.fluidChannels)
        nativeParameterTouched = [Bool](repeating: false, count: Self.fluidChannels)
        shapingOffset = [Float](repeating: 0, count: Self.fluidChannels * Self.shapedGenCount)
        nrpnOffset = [Float](repeating: 0, count: Self.fluidChannels * Self.shapedGenCount)
        pendingSlots = UnsafeMutablePointer<FluidPendingPreset>.allocate(
            capacity: Self.pendingCapacity)
    }

    deinit {
        teardownSynth()
        // 控制端才會進 deinit；先把還沒被讀走的丟掉再釋放。
        while drainOnePending() != nil {}
        pendingSlots.deallocate()
        for p in dryBufs {
            p.deinitialize(count: Self.bufferFrames)
            p.deallocate()
        }
        for p in fxBufs {
            p.deinitialize(count: Self.bufferFrames)
            p.deallocate()
        }
    }

    // MARK: - 控制端（configure / 音色庫 / 競技場；永不於 RT 呼叫）

    public var sampleRate: Double { currentSampleRate }

    private static let synthCreationLock = NSLock()

    /// `new_fluid_synth` lazily runs FluidSynth's global one-time init (default
    /// modulators incl. the CC8 → balance modulator, conversion tables), and
    /// its "initialized" flag is set BEFORE that init finishes: a second
    /// thread creating a synth at the same moment skips it and runs with
    /// half-built globals (observed: CC8 balance having no effect). Serialise
    /// creation so every synth starts after the globals are complete.
    private static func newSynthSerialized(
        _ settings: OpaquePointer
    ) -> OpaquePointer? {
        synthCreationLock.lock()
        defer { synthCreationLock.unlock() }
        return new_fluid_synth(settings)
    }

    /// MIDIPlayerEngine 持有所有權時的預設路徑（靜態載入；測試與既有呼叫端不變）。
    public func configure(sampleRate: Double) throws {
        try configure(sampleRate: sampleRate, dynamicSampleLoading: false)
    }

    /// 建立（或重建）synth + 效果器並自動重載音色棧（sfont_id 會變，
    /// PresetSourceID 按載入順序保持穩定，CompatEngine catalog 不受影響）。
    /// MIDIPlayerEngine 只在持有所有權時呼叫（§7.4；實務上 48 kHz 建一次不再動）。
    public func configure(sampleRate: Double, dynamicSampleLoading: Bool) throws {
        teardownSynth()
        clearTuningCache()
        currentSampleRate = sampleRate
        // 高音質只換內插器，取樣率維持裝置速率。2× oversampling 已完成並有測試，
        // 但使用者回報高音質破音、離線無法重現，先不進產品（見 docs/EFFECTS_AND_MIDI.md §08）。
        let synthRate = sampleRate
        dynamicLoading = dynamicSampleLoading
        pinnedKeys = []
        clearPending()
        guard let settings = new_fluid_settings() else {
            throw EngineError.backendInitFailed("fluid_settings")
        }
        self.settings = settings
        fluid_settings_setnum(settings, "synth.sample-rate", synthRate)
        fluid_settings_setint(settings, "synth.midi-channels", Int32(Self.fluidChannels))
        fluid_settings_setint(settings, "synth.audio-groups", Int32(Self.outputGroups))
        fluid_settings_setint(settings, "synth.audio-channels", Int32(Self.outputGroups))
        fluid_settings_setint(settings, "synth.effects-groups", Int32(Self.portCount))
        fluid_settings_setint(settings, "synth.effects-group-size", Int32(Self.channelsPerPort))
        fluid_settings_setint(settings, "synth.threadsafe-api", 0)
        fluid_settings_setint(settings, "synth.polyphony", Int32(Self.polyphony))
        fluid_settings_setint(
            settings, "synth.dynamic-sample-loading", dynamicSampleLoading ? 1 : 0)
        guard let synth = Self.newSynthSerialized(settings) else {
            throw EngineError.backendInitFailed("fluid_synth")
        }
        self.synth = synth
        fluidInstallMemoryCallbacks(synth)
        // Sound-quality tier (Settings → Sound source → FluidSynth). `.normal`
        // keeps FluidSynth's default 4th-order polynomial interpolation, so the
        // historical PCM is unchanged. `.high` installs the 17th-order
        // windowed-sinc interpolator on every channel. Upstream documents
        // FLUID_INTERP_HIGHEST (25th order) as unusable for real-time use, so
        // HIGH is the top tier. Runs before any note-on: voices copy the
        // channel's method when they start.
        if options.quality == .high {
            _ = fluid_synth_set_interp_method(synth, -1, Int32(FLUID_INTERP_HIGH.rawValue))
        }
        // Host effects run on the synth's own output, so they follow synthRate
        // and must hold a full 2× block in high quality.
        if options.proFXEnabled {
            for effects in systemEffects { effects.configure(sampleRate: synthRate) }
            for effects in xgEffects { effects.configure(sampleRate: synthRate) }
            for unit in supplemental {
                unit.configure(sampleRate: synthRate, maxBlockFrames: Self.bufferFrames)
            }
        }
        gsMode = [Bool](repeating: false, count: Self.portCount)
        useSupplement = [Bool](repeating: false, count: Self.portCount)
        reverbSends = [UInt8](repeating: 0, count: Self.fluidChannels)
        // Upstream default is ONE basic-channel group of all 64 channels at channel 0,
        // so Mono/Omni CCs (124–127) on port 0 would reach every port and are
        // rejected on every other channel. Split into one 16-channel group per
        // port (all four: a channel in no group is disabled and drops every message).
        _ = fluid_synth_reset_basic_channel(synth, -1)
        for p in 0..<Self.portCount {
            _ = fluid_synth_set_basic_channel(
                synth, Int32(p * Self.channelsPerPort),
                Int32(bitPattern: FLUID_CHANNEL_MODE_OMNION_POLY.rawValue),
                Int32(Self.channelsPerPort))
        }
        masterVols = (0..<Self.portCount).map { _ in
            LinearSmoothedGain(value: 1.0, sampleRate: synthRate)
        }
        masterFine = [0, 0, 0, 0]
        masterCoarse = [0, 0, 0, 0]
        chanFine = [Float](repeating: 0, count: Self.fluidChannels)
        chanCoarse = [Int8](repeating: 0, count: Self.fluidChannels)
        nativeParameterTouched = [Bool](repeating: false, count: Self.fluidChannels)
        shapingOffset = [Float](repeating: 0, count: Self.fluidChannels * Self.shapedGenCount)
        nrpnOffset = [Float](repeating: 0, count: Self.fluidChannels * Self.shapedGenCount)
        peaks = [(l: Float, r: Float)](repeating: (0, 0), count: Self.fluidChannels)
        // 重載音色棧（含記憶體 DLS；路徑/位元組皆保留）。
        let paths = stackPaths
        stackIDs = []
        stackPaths = []
        _ = try loadSoundFontStack(paths)
        if let memoryFont {
            let data = memoryFont.data
            self.memoryFont = nil
            _ = try loadMemoryDLS(data)
        }
    }

    private func teardownSynth() {
        if let memoryFont {
            fluidUnregisterMemoryFont(memoryFont.name)
            self.memoryFont = nil
        }
        if let synth {
            delete_fluid_synth(synth)
            self.synth = nil
        }
        if let settings {
            delete_fluid_settings(settings)
            self.settings = nil
        }
        stackIDs = []
        stackPaths = []
        pinnedKeys = []
        dynamicLoading = false
    }

    /// 載入音色棧（同檔只載一次；回傳各來源 catalog 供 CompatEngine）。
    /// 來源 id 按首次出現順序配 1...N（重建時保持穩定）。
    @discardableResult
    public func loadSoundFontStack(_ paths: [String]) throws -> [PresetSourceID: PresetCatalog] {
        guard let synth else { throw EngineError.backendInitFailed("configure() first") }
        var seen = Set(stackPaths)
        for path in paths where !seen.contains(path) {
            seen.insert(path)
            let sfid = fluid_synth_sfload(synth, path, 1)
            guard sfid >= 0 else {
                throw EngineError.backendInitFailed("sfload: \(path)")
            }
            let source = PresetSourceID(rawValue: stackIDs.count + 1)
            stackIDs.append((path, sfid, source))
            stackPaths.append(path)
        }
        return fluidBuildPresetCatalogs(
            synth: synth, fonts: stackIDs.map { ($0.sfid, $0.source) },
            enableGeneralUserMapping: options.generalUserMappingEnabled
        )
    }

    /// 載入 RMI 內嵌 DLS（記憶體，不落地；疊於最上層；換曲卸載）。
    /// 空資料＝無 DLS（no-op，回 nil）。
    @discardableResult
    public func loadMemoryDLS(_ data: Data) throws -> (
        source: PresetSourceID, catalog: PresetCatalog
    )? {
        guard !data.isEmpty else { return nil }
        guard let synth else { throw EngineError.backendInitFailed("configure() first") }
        unloadMemoryDLS()
        let name = fluidRegisterMemoryFont(data)
        let sfid = fluid_synth_sfload(synth, name, 1)
        guard sfid >= 0 else {
            fluidUnregisterMemoryFont(name)
            throw EngineError.backendInitFailed("memory DLS sfload")
        }
        memoryFont = (name, sfid, data)
        let catalogs = fluidBuildPresetCatalogs(
            synth: synth, fonts: [(sfid, Self.memoryDLSSource)],
            enableGeneralUserMapping: false
        )
        return (Self.memoryDLSSource, catalogs[Self.memoryDLSSource] ?? PresetCatalog(entries: []))
    }

    /// 卸載記憶體 DLS（換曲時；無載入則 no-op）。
    public func unloadMemoryDLS() {
        guard let synth, let memoryFont else { return }
        _ = fluid_synth_sfunload(synth, memoryFont.sfid, 1)
        fluidUnregisterMemoryFont(memoryFont.name)
        self.memoryFont = nil
    }

    /// 空棧檢查（MIDIPlayerEngine 以此回 `EngineError.noSoundFont`，§5.4 item 4）。
    public var isStackEmpty: Bool { stackIDs.isEmpty && memoryFont == nil }

    /// 當前曲目 arena（MTS SysEx 解析用；MIDIPlayerEngine 每曲設定，unload 清除）。
    public func setActiveArena(_ arena: PayloadArena?) {
        self.arena = arena
    }

    // MARK: - 動態載入控制端（上線前呼叫；上線中不得碰 synth）

    /// 是否啟用動態取樣載入（configure 決定；測試對照用）。
    public var isDynamicSampleLoading: Bool { dynamicLoading }

    /// 已 pin 集合快照（控制端覆用判斷用；回傳拷貝）。
    public func pinnedPresetKeys() -> [FluidPresetKey] { pinnedKeys }

    /// 預載整首歌會用到的 preset（背景 buildBackend、尚未上線的新 backend 上呼叫）。
    /// 逐一 `fluid_synth_pin_preset`；不存在的 preset 會 pin 失敗並跳過。
    /// - Returns: 成功釘住的個數。
    @discardableResult
    public func pinPresets(_ keys: Set<FluidPresetKey>) -> Int {
        guard let synth else { return 0 }
        var pinned = 0
        for key in keys where !hasPinnedKey(key) {
            let source = PresetSourceID(rawValue: key.sourceRaw)
            guard let sfid = sfontID(for: source) else { continue }
            if dynamicLoading, (130...151).contains(key.bank),
               !GeneralUserRecipe.pinLayers(key, synth: synth, sfid: sfid) { continue }
            let ret = fluid_synth_pin_preset(
                synth, sfid, Int32(key.bank), Int32(key.program))
            guard ret == 0 else { continue }  // FLUID_OK；缺 preset 就跳過
            pinnedKeys.append(key)
            pinned += 1
        }
        return pinned
    }

    /// 待載入請求快照（控制端看；SPSC 消費端，一次倒光）。
    /// 只可在 RT 不在碰 synth 時呼叫（release 後、上線前、deinit）。
    public func drainPendingPresetRequests() -> [FluidPendingPreset] {
        var out: [FluidPendingPreset] = []
        out.reserveCapacity(pendingApproxCount)
        while let request = drainOnePending() { out.append(request) }
        return out
    }

    /// 控制端保底：把 RT 排進來的未 pin preset 先釘住，再逐頻道套用。
    /// 呼叫端必須先確定 RT 已放開 synth（releaseBackend 完成），
    /// 因此這裡可以安全做磁碟 I/O 與 `fluid_synth_program_select`。
    /// - Returns: (新釘住數, 已套用數, 佇列滿丟棄數)。
    @discardableResult
    public func servicePendingPresetRequests() -> (
        pinned: Int, applied: Int, dropped: Int
    ) {
        let requests = drainPendingPresetRequests()
        let dropped = pendingDroppedCount
        guard let synth, !requests.isEmpty else { return (0, 0, dropped) }
        var keys = Set<FluidPresetKey>()
        keys.reserveCapacity(requests.count)
        for request in requests { keys.insert(request.key) }
        let pinned = pinPresets(keys)
        var applied = 0
        for request in requests where hasPinnedKey(request.key) {
            guard let sfid = sfontID(for: PresetSourceID(rawValue: request.key.sourceRaw))
            else { continue }
            programSelectCalls.wrappingAdd(1, ordering: .relaxed)
            _ = fluid_synth_program_select(
                synth, request.fluidChannel, sfid,
                Int32(request.key.bank), Int32(request.key.program)
            )
            applied += 1
        }
        return (pinned, applied, dropped)
    }

    /// 待載入請求大約幾個（控制端看）。
    public var pendingApproxCount: Int {
        let tail = pendingWrite.load(ordering: .relaxed)
        let head = pendingRead.load(ordering: .relaxed)
        return tail &- head
    }

    /// 滿了丟掉的次數（控制端看）。
    public var pendingDroppedCount: Int {
        pendingDropped.load(ordering: .relaxed)
    }

    /// program_select 實際呼叫次數（測試斷言用；RT 唯讀路徑不碰計數）。
    public var programSelectCallCount: Int {
        programSelectCalls.load(ordering: .relaxed)
    }

    // MARK: - RT 端（SequencerEngine/MIDIPlayerEngine-RT；零配置、無鎖、永不阻塞）

    private func resetEffectMode(_ synth: OpaquePointer, port: Int, standard: MIDIStandard, fullReset: Bool) {
        guard options.proFXEnabled else {
            if fullReset {
                for c in 0..<Self.channelsPerPort {
                    let channel = Int32(port * Self.channelsPerPort + c)
                    _ = fluid_synth_all_sounds_off(synth, channel)
                    _ = fluid_synth_set_gs_drum_level(synth, channel, 0)
                }
            }
            gsMode[port] = false
            useSupplement[port] = false
            return
        }
        let gs = standard == .gs
        if fullReset || gsMode[port] != gs {
            // The native level curve may only change after silencing this port's voices.
            for c in 0..<Self.channelsPerPort {
                let channel = Int32(port * Self.channelsPerPort + c)
                _ = fluid_synth_all_sounds_off(synth, channel)
                _ = fluid_synth_set_gs_drum_level(synth, channel, gs ? 1 : 0)
            }
        }
        gsMode[port] = gs
        systemEffects[port].reset(standard: standard)
        if let c = xgEffects[port].insertionPart {
            _ = fluid_synth_set_insert_taps(synth, Int32(port * 16 + c), 0)
        }
        xgEffects[port].reset(enabled: standard == .xg)
        if useSupplement[port] {
            supplemental[port].reset()
            useSupplement[port] = false
        }
    }

    /// 完整埠出廠重設（§5.5 初始值表；MT-32 埠 PBS ±12；全 melodic；
    /// 發聲清除；效果器清線＋參數快照；主音量/調音歸零）。
    /// Program/Bank 保留（CompatEngine 不重送，§5.5 表未列）。
    public func reset(port: UInt8, standard: MIDIStandard) {
        guard let synth, port < Self.portCount else { return }
        clearDrumKeyParameters(port: port)
        let pbs: Int32 = standard == .mt32 ? 12 : 2
        // Back to Omni On / Poly for this port's group only (the group stays
        // 16 channels wide; never fluid_synth_system_reset, which re-merges all 64).
        let basic = Int32(port) * Int32(Self.channelsPerPort)
        _ = fluid_synth_reset_basic_channel(synth, basic)
        _ = fluid_synth_set_basic_channel(
            synth, basic, Int32(bitPattern: FLUID_CHANNEL_MODE_OMNION_POLY.rawValue),
            Int32(Self.channelsPerPort))
        resetEffectMode(synth, port: Int(port), standard: standard, fullReset: true)
        for c in 0..<Self.channelsPerPort {
            let fchan = Int32(port) * 16 + Int32(c)
            // The upstream system reset would affect all four ports and reselect
            // presets. Use the channel-local reset for pressure, bend, generators
            // and controller history, then restore this port's power-on defaults.
            cc(fchan, 121, 0)
            _ = fluid_synth_set_channel_type(
                synth, fchan, Int32(bitPattern: CHANNEL_TYPE_MELODIC.rawValue))
            cc(fchan, 7, 100)
            cc(fchan, 10, 64)
            // Balance + the LSB / sound-controller / legato controllers a
            // song (or StateChaser) may have left behind: this synth
            // instance is reused across songs, so none of them may leak.
            cc(fchan, 8, 64)
            cc(fchan, 40, 0)
            cc(fchan, 39, 0)
            cc(fchan, 42, 0)
            cc(fchan, 68, 0)
            for sc: Int32 in 70...79 { cc(fchan, sc, 64) }
            cc(fchan, 65, 0)
            let reverb = ChannelState.initialReverbSend(for: standard)
            reverbSends[Int(fchan)] = reverb
            cc(fchan, 91, Int32(reverb))
            cc(fchan, 93, 0)
            cc(fchan, 94, 0)
            sendRPN(fchan, paramMSB: 0, paramLSB: 0, dataMSB: pbs, dataLSB: 0)
            // Mod Depth Range 預設 50 音分＝0 半音＋64/128 半音（上游 fluid_chan.c:196）。
            sendRPN(fchan, paramMSB: 0, paramLSB: 5, dataMSB: 0, dataLSB: 64)
            chanFine[Int(fchan)] = 0
            chanCoarse[Int(fchan)] = 0
            clearNativeOffsets(Int(fchan))
            // Back to the default tuning 0/0 (shared table untouched: other ports own
            // their MTS edits; 0/0 always exists after synth creation, so no allocation).
            _ = fluid_synth_activate_tuning(synth, fchan, 0, 0, 0)
        }
        masterFine[Int(port)] = 0
        masterCoarse[Int(port)] = 0
        masterVols[Int(port)].snapTo(1.0)
        setEffectParameters(port: port, .fluidSynthDefault)
        _ = fluid_synth_reset_effects_group(synth, Int32(port))
        clearTuningCache()
    }

    public func clearDrumKeyParameters(port: UInt8) {
        guard options.proFXEnabled else { return }
        guard let synth, port < Self.portCount else { return }
        for c in 0..<Self.channelsPerPort {
            _ = fluid_synth_clear_drum_keys(synth, Int32(port) * 16 + Int32(c))
        }
        systemEffects[Int(port)].drumSends = .zero
    }

    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        guard let synth else { return }
        for timed in events {
            // sampleOffset 恆為 0（§7.2：sub-block 切分後重起算；SequencerEngine 以
            // send/render 交錯保序，FluidSynth 以其 64-frame 量子套用）。
            guard timed.channel < 16, timed.port < Self.portCount else { continue }
            let fchan = Int32(timed.port) * 16 + Int32(timed.channel)
            switch timed.event {
            case .noteOn(let note, let velocity):
                guard note < 128 else { continue }
                if velocity == 0 {
                    _ = fluid_synth_noteoff(synth, fchan, Int32(note))
                } else {
                    if let source = timed.sourceDrumKey {
                        _ = fluid_synth_noteon_mapped(synth, fchan, Int32(note), Int32(velocity), Int32(source))
                    } else {
                        _ = fluid_synth_noteon(synth, fchan, Int32(note), Int32(velocity))
                    }
                }
            case .noteOff(let note, _):
                _ = fluid_synth_noteoff(synth, fchan, Int32(note))
            case .controlChange(let controller, let value):
                // CC71–75（共鳴／放音／起音／亮度／衰減）：FluidSynth 預設調變器不使用，
                // 但 GS／XG／GM2 原機會改變音色（短音的起音尤其明顯），故換成 generator 偏移。
                if let shaping = Self.shapingGen(controller: controller) {
                    let norm = Float(Int(value) - 64) / 64
                    let idx = Int(fchan) * Self.shapedGenCount + shaping.slot
                    shapingOffset[idx] = norm * shaping.scale
                    _ = fluid_synth_set_gen(
                        synth, fchan, shaping.gen, shapingOffset[idx] + nrpnOffset[idx])
                }
                if !options.proFXEnabled {
                    if controller == 91 {
                        reverbSends[Int(fchan)] = value
                    }
                    cc(fchan, Int32(controller), Int32(value))
                    continue
                }
                // Only EFX sends apply to an assigned part; keep CC state for bypass.
                let assigned = systemEffects[Int(timed.port)].insertion.parts & (1 << timed.channel) != 0
                // Zero closes both send inputs, not the port return: existing tails ring out.
                if controller == 91 {
                    reverbSends[Int(fchan)] = value
                    if useSupplement[Int(timed.port)] {
                        supplemental[Int(timed.port)].setChannelSend(
                            channel: timed.channel, reverb: assigned ? 0 : Float(value) / 127, chorus: 0, delay: 0)
                    }
                }
                if controller == 93 || controller == 94 {
                    systemEffects[Int(timed.port)].send(
                        channel: Int(timed.channel), controller: controller, value: value)
                }
                let routed = assigned && (controller == 91 || controller == 93 || controller == 94) ? 0 : value
                cc(fchan, Int32(controller), Int32(routed))
            case .programChange(let program):
                // CompatEngine 有 presetSelection 時恆發 selectPreset；此為防禦映射。
                _ = fluid_synth_program_change(synth, fchan, Int32(program))
            case .selectPreset(let source, let bank, let program):
                guard let sfid = sfontID(for: source) else { continue }
                let key = FluidPresetKey(source: source, bank: bank, program: program)
                // 動態載入（§5）：RT 只准選已 pin 的 preset。未命中時
                // 絕不呼叫 program_select（會在此執行緒讀取樣本檔），
                // 改排進控制端佇列，等 release 窗口 pin 後再套用。
                if dynamicLoading && !hasPinnedKey(key) {
                    enqueuePending(
                        FluidPendingPreset(fluidChannel: fchan, key: key))
                    continue
                }
                programSelectCalls.wrappingAdd(1, ordering: .relaxed)
                _ = fluid_synth_program_select(
                    synth, fchan, sfid, Int32(bank), Int32(program)
                )
            case .setDrumChannel(let isDrum):
                _ = fluid_synth_set_channel_type(
                    synth, fchan,
                    Int32(
                        bitPattern: isDrum
                            ? CHANNEL_TYPE_DRUM.rawValue : CHANNEL_TYPE_MELODIC.rawValue
                    )
                )
            case .pitchBend(let value):
                _ = fluid_synth_pitch_bend(synth, fchan, Int32(value))
            case .channelPressure(let pressure):
                _ = fluid_synth_channel_pressure(synth, fchan, Int32(pressure))
            case .polyPressure(let note, let pressure):
                _ = fluid_synth_key_pressure(synth, fchan, Int32(note), Int32(pressure))
            case .pitchBendRange(let semitones, let cents):
                // cents 即原始 DATA LSB（CompatEngine 逐字回放），毋須換算。
                sendRPN(
                    fchan, paramMSB: 0, paramLSB: 0, dataMSB: Int32(semitones),
                    dataLSB: Int32(cents)
                )
            case .channelFineTuning(let cents):
                chanFine[Int(fchan)] = cents
                resendFineCoarse(fluidChannel: Int(fchan))
            case .channelCoarseTuning(let semitones):
                chanCoarse[Int(fchan)] = semitones
                resendFineCoarse(fluidChannel: Int(fchan))
            case .modDepthRange(let semitones, let cents):
                sendRPN(
                    fchan, paramMSB: 0, paramLSB: 5, dataMSB: Int32(semitones),
                    dataLSB: Int32(cents)
                )
            case .tuningSelect(let bank, let program):
                // Same as upstream RPN 00 03: activate and retune sounding notes. Upstream
                // creates a missing table here (malloc); the RT thread must not, so an
                // undefined (bank, program) stays equal temperament instead (the table
                // does not exist yet, so nothing to retune; a later select picks it up).
                if fluid_synth_tuning_dump(synth, Int32(bank), Int32(program), nil, 0, nil)
                    == FLUID_OK
                {
                    _ = fluid_synth_activate_tuning(
                        synth, fchan, Int32(bank), Int32(program), 1)
                } else {
                    _ = fluid_synth_deactivate_tuning(synth, fchan, 1)
                }
            case .sf2Generator(let gen, let data):
                nativeParameterTouched[Int(fchan)] = true
                sendSF2NRPN(fchan, gen: Int32(gen), data: Int32(data))
                if let slot = Self.shapedSlot(gen: Int32(gen)) {
                    // The NRPN write replaced the generator: remember it, re-add CC71–75.
                    let idx = Int(fchan) * Self.shapedGenCount + slot
                    nrpnOffset[idx] = fluid_synth_get_gen(synth, fchan, Int32(gen))
                    if shapingOffset[idx] != 0 {
                        _ = fluid_synth_set_gen(
                            synth, fchan, Int32(gen), shapingOffset[idx] + nrpnOffset[idx])
                    }
                }
            case .awe32Parameter(let gen, let data):
                nativeParameterTouched[Int(fchan)] = true
                sendAWE32NRPN(fchan, gen: Int32(gen), data: Int32(data))
            case .nativeParametersClear:
                if nativeParameterTouched[Int(fchan)] {
                    // Upstream CC121 wipes the channel's generator offsets; the Chase
                    // re-sends every controller / RPN / generator after this event.
                    cc(fchan, 121, 0)
                    clearNativeOffsets(Int(fchan))
                }
            case .clearChannelDrumKeyParameters:
                guard options.proFXEnabled else { continue }
                _ = fluid_synth_clear_drum_keys(synth, fchan)
                systemEffects[Int(timed.port)].drumSends[Int(timed.channel)] = 0
            case .drumKeyParameter(let key, let parameter, let value):
                guard options.proFXEnabled else { continue }
                guard key < 128, value < 128 else { continue }
                let msb: Int32 = switch parameter {
                case .cutoff: 0x14
                case .resonance: 0x15
                case .attack: 0x16
                case .decay: 0x17
                case .pitchCoarse: 0x18
                case .pitchFine: 0x19
                case .level: 0x1A
                case .pan: 0x1C
                case .reverbSend: 0x1D
                case .chorusSend: 0x1E
                case .delaySend: 0x1F
                }
                if fluid_synth_set_drum_key(synth, fchan, Int32(key), msb, Int32(value)) == 0, msb >= 0x1D {
                    systemEffects[Int(timed.port)].drumSends[Int(timed.channel)] |= 1 << (msb - 0x1D)
                }
            case .sysEx(let handle):
                // 僅 MTS 可達（CompatEngine 轉譯其餘一切）；FluidSynth 原生解析。
                // fluid_synth_sysex 要的是 F0/F7 之間的內層位元組——送全封包會被靜默忽略（handled=0）。
                guard let arena else { continue }
                let bytes = arena[handle.slice]
                guard bytes.count > 2 else { continue }
                clearTuningCache()  // tables may change behind the dedupe cache
                bytes.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    _ = (base + 1).withMemoryRebound(to: CChar.self, capacity: buf.count - 2) {
                        ptr in
                        fluid_synth_sysex(synth, ptr, Int32(buf.count - 2), nil, nil, nil, 0)
                    }
                }
            }
        }
    }

    public var supportsSongReverbScale: Bool { true }

    public func setMasterVolume(port: UInt8, _ linearGain: Float) {
        guard port < Self.portCount else { return }
        masterVols[Int(port)].setTarget(linearGain)
    }

    public func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {
        guard port < Self.portCount else { return }
        masterCoarse[Int(port)] = coarseSemitones
        masterFine[Int(port)] = fineCents
        for c in 0..<Self.channelsPerPort {
            resendFineCoarse(fluidChannel: Int(port) * 16 + c)
        }
    }

    public func setEffectParameters(port: UInt8, _ params: EffectParameters) {
        guard let synth, port < Self.portCount else { return }
        let group = Int32(port)
        guard options.proFXEnabled else {
            let off = params.reverbType == .off
            _ = fluid_synth_set_reverb_group_level(synth, group, off ? 0 : 0.7 * Double(params.reverbLevel))
            _ = fluid_synth_set_reverb_group_roomsize(synth, group, Double(params.reverbTime))
            _ = fluid_synth_set_reverb_group_pre_lpf(synth, group, 0)
            _ = fluid_synth_set_chorus_group_level(synth, group, 0.6 * Double(params.chorusLevel))
            _ = fluid_synth_set_chorus_group_speed(synth, group, min(5, max(0.1, Double(params.chorusRateHz))))
            _ = fluid_synth_set_chorus_group_depth(synth, group, Double(params.chorusDepthMs))
            return
        }
        let p = Int(port)
        // Keep existing non-XG loop tails unless chase crosses a GS mode boundary.
        if let target = params.chaseStandard,
           target == .xg || xgEffects[p].enabled || gsMode[p] != (target == .gs) {
            resetEffectMode(synth, port: p, standard: target, fullReset: false)
            _ = fluid_synth_reset_effects_group(synth, group)
        }
        let previousInsert = xgEffects[p].insertionPart
        xgEffects[p].update(params.xg)
        if previousInsert != xgEffects[p].insertionPart {
            if let c = previousInsert { _ = fluid_synth_set_insert_taps(synth, Int32(p * 16 + c), 0) }
            if let c = xgEffects[p].insertionPart { _ = fluid_synth_set_insert_taps(synth, Int32(p * 16 + c), 1) }
        }
        let effects = systemEffects[p]
        let previous = effects.insertion.parts
        effects.update(params)
        let assigned = effects.insertion.parts
        var changed = previous ^ assigned
        while changed != 0 {
            let c = changed.trailingZeroBitCount
            let channel = p * Self.channelsPerPort + c
            let bypass = assigned & (1 << c) == 0
            let reverb = bypass ? reverbSends[channel] : 0
            cc(Int32(channel), 91, Int32(reverb))
            cc(Int32(channel), 93, bypass ? Int32(effects.chorusCC[c]) : 0)
            cc(Int32(channel), 94, bypass ? Int32(effects.delayCC[c]) : 0)
            if useSupplement[p] {
                supplemental[p].snapChannelSend(channel: UInt8(c), reverb: Float(reverb) / 127, chorus: 0, delay: 0)
            }
            changed &= changed - 1
        }
        let replace = params.reverbType == .plate || params.reverbType == .delay
        let unit = supplemental[p]
        if replace != useSupplement[p] {
            if replace {
                for c in 0..<Self.channelsPerPort {
                    let value = assigned & (1 << c) == 0 ? reverbSends[p * Self.channelsPerPort + c] : 0
                    unit.snapChannelSend(channel: UInt8(c), reverb: Float(value) / 127, chorus: 0, delay: 0)
                }
            } else {
                unit.reset()
            }
            useSupplement[p] = replace
        }
        if replace {
            var fx = params
            fx.chorusLevel = 0
            fx.delayLevel = 0
            unit.updateParameters(fx)
        }
        let off = replace || params.reverbType == .off
        _ = fluid_synth_set_reverb_group_level(synth, group, off ? 0 : 0.7 * Double(params.reverbLevel))
        _ = fluid_synth_set_reverb_group_roomsize(synth, group, Double(params.reverbTime))
        _ = fluid_synth_set_reverb_group_pre_lpf(synth, group, Int32(params.gsReverbPreLPF))
        _ = fluid_synth_set_chorus_group_level(synth, group, 0.6 * Double(params.chorusLevel))
        _ = fluid_synth_set_chorus_group_speed(synth, group, min(5, max(0.1, Double(params.chorusRateHz))))
        _ = fluid_synth_set_chorus_group_depth(synth, group, Double(params.chorusDepthMs))
    }

    public func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {
        // 不可達（未宣告 .octaveTuning，CompatEngine 降級+診斷）；靜默 no-op。
    }

    /// Recently written tuning tables (bank/program + pitch hash), so
    /// repeat fold/seek chase writes of the identical table skip
    /// `fluid_synth_tune_notes` — upstream allocates a fresh tuning
    /// object per call, and fold chase runs on the render thread.
    /// Fixed-size ring: never allocates after init. Cleared whenever
    /// the synth's tables may have changed behind the cache (any SysEx
    /// through `send`, any `reset`, and `configure`).
    private struct TuningCacheEntry {
        var bank: UInt8 = 0
        var program: UInt8 = 0
        var hash: UInt64 = 0
        var valid: Bool = false
    }

    private var tuningCache = InlineArray<8, TuningCacheEntry>(
        repeating: TuningCacheEntry())
    private var tuningCacheCount = 0
    private var tuningCacheVictim = 0

    private func clearTuningCache() {
        tuningCacheCount = 0
    }

    private func tuningIsCached(bank: UInt8, program: UInt8, hash: UInt64) -> Bool {
        for index in 0..<tuningCacheCount {
            let entry = tuningCache[index]
            if entry.valid, entry.bank == bank, entry.program == program, entry.hash == hash {
                return true
            }
        }
        return false
    }

    private func rememberTuning(bank: UInt8, program: UInt8, hash: UInt64) {
        let entry = TuningCacheEntry(bank: bank, program: program, hash: hash, valid: true)
        if tuningCacheCount < 8 {
            tuningCache[tuningCacheCount] = entry
            tuningCacheCount += 1
        } else {
            tuningCache[tuningCacheVictim] = entry
            tuningCacheVictim = (tuningCacheVictim + 1) % 8
        }
    }

    private static func tuningHash(_ pitches: UnsafePointer<Double>, count: Int) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for index in 0..<count {
            hash ^= pitches[index].bitPattern
            hash &*= 0x0000_0100_0000_01b3
        }
        return hash
    }

    /// Seek/fold Chase：用上游同一個 API（單音 MTS 也是走這個）把調律表整張寫成指定音高。
    /// 表不存在時上游會新建（和線性播放時的 MTS 單音調律相同，含配置）。
    /// 內容與上次寫入相同時直接略過：上游每次呼叫都配置新的 tuning 物件，
    /// fold 在渲染執行緒上不能重複配置（見 `tuningCache`）。
    public func setTuningTable(port: UInt8, bank: UInt8, program: UInt8, cents: [Double]) {
        guard let synth, cents.count == 128, bank < 128, program < 128 else { return }
        let hash =
            cents.withUnsafeBufferPointer { buf in
                buf.baseAddress.map { Self.tuningHash($0, count: 128) }
            }
        guard let hash else { return }
        if tuningIsCached(bank: bank, program: program, hash: hash) { return }
        allKeys.withUnsafeBufferPointer { keys in
            cents.withUnsafeBufferPointer { pitches in
                _ = fluid_synth_tune_notes(
                    synth, Int32(bank), Int32(program), 128, keys.baseAddress,
                    pitches.baseAddress, 1)
            }
        }
        rememberTuning(bank: bank, program: program, hash: hash)
    }

    public func allNotesOff(port: UInt8?) {
        guard let synth else { return }
        if let port, port < Self.portCount {
            for c in 0..<Self.channelsPerPort {
                _ = fluid_synth_all_notes_off(synth, Int32(port) * 16 + Int32(c))
            }
        } else if port == nil {
            for fchan in 0..<Self.fluidChannels {
                _ = fluid_synth_all_notes_off(synth, Int32(fchan))
            }
        }
    }

    public func allSoundOff(port: UInt8?) {
        guard let synth else { return }
        if let port, port < Self.portCount {
            for c in 0..<Self.channelsPerPort {
                _ = fluid_synth_all_sounds_off(synth, Int32(port) * 16 + Int32(c))
            }
        } else if port == nil {
            for fchan in 0..<Self.fluidChannels {
                _ = fluid_synth_all_sounds_off(synth, Int32(fchan))
            }
        }
    }

    /// 一次取得乾聲與原生效果；聲道電平只看乾聲。
    /// 未 configure 時靜默零填（防禦；MIDIPlayerEngine 恆先 configure）。
    public func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        precondition(
            frameCount <= Self.maxBlockFrames, "block exceeds 4096 (E17 contract)"
        )
        guard let synth else {
            left.initialize(repeating: 0, count: frameCount)
            right.initialize(repeating: 0, count: frameCount)
            return
        }
        renderCore(synth: synth, left: left, right: right, frameCount: frameCount)
    }

    /// One block at the synth's own rate (the device rate in both tiers).
    private func renderCore(
        synth: OpaquePointer,
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        precondition(
            frameCount <= Self.maxBlockFrames, "block exceeds 4096 (E17 contract)"
        )
        for buf in dryBufs {
            buf.initialize(repeating: 0, count: frameCount)
        }
        for buf in fxBufs { buf.update(repeating: 0, count: frameCount) }
        outTable.withUnsafeMutableBufferPointer { table in
            fxTable.withUnsafeMutableBufferPointer { fx in
                _ = fluid_synth_process(
                    synth, Int32(frameCount), Int32(fx.count), fx.baseAddress,
                    Int32(table.count), table.baseAddress)
            }
        }
        if options.proFXEnabled {
            for port in 0..<Self.portCount {
                let xg = xgEffects[port]
                if xg.enabled {
                    xg.process(dry: dryBufs, fx: fxBufs, port: port, drumBus: Self.drumBus(port),
                               insertBus: Self.drumBus(port + Self.portCount),
                               drumSends: systemEffects[port].drumSends, reverb: reverbSends,
                               chorus: systemEffects[port].chorusCC, variation: systemEffects[port].delayCC,
                               count: frameCount)
                    continue
                }
                systemEffects[port].process(
                    dry: dryBufs, first: port * Self.channelsPerPort, drumBus: Self.drumBus(port),
                    left: fxBufs[port * 4 + 2], right: fxBufs[port * 4 + 3], count: frameCount)
            }
        }
        for fchan in 0..<Self.fluidChannels {
            let l = dryBufs[fchan * 2]
            let r = dryBufs[fchan * 2 + 1]
            var peakL: Float = 0
            var peakR: Float = 0
            for i in 0..<frameCount {
                peakL = max(peakL, abs(l[i]))
                peakR = max(peakR, abs(r[i]))
            }
            peaks[fchan] = (peakL, peakR)
        }
        left.initialize(repeating: 0, count: frameCount)
        right.initialize(repeating: 0, count: frameCount)
        for port in 0..<Self.portCount {
            let pL = fxBufs[port * 4]
            let pR = fxBufs[port * 4 + 1]
            let chorusL = fxBufs[port * 4 + 2]
            let chorusR = fxBufs[port * 4 + 3]
            let unit = (options.proFXEnabled && useSupplement[port]) ? supplemental[port] : nil
            if unit == nil {
                // Preserve the original summation order for native programs.
                for i in 0..<frameCount {
                    pL[i] += chorusL[i]
                    pR[i] += chorusR[i]
                }
            }
            for c in 0..<Self.channelsPerPort {
                let channel = port * Self.channelsPerPort + c
                if peaks[channel] == (0, 0) { continue }
                let dryL = dryBufs[channel * 2]
                let dryR = dryBufs[channel * 2 + 1]
                if let unit {
                    // GS voice sends are scaled once at the bus input, never on cross-sends.
                    unit.addChannelDry(channel: UInt8(c), left: dryL, right: dryR, count: frameCount,
                                       reverbInputGain: systemEffects[port].drumSends[c] & 1 == 0
                                           ? systemEffects[port].directReverbGain : 0)
                } else {
                    for i in 0..<frameCount {
                        pL[i] += dryL[i]
                        pR[i] += dryR[i]
                    }
                }
            }
            if let unit {
                if systemEffects[port].hasDrumSend(1) {
                    let bus = Self.drumBus(port)
                    unit.addChannelDry(channel: 0, left: dryBufs[bus], right: dryBufs[bus + 1],
                                       count: frameCount, sendOnly: true,
                                       reverbInputGain: systemEffects[port].directReverbGain, preScaledReverb: true)
                }
                // Overwrite the native reverb pair with dry + CC91, even for tail-only blocks.
                unit.mix(intoLeft: pL, intoRight: pR, count: frameCount)
                for i in 0..<frameCount {
                    pL[i] += chorusL[i]
                    pR[i] += chorusR[i]
                }
            }
            for i in 0..<frameCount {
                let gain = masterVols[port].next()
                left[i] += pL[i] * gain
                right[i] += pR[i] * gain
            }
        }
    }

    /// 目的頻道乾聲 peak（MIDIPlayerEngine-RT 於 render 後同執行緒讀取，免同步）。
    public func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float) {
        guard port < Self.portCount, channel < Self.channelsPerPort else { return (0, 0) }
        return peaks[Int(port) * 16 + Int(channel)]
    }

    /// 測試縫：讀回頻道 generator 值（鎖定 set_gen 語義用）。
    func channelGenForTesting(channel: Int, param: Int32) -> Float {
        guard let synth, channel < Self.fluidChannels else { return 0 }
        return fluid_synth_get_gen(synth, Int32(channel), param)
    }

    // MARK: - 私有 RT  helper（皆零配置、無鎖）

    private func cc(_ fchan: Int32, _ ctrl: Int32, _ val: Int32) {
        guard let synth else { return }
        _ = fluid_synth_cc(synth, fchan, ctrl, val)
    }

    /// RPN 寫入（FluidSynth 原生解析；結尾 null 終止保衛生）。
    private func sendRPN(
        _ fchan: Int32, paramMSB: Int32, paramLSB: Int32, dataMSB: Int32, dataLSB: Int32
    ) {
        cc(fchan, 101, paramMSB)
        cc(fchan, 100, paramLSB)
        cc(fchan, 6, dataMSB)
        cc(fchan, 38, dataLSB)
        cc(fchan, 101, 127)
        cc(fchan, 100, 127)
    }

    /// SF2 NRPN (MSB 120) generator write as one uninterrupted sequence: LSB first, MSB
    /// applies (upstream); the closing RPN null drops `nrpn_active` again.
    private func sendSF2NRPN(_ fchan: Int32, gen: Int32, data: Int32) {
        cc(fchan, 99, 120)
        cc(fchan, 98, gen)
        cc(fchan, 38, data & 0x7F)
        cc(fchan, 6, data >> 7)
        cc(fchan, 101, 127)
        cc(fchan, 100, 127)
    }

    /// AWE32 NRPN (MSB 127). Upstream applies on either data byte; MSB first (only when
    /// non-zero), LSB last so the final call carries the full 14-bit value.
    private func sendAWE32NRPN(_ fchan: Int32, gen: Int32, data: Int32) {
        cc(fchan, 99, 127)
        cc(fchan, 98, gen)
        if data >> 7 != 0 { cc(fchan, 6, data >> 7) }
        cc(fchan, 38, data & 0x7F)
        cc(fchan, 101, 127)
        cc(fchan, 100, 127)
    }

    /// 頻道+master 調音相加後送出（FluidSynth 每頻道僅一組 RPN）。
    private func resendFineCoarse(fluidChannel fchan: Int) {
        let port = fchan / 16
        let fineTotal = min(100, max(-100, chanFine[fchan] + masterFine[port]))
        let fine14 = min(16383, max(0, Int((fineTotal * 8192 / 100).rounded()) + 8192))
        sendRPN(
            Int32(fchan), paramMSB: 0, paramLSB: 1, dataMSB: Int32(fine14 >> 7),
            dataLSB: Int32(fine14 & 127)
        )
        let coarseTotal = min(63, max(-64, Int(chanCoarse[fchan]) + Int(masterCoarse[port])))
        sendRPN(
            Int32(fchan), paramMSB: 0, paramLSB: 2, dataMSB: Int32(64 + coarseTotal),
            dataLSB: 0
        )
    }

    /// CC71–75 → SF2 generator 偏移（norm＝(值−64)/64，乘 scale；單位為 generator 本身：
    /// 時間／頻率為 timecent／cent，共鳴為 cB）。CC76–78 顫音不換算（同上游）。
    private static func shapingGen(controller: UInt8) -> (gen: Int32, scale: Float, slot: Int)? {
        switch controller {
        case 71: (Int32(bitPattern: GEN_FILTERQ.rawValue), 200, 0)
        case 72: (Int32(bitPattern: GEN_VOLENVRELEASE.rawValue), 3600, 1)
        case 73: (Int32(bitPattern: GEN_VOLENVATTACK.rawValue), 3600, 2)
        case 74: (Int32(bitPattern: GEN_FILTERFC.rawValue), 9600, 3)
        case 75: (Int32(bitPattern: GEN_VOLENVDECAY.rawValue), 3600, 4)
        default: nil
        }
    }

    /// Shadow-table slot of a generator that CC71–75 also drives (nil = NRPN only).
    private static func shapedSlot(gen: Int32) -> Int? {
        for controller: UInt8 in 71...75 {
            if let shaping = shapingGen(controller: controller), shaping.gen == gen {
                return shaping.slot
            }
        }
        return nil
    }

    private func clearNativeOffsets(_ fchan: Int) {
        nativeParameterTouched[fchan] = false
        for i in 0..<Self.shapedGenCount {
            shapingOffset[fchan * Self.shapedGenCount + i] = 0
            nrpnOffset[fchan * Self.shapedGenCount + i] = 0
        }
    }

    private func sfontID(for source: PresetSourceID) -> Int32? {
        if source == Self.memoryDLSSource { return memoryFont?.sfid }
        return stackIDs.first { $0.source == source }?.sfid
    }

    // MARK: - 動態載入 RT/控制共用（SPSC；RT 生產、控制端消費）

    /// 控制端與 RT 共用：已 pin 集合是否含此 key（RT 端只讀、零配置）。
    private func hasPinnedKey(_ key: FluidPresetKey) -> Bool {
        for pinned in pinnedKeys {
            if pinned.sourceRaw == key.sourceRaw && pinned.bank == key.bank
                && pinned.program == key.program
            {
                return true
            }
        }
        return false
    }

    /// RT 寫：未命中時記錄待載入（滿了就丟掉並計數；零配置零鎖）。
    private func enqueuePending(_ request: FluidPendingPreset) {
        let cap = Self.pendingCapacity
        let tail = pendingWrite.load(ordering: .relaxed)
        let head = pendingRead.load(ordering: .acquiring)
        guard tail &- head < cap else {
            let dropped = pendingDropped.load(ordering: .relaxed)
            pendingDropped.store(dropped &+ 1, ordering: .relaxed)
            return
        }
        (pendingSlots + (tail & (cap - 1))).initialize(to: request)
        pendingWrite.store(tail &+ 1, ordering: .releasing)
    }

    /// SPSC 消費端取一顆（控制端／測試單執行緒用；deinit 共用）。
    private func drainOnePending() -> FluidPendingPreset? {
        let head = pendingRead.load(ordering: .relaxed)
        let tail = pendingWrite.load(ordering: .acquiring)
        guard head != tail else { return nil }
        let cap = Self.pendingCapacity
        let request = (pendingSlots + (head & (cap - 1))).move()
        pendingRead.store(head &+ 1, ordering: .releasing)
        return request
    }

    /// 控制端清空待載入（configure 重建時；要求呼叫時 RT 不在寫）。
    private func clearPending() {
        while drainOnePending() != nil {}
        pendingDropped.store(0, ordering: .relaxed)
    }
}
