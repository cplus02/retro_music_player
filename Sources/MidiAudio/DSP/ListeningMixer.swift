// SPDX-License-Identifier: GPL-3.0-or-later
import SharedMixer
import Synchronization

/// Persist fields, never the C struct. Legacy SoundStage presets are deliberately unrelated.
public struct MixerSettings: Codable, Equatable, Sendable {
    /// True-peak ceiling in dBFS (SharedMixer 1.4). -1 dBFS leaves 1 dB of
    /// inter-sample headroom for D/A conversion; below-ceiling material is
    /// bit-identical to a 0 dBFS ceiling.
    public static let defaultOutputCeilingDB: Float = -1
    /// Highest version this build understands; older payloads are migrated.
    private static let supportedVersions: Set<UInt32> = [1, SM_SETTINGS_VERSION]

    public private(set) var version: UInt32 = SM_SETTINGS_VERSION
    public var eqDB = [Float](repeating: 0, count: 10)
    public var reverbMix: Float = 0
    public var width: Float = 1
    public var crossfeed = false
    public var outputCeilingDB: Float = MixerSettings.defaultOutputCeilingDB

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case version, eqDB, reverbMix, width, crossfeed, outputCeilingDB
    }

    /// Field-by-field decode: payloads written before the ceiling existed have
    /// no `outputCeilingDB` key and version 1, and must keep their EQ/width.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(UInt32.self, forKey: .version) ?? 1
        eqDB = try c.decodeIfPresent([Float].self, forKey: .eqDB) ?? [Float](repeating: 0, count: 10)
        reverbMix = try c.decodeIfPresent(Float.self, forKey: .reverbMix) ?? 0
        width = try c.decodeIfPresent(Float.self, forKey: .width) ?? 1
        crossfeed = try c.decodeIfPresent(Bool.self, forKey: .crossfeed) ?? false
        outputCeilingDB =
            try c.decodeIfPresent(Float.self, forKey: .outputCeilingDB)
            ?? MixerSettings.defaultOutputCeilingDB
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(eqDB, forKey: .eqDB)
        try c.encode(reverbMix, forKey: .reverbMix)
        try c.encode(width, forKey: .width)
        try c.encode(crossfeed, forKey: .crossfeed)
        try c.encode(outputCeilingDB, forKey: .outputCeilingDB)
    }

    /// Runtime `SM_LIBRARY_VERSION` as `major.minor.patch`, decoded from 0x00MMmmpp.
    public static var libraryVersionString: String {
        let version = sm_library_version()
        return "\((version >> 16) & 0xFF).\((version >> 8) & 0xFF).\(version & 0xFF)"
    }

    public func sanitized() -> Self {
        guard Self.supportedVersions.contains(version) else { return Self() }
        var result = self
        result.version = SM_SETTINGS_VERSION
        result.eqDB = (0..<10).map { i in
            guard i < eqDB.count, eqDB[i].isFinite else { return 0 }
            return max(-12, min(12, eqDB[i]))
        }
        result.reverbMix = reverbMix.isFinite ? min(1, max(0, reverbMix)) : 0
        result.width = width.isFinite ? min(2, max(0, width)) : 1
        result.outputCeilingDB =
            outputCeilingDB.isFinite
            ? min(0, max(-6, outputCeilingDB)) : Self.defaultOutputCeilingDB
        return result
    }
}

/// Fixed-size command payload. All collection access and validation happen off the callback.
public struct MixerSnapshot: Sendable {
    fileprivate var value: sm_settings

    public init(_ settings: MixerSettings) {
        let s = settings.sanitized()
        let e = s.eqDB
        value = sm_settings(
            version: SM_SETTINGS_VERSION,
            eq_db: (e[0], e[1], e[2], e[3], e[4], e[5], e[6], e[7], e[8], e[9]),
            reverb_mix: s.reverbMix, width: s.width, master_gain: 1,
            crossfeed: s.crossfeed ? 1 : 0, output_ceiling_db: s.outputCeilingDB)
    }
}

/// One handle per render core. The render gate serializes all calls except cached queries.
final class ListeningMixer {
    private let handle: OpaquePointer?
    private var target = MixerSnapshot(MixerSettings()).value
    private let fault = Atomic<Bool>(false)
    private var remaining = 0
    let delay: Int
    let tailLimit: Int
    var failed: Bool { fault.load(ordering: .acquiring) }

    init(sampleRate: Double, capacity: Int) {
        var instance: OpaquePointer?
        // A stale binary would report a different library version than the header we built against.
        if sm_library_version() == SM_LIBRARY_VERSION,
            let rate = UInt32(exactly: sampleRate),
            sm_create(SM_API_VERSION, rate, UInt32(capacity), 0, &target, &instance) == SM_OK,
            let instance
        {
            handle = instance
            delay = Int(sm_delay_frames(instance))
            tailLimit = Int(sm_max_tail_frames(instance))
        } else {
            handle = nil
            delay = 0
            tailLimit = 0
            fault.store(true, ordering: .releasing)
        }
    }

    deinit { sm_destroy(handle) }

    func set(_ snapshot: MixerSnapshot) {
        let gain = target.master_gain
        target = snapshot.value
        target.master_gain = gain
        apply()
    }

    /// Per-song loudness gain (SharedMixer's track gain, applied before the
    /// limiter). `nil` restores the unmodified level. Control side only:
    /// SharedMixer rejects it while draining, and the caller applies it between
    /// songs rather than during playback.
    @discardableResult
    func setTrackLoudness(measuredLUFS: Float?, targetLUFS: Float) -> Int32 {
        guard let handle, !failed else { return -999 }
        return sm_set_track_loudness(handle, measuredLUFS ?? -.infinity, targetLUFS)
    }

    func setGain(_ gain: Float) {
        target.master_gain = gain.isFinite ? max(0, min(2, gain)) : 0
        apply()
    }

    private func apply() {
        // Retargets are accepted mid-drain, so the latest target always reaches the mixer.
        guard let handle, !failed else { return }
        if sm_update_settings(handle, &target) != SM_OK { fault.store(true, ordering: .releasing) }
    }

    func reset() {
        guard let handle else { return }
        // Recovery from a fault can leave the target unapplied: reset to clear the fault,
        // retarget, then reset again to settle ramps and filter history.
        let mustReapply = failed
        var ok = sm_reset(handle) == SM_OK
        if ok && mustReapply {
            ok = sm_update_settings(handle, &target) == SM_OK && sm_reset(handle) == SM_OK
        }
        fault.store(!ok, ordering: .releasing)
    }

    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        guard let handle, !failed else { return }
        if sm_process_planar(handle, l, r, UInt32(n)) != SM_OK {
            fault.store(true, ordering: .releasing)
        }
    }

    /// The song release and listening effects share one tail budget. Always flush the delay.
    func beginDrain(sourceTail: Int64) {
        remaining = delay + max(0, tailLimit - max(0, Int(sourceTail)))
    }

    func drain(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int)
        -> (written: Int, done: Bool)
    {
        guard let handle, !failed, n > 0 else { return (0, false) }
        let count = min(remaining, n)
        var written: UInt32 = 0
        var done: UInt32 = 0
        guard sm_drain_planar(handle, l, r, UInt32(count), &written, &done) == SM_OK else {
            fault.store(true, ordering: .releasing)
            return (0, false)
        }
        remaining -= Int(written)
        if target.master_gain == 0 {
            l.initialize(repeating: 0, count: count)
            r.initialize(repeating: 0, count: count)
        }
        return (Int(written), done != 0 || remaining == 0)
    }
}
