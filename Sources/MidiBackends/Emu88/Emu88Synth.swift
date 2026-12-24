// SPDX-License-Identifier: GPL-3.0-or-later
import CEmu88
import Foundation
import MidiEngineCore

/// Only one owner (preparation, render or offline export) uses each context at a time.
/// 88lib's ROM registry, unlike its audio contexts, is global. Never change it in render.
final class Emu88Synth: @unchecked Sendable {
    private static let registry = NSLock()
    private let context: OpaquePointer
    let directory: URL
    let deviceKey: String
    let portCount: Int
    let name: String

    private static func device(_ key: String) -> Int32? {
        for i in 0..<emu88_get_device_count() {
            let id = emu88_get_device_id(i)
            if let raw = emu88_get_device_key(id), String(cString: raw) == key { return id }
        }
        return nil
    }

    static func modelName(_ key: String) -> String? {
        guard let id = device(key), let name = emu88_get_device_name(id) else { return nil }
        return String(cString: name)
    }

    static func available(in directory: URL, keys: [String]) -> [String] {
        registry.withLock {
            guard directory.isFileURL, emu88_set_rom_path(directory.path) == EMU88_RC_OK else {
                return []
            }
            return keys.filter { key in
                guard let id = device(key) else { return false }
                return emu88_is_device_available(id) != 0
            }
        }
    }

    /// Clean LA mode saturates new-board bus overdrive before both reverb and DAC.
    init(directory: URL, deviceKey: String, sampleRate: Double, cleanLaDAC: Bool = false) throws {
        guard sampleRate.isFinite, (8000...192000).contains(sampleRate),
            let id = Self.device(deviceKey), let ctx = emu88_create_context()
        else {
            throw EngineError.backendInitFailed("88emu: \(deviceKey)")
        }
        do {
            try Self.registry.withLock {
                try Task.checkCancellation()
                guard emu88_set_rom_path(directory.path) == EMU88_RC_OK,
                    emu88_is_device_available(id) != 0,
                    emu88_select_device(ctx, id) == EMU88_RC_OK
                else { throw EngineError.romUnavailable }
                emu88_set_stereo_output_samplerate(ctx, sampleRate)
                // The default includes factory reset and ten seconds of offline boot.
                if cleanLaDAC {
                    emu88_set_boot_flags(
                        ctx, UInt32(EMU88_BOOT_DEFAULT | EMU88_BOOT_CLEAN_LA_DAC))
                }
                guard emu88_open_synth(ctx) == EMU88_RC_OK,
                    Double(emu88_get_actual_stereo_output_samplerate(ctx)) == sampleRate
                else {
                    throw EngineError.backendInitFailed("88emu: \(deviceKey) boot")
                }
            }
            try Task.checkCancellation()
        } catch {
            emu88_free_context(ctx)
            throw error
        }
        self.directory = directory
        self.deviceKey = deviceKey
        context = ctx
        name = String(cString: emu88_get_device_name(id))
        portCount = Int(emu88_get_midi_port_count(ctx))
        // Prime the resampler and planar buffers to the largest block we pass to 88lib.
        discard(frames: 1024)
    }

    deinit { emu88_free_context(context) }

    func resetDevice() { _ = emu88_play_device_reset(context) }

    func message(_ packed: UInt32, port: UInt8 = 0) {
        guard Int(port) < portCount else { return }  // upstream otherwise folds modulo port count
        _ = emu88_play_msg_on_port(context, UInt32(port), packed)
    }

    func sysex(_ bytes: UnsafeBufferPointer<UInt8>, port: UInt8 = 0) {
        guard Int(port) < portCount, bytes.first == 0xF0, bytes.last == 0xF7,
            let length = UInt32(exactly: bytes.count)
        else { return }
        _ = emu88_play_sysex_on_port(context, UInt32(port), bytes.baseAddress, length)
    }

    func render(_ interleaved: UnsafeMutablePointer<Float>, frames: Int) {
        var pos = 0
        while pos < frames {
            let n = min(1024, frames - pos)
            emu88_render_float(context, interleaved + 2 * pos, UInt32(n))
            pos += n
        }
    }

    /// Exclusive control-side pre-roll only. Render the actual wire time before the first note.
    func discard(frames: Int) {
        var remaining = frames
        withUnsafeTemporaryAllocation(of: Float.self, capacity: 2048) { scratch in
            while remaining > 0 {
                let n = min(remaining, 1024)
                render(scratch.baseAddress!, frames: n)
                remaining -= n
            }
        }
    }
}
