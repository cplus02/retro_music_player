// SPDX-License-Identifier: GPL-3.0-or-later
// backend protocols (ENGINE_SPEC §7.1, verbatim).
// Thread contract: only the current exclusive owner calls send/render.

import MidiEngineCore

public protocol MIDISinkBackend: AnyObject, Sendable {
    /// Render-owned quarter-note duration in seconds.
    func setEffectBeat(_ seconds: Float)
    /// Render owner only: does this channel currently select a user-memory timbre?
    func usesCustomTimbre(port: UInt8, channel: UInt8) -> Bool
    var id: String { get }
    var displayName: String { get }
    /// 例如 FluidSynth = 4 (64ch), MT-32 = 1 (16ch)
    var supportedPortCount: Int { get }
    var capabilities: BackendCapabilities { get }

    /// Firmware-only recovery for a loop with no reversible parameter delta.
    func resetFirmwareForLoop()
    func firmwareSettleSeconds(for packet: SysExHandle) -> Double
    func reset(port: UInt8, standard: MIDIStandard)
    func send(_ events: UnsafeBufferPointer<TimedBackendEvent>)
    func setMasterVolume(port: UInt8, _ linearGain: Float)
    func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float)
    func setEffectParameters(port: UInt8, _ params: EffectParameters)
    /// 12 個音級的 cents 偏移
    func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning)
    /// nil = 所有目的埠
    func allNotesOff(port: UInt8?)
    /// nil = 所有目的埠
    func allSoundOff(port: UInt8?)
    /// Seek/fold Chase: drop the port's per-key drum overrides (no sound or
    /// effect-tail side effects). Default: nothing to clear.
    func clearDrumKeyParameters(port: UInt8)
    /// Seek/fold Chase：把 MTS 調律表寫成指定音高（128 個音鍵的 cents）。
    /// 預設：沒有 MTS 調律表可還原。
    func setTuningTable(port: UInt8, bank: UInt8, program: UInt8, cents: [Double])
}

extension MIDISinkBackend {
    public func resetFirmwareForLoop() {}
    public func firmwareSettleSeconds(for packet: SysExHandle) -> Double { 0.005 }
    public func setEffectBeat(_ seconds: Float) {}
    public func usesCustomTimbre(port: UInt8, channel: UInt8) -> Bool { false }
    public func clearDrumKeyParameters(port: UInt8) {}
    public func setTuningTable(port: UInt8, bank: UInt8, program: UInt8, cents: [Double]) {}
}

/// 軟體 PCM 合成後端（輸出至 AudioEngine 與離線 WAV 渲染器）
public protocol AudioSynthBackend: MIDISinkBackend {
    /// Fixed listening compensation, not a synthesis parameter. See TestData/Licensed/README.md.
    /// Read on adoption after configuration and arena selection; never applied to raw export.
    var listeningTrimDB: Float { get }
    var sampleRate: Double { get }
    func configure(sampleRate: Double) throws
    /// 將 frameCount 個立體聲 Float32 樣本寫入 left / right 緩衝區
    func render(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        frameCount: Int
    )
    /// whether `setSongReverbScale` really scales the synth's own
    /// reverb return (sound-stage cooperation). Default: unsupported.
    var supportsSongReverbScale: Bool { get }
    /// In-song reverb return scale (0 ... 1.5). Called by the RT owner;
    /// unsupported backends ignore it (default no-op).
    func setSongReverbScale(_ scale: Float)
}

extension AudioSynthBackend {
    public var listeningTrimDB: Float { 0 }
    public var supportsSongReverbScale: Bool { false }
    public func setSongReverbScale(_ scale: Float) {}
}

/// 實體硬體 / 虛擬埠後端（Phase 1 僅定義介面，實作於 Phase 2）
public protocol HardwareMIDIBackend: MIDISinkBackend {
    /// 以 host time 排程送出；由 HostTimeClock 驅動（§7.2 第 4 項）。
    /// The hostTime is the SUB-BLOCK start (§7.2: offsets restart at 0 per
    /// cut); per-event time = hostTime + sampleOffset in frame ticks.
    /// Without a HostTimeClock the sequencer falls back to plain `send`.
    func sendScheduled(_ events: UnsafeBufferPointer<TimedBackendEvent>, hostTime: UInt64)
}
