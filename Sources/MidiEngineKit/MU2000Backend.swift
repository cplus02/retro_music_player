// SPDX-License-Identifier: GPL-3.0-or-later
import CMU
import CryptoKit
import Foundation
import MidiCompat
import MidiEngineCore
import MidiSequencer

final class MU2000Backend: SongClockBackend, PeakReportingBackend, @unchecked Sendable {
    let id = "mu2000"
    let listeningTrimDB: Float = -0.2
    let displayName = "S-MU2000"
    let supportedPortCount = 4
    let capabilities: BackendCapabilities = []
    private(set) var sampleRate = 48000.0
    private var chip: OpaquePointer?
    private var mask: UInt64 = 0
    private var shift: Int8 = 0
    deinit { rmp_mu_close(chip) }
    func startStreaming() { if let chip { rmp_mu_start(chip, sampleRate) } }
    func controls(muted: UInt64, transpose: Int8) {
        mask = muted
        shift = transpose
    }
    static var directory: URL {
        if let path = UserDefaults.standard.string(forKey: "MU2000ROMDirectory"), !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Retro Music Player/MU2000/rom")
    }
    static let files = [
            ("mu2000_flash.bin", "0f6b76fbdddc2acf82368d3e9da9bd45d9df895b80c058e0ba5eba3193fe55ae"),
            ("dump/xv364a0.ic49", "7869e25336cc9c6aa86e529be90fede25d8114e0363cf28bef4b75bd2e38f946"),
            ("dump/xv365a0.ic50", "f3a68e4daa19983489df5f93a65a02cd3fd28928f9a2611ab7847a4fac5b4b0c"),
            ("dump/xw848a0.ic53", "33da016c9974f771a5a8188c5fd509b037c15d572e3cc82aa230e64afd998d8d"),
            ("dump/xw849a0.ic54", "acca7f67b230ce03c81aedebc32aea49afa195add6326f380fb0ac63cf639af3")]
    static func valid(_ root: URL) -> Bool {
        return files.allSatisfy { name, expected in
            let url = root.appendingPathComponent(name).resolvingSymlinksInPath()
            guard (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == (name.hasSuffix("bin") ? 4194304 : 8388608),
                  let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == expected
        }
    }
    static var available: Bool { valid(directory) }

    func prepare(_ song: PreparedSong, _ arena: PayloadArena, original: Data?, budget: inout MemoryBudget) throws {
        let root = Self.directory
        guard Self.valid(root) else { throw EngineError.mu2000ROMUnavailable }
        try Task.checkCancellation()
        let usb = song.segments.contains { $0.events.contains { $0.event.port >= 2 } }
        guard let handle = rmp_mu_open(root.path, usb ? 1 : 0) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        rmp_mu_close(chip)
        chip = handle
        try Task.checkCancellation()
        if song.segments.count == 1, let original, original.withUnsafeBytes({ bytes in
            rmp_mu_sequence(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count) != 0
        }) { return }
        for segment in song.segments {
            for entry in segment.events {
                let e = entry.event
                if e.kind == .meta || e.kind == .escape { continue }
                let time = segment.startSeconds + segment.tempoMap.tickToSongSeconds(e.tick)
                var bytes: [UInt8]
                if e.kind == .sysEx {
                    guard let slice = e.payloadSlice else { continue }
                    bytes = Array(arena[slice])
                } else {
                    bytes = [0x80 | (e.kind.rawValue << 4) | e.channel, e.data1]
                    if e.kind != .programChange && e.kind != .channelPressure { bytes.append(e.data2) }
                }
                guard rmp_mu_add(handle, time, e.port, bytes, bytes.count) != 0 else {
                    throw CocoaError(.fileReadTooLarge)
                }
            }
        }
    }

    func synchronize(seconds: Double, secondsPerFrame: Double) {
        if let chip { rmp_mu_sync(chip, max(0, seconds), secondsPerFrame * sampleRate, mask, Int32(shift)) }
    }
    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        if let chip { rmp_mu_read(chip, left, right, Int32(frameCount), sampleRate) }
    }
    func peak(port: UInt8, channel: UInt8) -> (l: Float, r: Float) {
        guard let chip, port < 4, channel < 16 else { return (0, 0) }
        let part = Int(port) * 16 + Int(channel)
        guard mask & (1 << part) == 0 else { return (0, 0) }
        let level = rmp_mu_peak(chip, Int32(part))
        return (level, level)
    }
    func configure(sampleRate: Double) throws { self.sampleRate = sampleRate }
    func send(_ events: UnsafeBufferPointer<TimedBackendEvent>) {}
    func reset(port: UInt8, standard: MIDIStandard) {}
    func setMasterVolume(port: UInt8, _ linearGain: Float) {}
    func setMasterTuning(port: UInt8, coarseSemitones: Int8, fineCents: Float) {}
    func setEffectParameters(port: UInt8, _ params: EffectParameters) {}
    func setOctaveTuning(port: UInt8, channel: UInt8, _ tuning: OctaveTuning) {}
    func allNotesOff(port: UInt8?) {}
    func allSoundOff(port: UInt8?) {}
}

extension MIDIPlayerEngine {
    public nonisolated static func validateMU2000ROM(at directory: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) { MU2000Backend.valid(directory) }.value
    }
}
