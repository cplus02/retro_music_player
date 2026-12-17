// SPDX-License-Identifier: GPL-3.0-or-later
// memory SoundFont loading for RMI-embedded DLS (§7.2 item 1, §11 item 3).
//
// Installs memory+file callbacks on EVERY loader (default SF2 + built-in DLS)
// via the FluidSynthBackend patch accessor `fluid_synth_get_sfloader`: pseudo-names resolve
// to retained bytes, real paths fall through to fopen (uniform: SF2 and DLS
// both load from memory or file on every loader). FluidSynth sniffs content
// (RIFF `sfbk` vs `DLS `), so names are arbitrary.
//
// All entry points are control-side only (sfload/sfunload never run on RT).
// Callbacks dispatch per-handle (memory vs FILE*); every open balances with
// exactly one close (no leaks; files stay open at most until sfunload).

import CFluidSynth
import Foundation

private struct MemHandle {
    var isFile: Bool
    var bytes: UnsafeMutablePointer<UInt8>?
    var length: Int
    var position: Int
    var file: UnsafeMutablePointer<FILE>?
}

/// Process-wide pseudo-name → bytes registry (control side only).
private final class MemoryFontRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: Data] = [:]

    static let shared = MemoryFontRegistry()

    func register(name: String, data: Data) {
        lock.withLock { entries[name] = data }
    }

    func unregister(name: String) {
        _ = lock.withLock { entries.removeValue(forKey: name) }
    }

    func lookup(name: String) -> Data? {
        lock.withLock { entries[name] }
    }
}

// MARK: - C callbacks (global, captureless; exact @convention(c) signatures)

private func memFontOpen(_ filename: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard let filename else { return nil }
    if let name = String(validatingCString: filename),
        let data = MemoryFontRegistry.shared.lookup(name: name), !data.isEmpty
    {
        let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: data.count)
        data.copyBytes(to: bytes, count: data.count)
        let handle = UnsafeMutablePointer<MemHandle>.allocate(capacity: 1)
        handle.initialize(
            to: MemHandle(isFile: false, bytes: bytes, length: data.count, position: 0, file: nil)
        )
        return UnsafeMutableRawPointer(handle)
    }
    // Real path: fopen passthrough (keeps file loading working on every
    // patched loader; read-only, closed by memFontClose).
    var file: UnsafeMutablePointer<FILE>?
    "rb".withCString { mode in
        file = fopen(filename, mode)
    }
    guard let file else { return nil }
    let handle = UnsafeMutablePointer<MemHandle>.allocate(capacity: 1)
    handle.initialize(to: MemHandle(isFile: true, bytes: nil, length: 0, position: 0, file: file))
    return UnsafeMutableRawPointer(handle)
}

private func memFontRead(
    _ buf: UnsafeMutableRawPointer?, _ count: Int64, _ handle: UnsafeMutableRawPointer?
) -> Int32 {
    guard let buf, let handle, count >= 0 else { return FLUID_FAILED }
    let h = handle.assumingMemoryBound(to: MemHandle.self)
    if h.pointee.isFile {
        guard let file = h.pointee.file else { return FLUID_FAILED }
        return fread(buf, 1, Int(count), file) == Int(count) ? FLUID_OK : FLUID_FAILED
    }
    guard let bytes = h.pointee.bytes,
        h.pointee.position + Int(count) <= h.pointee.length
    else {
        return FLUID_FAILED  // short reads fail (contract: exact count or fail)
    }
    buf.copyMemory(from: bytes + h.pointee.position, byteCount: Int(count))
    h.pointee.position += Int(count)
    return FLUID_OK
}

private func memFontSeek(
    _ handle: UnsafeMutableRawPointer?, _ offset: Int64, _ origin: Int32
) -> Int32 {
    guard let handle else { return FLUID_FAILED }
    let h = handle.assumingMemoryBound(to: MemHandle.self)
    if h.pointee.isFile {
        guard let file = h.pointee.file else { return FLUID_FAILED }
        return fseek(file, Int(offset), origin) == 0 ? FLUID_OK : FLUID_FAILED
    }
    let base: Int
    switch origin {
    case SEEK_SET:
        base = 0
    case SEEK_CUR:
        base = h.pointee.position
    case SEEK_END:
        base = h.pointee.length
    default:
        return FLUID_FAILED
    }
    let target = base + Int(offset)
    guard target >= 0, target <= h.pointee.length else { return FLUID_FAILED }
    h.pointee.position = target
    return FLUID_OK
}

private func memFontTell(_ handle: UnsafeMutableRawPointer?) -> Int64 {
    guard let handle else { return Int64(FLUID_FAILED) }
    let h = handle.assumingMemoryBound(to: MemHandle.self)
    if h.pointee.isFile {
        guard let file = h.pointee.file else { return Int64(FLUID_FAILED) }
        let pos = ftell(file)
        return pos >= 0 ? Int64(pos) : Int64(FLUID_FAILED)
    }
    return Int64(h.pointee.position)
}

private func memFontClose(_ handle: UnsafeMutableRawPointer?) -> Int32 {
    guard let handle else { return FLUID_FAILED }
    let h = handle.assumingMemoryBound(to: MemHandle.self)
    if h.pointee.isFile {
        guard let file = h.pointee.file else { return FLUID_FAILED }
        let rc = fclose(file)
        h.deinitialize(count: 1)
        h.deallocate()
        return rc == 0 ? FLUID_OK : FLUID_FAILED
    }
    h.pointee.bytes?.deallocate()
    h.deinitialize(count: 1)
    h.deallocate()
    return FLUID_OK
}

// MARK: - Installation (control side only, setup time)

/// Installs the memory+file callbacks on every loader of the synth (default
/// SF2 + built-in DLS + any custom ones). Setup-time only (no concurrent
/// sfload/sfunload — matches the accessor's own constraint).
func fluidInstallMemoryCallbacks(_ synth: OpaquePointer) {
    var index: UInt32 = 0
    while let loader = fluid_synth_get_sfloader(synth, index) {
        _ = fluid_sfloader_set_callbacks(
            loader, memFontOpen, memFontRead, memFontSeek, memFontTell, memFontClose
        )
        index += 1
    }
}

/// Registers memory bytes under a fresh pseudo-name (returned). Unregister
/// after `sfunload` (bytes must outlive the loaded font — FluidSynth is eager,
/// but retention is cheap insurance).
func fluidRegisterMemoryFont(_ data: Data) -> String {
    let name = "e16mem://\(UUID().uuidString)"
    MemoryFontRegistry.shared.register(name: name, data: data)
    return name
}

func fluidUnregisterMemoryFont(_ name: String) {
    MemoryFontRegistry.shared.unregister(name: name)
}
