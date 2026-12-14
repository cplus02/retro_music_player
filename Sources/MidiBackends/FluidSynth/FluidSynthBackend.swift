// E16:主力 SoundFont 合成後端（§7.2 item 1）。
//
// 64 fluid channels（4 ports × 16）→ 64 獨立乾聲 stereo pairs（built-in
// reverb/chorus off）→ 每埠 PortEffectsUnit（CC91/93/94 線性發送）→ 埠 Master
// Volume（5 ms）→ 加總。Preset/drum/RPN/voiceShaping/MTS/drum-key 語義見各方法。
//
// Threading (@unchecked Sendable)：任一時刻只有目前獨占持有者可呼叫（§7.4）。
// 控制端：configure/loadSoundFontStack/loadMemoryDLS/setActiveArena/catalog 查詢。
// RT 端（E13/E19-RT）：send/render/reset/set*/allNotesOff/allSoundOff/peaks。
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
    private static let polyphony = 512
    private static let voiceScratchSize = 256
    /// Memory-DLS source id（與檔案棧 1...N 不重疊）。
    public static let memoryDLSSource = PresetSourceID(rawValue: 1000)

    public let id = "fluidsynth"
    public let displayName = "FluidSynth"
    public let supportedPortCount = 4
    /// 全宣告，唯獨 `.octaveTuning`（MTS program 管理不成比例，E09 降級+診斷）
    /// 與 `.rawSysEx`（只收轉譯後事件+MTS 透傳）。
    public let capabilities: BackendCapabilities = [
        .presetSelection, .masterVolume, .reverb, .chorus, .variationEffect,
        .mtsTuning, .voiceShaping, .sampleAccurate, .masterTuning, .drumKeyParameters,
    ]

    private var synth: OpaquePointer?
    private var settings: OpaquePointer?
    private var currentSampleRate: Double = 48_000

    // 64 stereo 乾聲（128 mono）+ process 指標表 + 4 埠暫存 + 效果器 + 音量。
    private var dryBufs: [UnsafeMutablePointer<Float>] = []
    private var outTable: [UnsafeMutablePointer<Float>?] = []
    private var portBufs: [UnsafeMutablePointer<Float>] = []  // 4 × (L, R)
    private var units: [PortEffectsUnit] = []
    private var masterVols: [LinearSmoothedGain] = []
    private var peaks: [(l: Float, r: Float)] = []

    // 調音影子（master 與頻道 RPN 相加後送出；FluidSynth 每頻道只有一組 RPN）。
    private var masterFine: [Float] = [0, 0, 0, 0]
    private var masterCoarse: [Int8] = [0, 0, 0, 0]
    private var chanFine: [Float] = []
    private var chanCoarse: [Int8] = []
    // 發送影子（setChannelSend 需三元組；E16 追蹤現值）。
    private var sendShadows: [(r: Float, c: Float, d: Float)] = []

    private struct DrumKeyOverride {
        var pitchCoarse: UInt8 = 64
        var pitchFine: UInt8 = 64
        var level: UInt8 = 127
        var pan: UInt8 = 64
        var valid: Bool = false
    }

    /// (fluidChannel × key) 覆蓋表（64×128，預配置，reset 清除）。
    private var drumTable: [DrumKeyOverride] = []
    private var voiceBuf: [OpaquePointer?] = []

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

    public init() {
        dryBufs = (0..<128).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: Self.maxBlockFrames)
            p.initialize(repeating: 0, count: Self.maxBlockFrames)
            return p
        }
        outTable = dryBufs.map { Optional($0) }
        portBufs = (0..<8).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: Self.maxBlockFrames)
            p.initialize(repeating: 0, count: Self.maxBlockFrames)
            return p
        }
        units = (0..<Self.portCount).map { _ in PortEffectsUnit() }
        masterVols = (0..<Self.portCount).map { _ in
            LinearSmoothedGain(value: 1.0, sampleRate: 48_000)
        }
        peaks = [(l: Float, r: Float)](repeating: (0, 0), count: Self.fluidChannels)
        chanFine = [Float](repeating: 0, count: Self.fluidChannels)
        chanCoarse = [Int8](repeating: 0, count: Self.fluidChannels)
        sendShadows = [(r: Float, c: Float, d: Float)](
            repeating: (0, 0, 0), count: Self.fluidChannels
        )
        drumTable = [DrumKeyOverride](
            repeating: DrumKeyOverride(), count: Self.fluidChannels * 128
        )
        voiceBuf = [OpaquePointer?](repeating: nil, count: Self.voiceScratchSize)
        pendingSlots = UnsafeMutablePointer<FluidPendingPreset>.allocate(
            capacity: Self.pendingCapacity)
    }

    deinit {
        teardownSynth()
        // 控制端才會進 deinit；先把還沒被讀走的丟掉再釋放。
        while drainOnePending() != nil {}
        pendingSlots.deallocate()
        for p in dryBufs {
            p.deinitialize(count: Self.maxBlockFrames)
            p.deallocate()
        }
        for p in portBufs {
            p.deinitialize(count: Self.maxBlockFrames)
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

    /// E19 持有所有權時的預設路徑（靜態載入；測試與既有呼叫端不變）。
    public func configure(sampleRate: Double) throws {
        try configure(sampleRate: sampleRate, dynamicSampleLoading: false)
    }

    /// 建立（或重建）synth + 效果器並自動重載音色棧（sfont_id 會變，
    /// PresetSourceID 按載入順序保持穩定，E09 catalog 不受影響）。
    /// E19 只在持有所有權時呼叫（§7.4；實務上 48 kHz 建一次不再動）。
    public func configure(sampleRate: Double, dynamicSampleLoading: Bool) throws {
        teardownSynth()
        currentSampleRate = sampleRate
        dynamicLoading = dynamicSampleLoading
        pinnedKeys = []
        clearPending()
        guard let settings = new_fluid_settings() else {
            throw EngineError.backendInitFailed("fluid_settings")
        }
        self.settings = settings
        fluid_settings_setnum(settings, "synth.sample-rate", sampleRate)
        fluid_settings_setint(settings, "synth.midi-channels", Int32(Self.fluidChannels))
        fluid_settings_setint(settings, "synth.audio-groups", Int32(Self.fluidChannels))
        fluid_settings_setint(settings, "synth.audio-channels", Int32(Self.fluidChannels))
        fluid_settings_setint(settings, "synth.reverb.active", 0)
        fluid_settings_setint(settings, "synth.chorus.active", 0)
        fluid_settings_setint(settings, "synth.threadsafe-api", 0)
        fluid_settings_setint(settings, "synth.polyphony", Int32(Self.polyphony))
        fluid_settings_setint(
            settings, "synth.dynamic-sample-loading", dynamicSampleLoading ? 1 : 0)
        guard let synth = Self.newSynthSerialized(settings) else {
            throw EngineError.backendInitFailed("fluid_synth")
        }
        self.synth = synth
        fluidInstallMemoryCallbacks(synth)
        for unit in units {
            unit.configure(sampleRate: sampleRate, maxBlockFrames: Self.maxBlockFrames)
        }
        masterVols = (0..<Self.portCount).map { _ in
            LinearSmoothedGain(value: 1.0, sampleRate: sampleRate)
        }
        masterFine = [0, 0, 0, 0]
        masterCoarse = [0, 0, 0, 0]
        chanFine = [Float](repeating: 0, count: Self.fluidChannels)
        chanCoarse = [Int8](repeating: 0, count: Self.fluidChannels)
        sendShadows = [(r: Float, c: Float, d: Float)](
            repeating: (0, 0, 0), count: Self.fluidChannels
        )
        drumTable = [DrumKeyOverride](
            repeating: DrumKeyOverride(), count: Self.fluidChannels * 128
        )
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

    /// 載入音色棧（同檔只載一次；回傳各來源 catalog 供 E09）。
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
            synth: synth, fonts: stackIDs.map { ($0.sfid, $0.source) }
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
            synth: synth, fonts: [(sfid, Self.memoryDLSSource)]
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

    /// 空棧檢查（E19 以此回 `EngineError.noSoundFont`，§5.4 item 4）。
    public var isStackEmpty: Bool { stackIDs.isEmpty && memoryFont == nil }

    /// 當前曲目 arena（MTS SysEx 解析用；E19 每曲設定，unload 清除）。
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

    // MARK: - RT 端（E13/E19-RT；零配置、無鎖、永不阻塞）

    /// 完整埠出廠重設（§5.5 初始值表；MT-32 埠 PBS ±12；全 melodic；
    /// 發聲清除；gen/drum 覆蓋清除；效果器清線＋參數快照；主音量/調音歸零）。
    /// Program/Bank 保留（E09 不重送，§5.5 表未列）。
    public func reset(port: UInt8, standard: MIDIStandard) {
        guard let synth, port < Self.portCount else { return }
        let pbs: Int32 = standard == .mt32 ? 12 : 2
        for c in 0..<Self.channelsPerPort {
            let fchan = Int32(port) * 16 + Int32(c)
            _ = fluid_synth_all_sounds_off(synth, fchan)
            _ = fluid_synth_set_channel_type(
                synth, fchan, Int32(bitPattern: CHANNEL_TYPE_MELODIC.rawValue))
            cc(fchan, 7, 100)
            cc(fchan, 11, 127)
            cc(fchan, 10, 64)
            // Balance + the LSB / sound-controller / legato controllers a
            // song (or StateChaser) may have left behind: this synth
            // instance is reused across songs, so none of them may leak.
            cc(fchan, 8, 64)
            cc(fchan, 40, 0)
            cc(fchan, 39, 0)
            cc(fchan, 42, 0)
            cc(fchan, 43, 127)
            cc(fchan, 2, 0)
            cc(fchan, 4, 0)
            cc(fchan, 68, 0)
            for sc: Int32 in 70...79 { cc(fchan, sc, 64) }
            cc(fchan, 1, 0)
            cc(fchan, 64, 0)
            cc(fchan, 66, 0)
            cc(fchan, 67, 0)
            cc(fchan, 69, 0)
            cc(fchan, 5, 0)
            cc(fchan, 65, 0)
            cc(fchan, 91, 40)
            cc(fchan, 93, 0)
            cc(fchan, 94, 0)
            units[Int(port)].snapChannelSend(
                channel: UInt8(c), reverb: 40 / 127, chorus: 0, delay: 0
            )
            sendShadows[Int(fchan)] = (40 / 127, 0, 0)
            _ = fluid_synth_pitch_bend(synth, fchan, 8192)
            sendRPN(fchan, paramMSB: 0, paramLSB: 0, dataMSB: pbs, dataLSB: 0)
            sendRPN(fchan, paramMSB: 0, paramLSB: 1, dataMSB: 64, dataLSB: 0)
            sendRPN(fchan, paramMSB: 0, paramLSB: 2, dataMSB: 64, dataLSB: 0)
            sendRPN(fchan, paramMSB: 0, paramLSB: 5, dataMSB: 0, dataLSB: 0)
            chanFine[Int(fchan)] = 0
            chanCoarse[Int(fchan)] = 0
            clearGenOverrides(fchan)
        }
        for k in 0..<16 * 128 {
            drumTable[Int(port) * 16 * 128 + k].valid = false
        }
        masterFine[Int(port)] = 0
        masterCoarse[Int(port)] = 0
        masterVols[Int(port)].snapTo(1.0)
        units[Int(port)].reset()
        units[Int(port)].snapParameters(.powerOnDefault)
    }

    /// Seek/fold Chase：只清該埠的逐鍵鼓覆蓋表（不動發聲、效果器殘響、
    /// 通道 gen 覆蓋；Chase 之後會重送目標狀態自己的鼓鍵項目）。
    public func clearDrumKeyParameters(port: UInt8) {
        guard port < Self.portCount, !drumTable.isEmpty else { return }
        let base = Int(port) * 16 * 128
        for k in 0..<16 * 128 {
            drumTable[base + k].valid = false
        }
    }

    public func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {
        guard let synth else { return }
        for timed in events {
            // sampleOffset 恆為 0（§7.2：sub-block 切分後重起算；E13 以
            // send/render 交錯保序，FluidSynth 以其 64-frame 量子套用）。
            guard timed.port < Self.portCount else { continue }
            let fchan = Int32(timed.port) * 16 + Int32(timed.channel)
            switch timed.event {
            case .noteOn(let note, let velocity):
                if velocity == 0 {
                    _ = fluid_synth_noteoff(synth, fchan, Int32(note))
                } else {
                    _ = fluid_synth_noteon(synth, fchan, Int32(note), Int32(velocity))
                    applyDrumOverrides(fluidChannel: Int(fchan), key: note)
                }
            case .noteOff(let note, _):
                _ = fluid_synth_noteoff(synth, fchan, Int32(note))
            case .controlChange(let controller, let value):
                if controller == 91 || controller == 93 || controller == 94 {
                    var shadow = sendShadows[Int(fchan)]
                    let level = Float(value) / 127
                    if controller == 91 {
                        shadow.r = level
                    } else if controller == 93 {
                        shadow.c = level
                    } else {
                        shadow.d = level
                    }
                    sendShadows[Int(fchan)] = shadow
                    units[Int(timed.port)].setChannelSend(
                        channel: timed.channel, reverb: shadow.r, chorus: shadow.c,
                        delay: shadow.d
                    )
                }
                // 91/93/94 照常轉送（內建效果已關，無雙重套用；保 SF2
                // modulator 與 CC 狀態一致）。
                cc(fchan, Int32(controller), Int32(value))
            case .programChange(let program):
                // E09 有 presetSelection 時恆發 selectPreset；此為防禦映射。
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
                // cents 即原始 DATA LSB（E09 逐字回放），毋須換算。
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
            case .voiceShaping(let parameter, let value):
                let (gen, scale) = Self.shapingGen(parameter)
                _ = fluid_synth_set_gen(synth, fchan, gen, value * scale)
            case .drumKeyParameter(let key, let parameter, let value):
                // 只存表（§5.5：僅覆蓋「後續」Note On；即時聲不動）。
                var entry = drumTable[Int(fchan) * 128 + Int(key)]
                switch parameter {
                case .pitchCoarse:
                    entry.pitchCoarse = value
                case .pitchFine:
                    entry.pitchFine = value
                case .level:
                    entry.level = value
                case .pan:
                    entry.pan = value
                }
                entry.valid = true
                drumTable[Int(fchan) * 128 + Int(key)] = entry
            case .sysEx(let handle):
                // 僅 MTS 可達（E09 轉譯其餘一切）；FluidSynth 原生解析。
                // fluid_synth_sysex 要的是 F0/F7 之間的內層位元組——送全封包會被靜默忽略（handled=0）。
                guard let arena else { continue }
                let bytes = arena[handle.slice]
                guard bytes.count > 2 else { continue }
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

    /// Scales every port's reverb return (chorus / delay untouched).
    public func setSongReverbScale(_ scale: Float) {
        for unit in units { unit.setReverbReturnScale(scale) }
    }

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
        guard port < Self.portCount else { return }
        units[Int(port)].updateParameters(params)
    }

    public func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {
        // 不可達（未宣告 .octaveTuning，E09 降級+診斷）；靜默 no-op。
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

    /// 渲染一塊：乾聲 process → 逐頻道 peak → 逐埠效果+音量 → 加總輸出。
    /// 未 configure 時靜默零填（防禦；E19 恆先 configure）。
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
        for buf in dryBufs {
            buf.initialize(repeating: 0, count: frameCount)
        }
        outTable.withUnsafeMutableBufferPointer { table in
            _ = fluid_synth_process(synth, Int32(frameCount), 0, nil, 128, table.baseAddress)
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
            for c in 0..<Self.channelsPerPort {
                let fchan = port * 16 + c
                // Fully silent channels add nothing to the dry sum or sends;
                // `mix` still advances their send ramps by the whole block
                // (exact chunk advance), so skipping keeps the output and the
                // smoother state bit-identical.
                let p = peaks[fchan]
                if p.l == 0 && p.r == 0 { continue }
                units[port].addChannelDry(
                    channel: UInt8(c), left: dryBufs[fchan * 2], right: dryBufs[fchan * 2 + 1],
                    count: frameCount
                )
            }
            let pL = portBufs[port * 2]
            let pR = portBufs[port * 2 + 1]
            units[port].mix(intoLeft: pL, intoRight: pR, count: frameCount)
            for i in 0..<frameCount {
                let gain = masterVols[port].next()
                left[i] += pL[i] * gain
                right[i] += pR[i] * gain
            }
        }
    }

    /// 目的頻道乾聲 peak（E19-RT 於 render 後同執行緒讀取，免同步）。
    public func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float) {
        guard port < Self.portCount, channel < Self.channelsPerPort else { return (0, 0) }
        return peaks[Int(port) * 16 + Int(channel)]
    }

    /// 測試縫：讀回頻道 generator 值（鎖定 set_gen 語義用）。
    public func channelGenForTesting(channel: Int, param: Int32) -> Float {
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

    private static func shapingGen(_ parameter: VoiceShapingParameter) -> (gen: Int32, scale: Float)
    {
        switch parameter {
        case .filterCutoff:
            return (Int32(bitPattern: GEN_FILTERFC.rawValue), 9600)
        case .filterResonance:
            return (Int32(bitPattern: GEN_FILTERQ.rawValue), 200)
        case .attackTime:
            return (Int32(bitPattern: GEN_VOLENVATTACK.rawValue), 3600)
        case .decayTime:
            return (Int32(bitPattern: GEN_VOLENVDECAY.rawValue), 3600)
        case .releaseTime:
            return (Int32(bitPattern: GEN_VOLENVRELEASE.rawValue), 3600)
        case .vibratoRate:
            return (Int32(bitPattern: GEN_VIBLFOFREQ.rawValue), 2400)
        case .vibratoDepth:
            return (Int32(bitPattern: GEN_VIBLFOTOPITCH.rawValue), 600)
        case .vibratoDelay:
            return (Int32(bitPattern: GEN_VIBLFODELAY.rawValue), 3600)
        }
    }

    /// System Reset 歸零 8 組 shaping（set_gen 設 0＝無偏移；語義由測試鎖定）。
    private func clearGenOverrides(_ fchan: Int32) {
        guard let synth else { return }
        let gens: [UInt32] = [
            GEN_FILTERFC.rawValue, GEN_FILTERQ.rawValue, GEN_VOLENVATTACK.rawValue,
            GEN_VOLENVDECAY.rawValue, GEN_VOLENVRELEASE.rawValue, GEN_VIBLFOFREQ.rawValue,
            GEN_VIBLFOTOPITCH.rawValue, GEN_VIBLFODELAY.rawValue,
        ]
        for raw in gens {
            _ = fluid_synth_set_gen(synth, fchan, Int32(bitPattern: raw), 0)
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
            { return true }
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

    /// 鼓鍵覆蓋套用（S02 Spike 1 模式：voicelist 找聲 → gen_set →
    /// update_param → 二次 voicelist flush；零配置已實證）。
    private func applyDrumOverrides(fluidChannel fchan: Int, key: UInt8) {
        guard let synth else { return }
        let entry = drumTable[fchan * 128 + Int(key)]
        guard entry.valid else { return }
        voiceBuf.withUnsafeMutableBufferPointer { buf in
            buf.initialize(repeating: nil)
            guard let base = buf.baseAddress else { return }
            fluid_synth_get_voicelist(synth, base, Int32(buf.count), -1)
            for slot in 0..<buf.count {
                guard let voice = buf[slot] else { break }
                guard fluid_voice_get_channel(voice) == Int32(fchan),
                    fluid_voice_get_key(voice) == Int32(key)
                else { continue }
                fluid_voice_gen_set(
                    voice, Int32(bitPattern: GEN_COARSETUNE.rawValue),
                    Float(Int(entry.pitchCoarse) - 64)
                )
                fluid_voice_update_param(voice, Int32(bitPattern: GEN_COARSETUNE.rawValue))
                fluid_voice_gen_set(
                    voice, Int32(bitPattern: GEN_FINETUNE.rawValue),
                    Float(Int(entry.pitchFine) - 64) * 100 / 64
                )
                fluid_voice_update_param(voice, Int32(bitPattern: GEN_FINETUNE.rawValue))
                fluid_voice_gen_set(
                    voice, Int32(bitPattern: GEN_ATTENUATION.rawValue),
                    Float(127 - Int(entry.level)) * 960 / 127
                )
                fluid_voice_update_param(voice, Int32(bitPattern: GEN_ATTENUATION.rawValue))
                if entry.pan != 0 {  // 0 保留預設（§5.5）
                    fluid_voice_gen_set(
                        voice, Int32(bitPattern: GEN_PAN.rawValue),
                        Float(Int(entry.pan) - 64) * 500 / 63  // GEN_PAN −500…+500, 64 → centre
                    )
                    fluid_voice_update_param(voice, Int32(bitPattern: GEN_PAN.rawValue))
                }
            }
            // flush：借一次 synth 級呼叫提交 staging（threadsafe-api=0 下
            // lock-free；見 S02）。
            var dummy: OpaquePointer? = nil
            withUnsafeMutablePointer(to: &dummy) { ptr in
                fluid_synth_get_voicelist(synth, ptr, 1, -1)
            }
        }
    }
}
