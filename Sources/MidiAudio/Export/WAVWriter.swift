// SPDX-License-Identifier: GPL-3.0-or-later
// E18: streaming RIFF/WAVE writer (16/24-bit PCM + 32-bit Float, §7.3).
//
// Writes a placeholder header, converts Float32 blocks (TPDF dither for
// integer depths), patches sizes on finalize. Enforces the 4 GiB WAV ceiling
// before every write (callers abandon + delete on breach — never a corrupt
// file). Single-threaded export use (no locking).

import Foundation
import MidiEngineCore

/// Export sample format (FLAC is Phase 2, P2-02).
public enum WAVFormat: Sendable, Equatable {
    /// 16-bit PCM + TPDF dither.
    case pcm16
    /// 24-bit PCM + TPDF dither.
    case pcm24
    /// 32-bit IEEE Float (bit-exact, no dither).
    case float32

    var tag: UInt16 {
        switch self {
        case .pcm16, .pcm24: return 1
        case .float32: return 3
        }
    }

    var bitsPerSample: UInt16 {
        switch self {
        case .pcm16: return 16
        case .pcm24: return 24
        case .float32: return 32
        }
    }

    var bytesPerFrame: Int {
        Int(bitsPerSample / 8) * 2  // stereo
    }
}

public final class WAVWriter {
    private let handle: FileHandle
    private let url: URL
    private let format: WAVFormat
    private let sampleRate: Double
    private var dither: TPDFDither
    private var frames: UInt64 = 0
    private var closed = false

    /// Creates the file (must not exist — callers own overwrite policy) and
    /// writes a placeholder header (patched by `finalize`).
    public init(
        url: URL, sampleRate: Double, format: WAVFormat, ditherSeed: UInt64? = nil
    ) throws {
        self.url = url
        self.format = format
        self.sampleRate = sampleRate
        self.dither = TPDFDither(seed: ditherSeed ?? 0x2545_F491_4F6C_DD1D)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: url.path) else {
            throw EngineError.exportFailed("create: \(url.lastPathComponent)")
        }
        self.handle = handle
        try writeHeader(dataBytes: 0)
    }

    public var framesWritten: UInt64 { frames }

    /// Converts + appends one stereo Float32 block (dithered for int depths).
    public func writeFrames(
        left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int
    ) throws {
        guard !closed, count > 0 else { return }
        let bytesPerFrame = format.bytesPerFrame
        let newBytes = UInt64(count) * UInt64(bytesPerFrame)
        let dataBytes = frames * UInt64(bytesPerFrame) + newBytes
        guard dataBytes <= UInt64(UInt32.max) else {
            throw EngineError.exportFailed("WAV exceeds 4 GiB")
        }
        var data = Data(count: Int(newBytes))
        data.withUnsafeMutableBytes { raw in
            switch format {
            case .pcm16:
                let dst = raw.bindMemory(to: Int16.self)
                for i in 0..<count {
                    // L/R interleaved (little-endian native).
                    dst[i * 2] = dither.dither16(left[i]).littleEndian
                    dst[i * 2 + 1] = dither.dither16(right[i]).littleEndian
                }
            case .pcm24:
                let dst = raw.bindMemory(to: UInt8.self)
                for i in 0..<count {
                    pack24(dither.dither24(left[i]), into: dst, at: i * 6)
                    pack24(dither.dither24(right[i]), into: dst, at: i * 6 + 3)
                }
            case .float32:
                let dst = raw.bindMemory(to: Float.self)
                for i in 0..<count {
                    dst[i * 2] = left[i]
                    dst[i * 2 + 1] = right[i]
                }
            }
        }
        try writeData(data)
        frames += UInt64(count)
    }

    private func pack24(
        _ value: Int32, into dst: UnsafeMutableBufferPointer<UInt8>, at offset: Int
    ) {
        let unsigned = UInt32(bitPattern: value)
        dst[offset] = UInt8(unsigned & 0xFF)
        dst[offset + 1] = UInt8((unsigned >> 8) & 0xFF)
        dst[offset + 2] = UInt8((unsigned >> 16) & 0xFF)
    }

    /// Patches header sizes + closes. Returns total frames. Idempotent-ish
    /// (second call is a no-op returning the count — callers finalize once).
    @discardableResult
    public func finalize() throws -> UInt64 {
        guard !closed else { return frames }
        try writeHeader(dataBytes: frames * UInt64(format.bytesPerFrame))
        try handle.synchronize()
        try handle.close()
        closed = true
        return frames
    }

    /// Closes + deletes (cancel/error path — never leaves a corrupt file).
    public func abandon() {
        guard !closed else { return }
        closed = true
        try? handle.close()
        try? FileManager.default.removeItem(at: url)
    }

    deinit {
        if !closed {
            try? handle.close()
        }
    }

    // MARK: - Header (44 bytes; sizes patched at finalize)

    private func writeHeader(dataBytes: UInt64) throws {
        precondition(dataBytes <= UInt64(UInt32.max), "4 GiB guard must fire first")
        var header = Data(count: 44)
        header.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            func tag(_ s: String, at offset: Int) {
                for (i, byte) in s.utf8.enumerated() {
                    bytes[offset + i] = byte
                }
            }
            func u32(_ value: UInt32, at offset: Int) {
                bytes[offset] = UInt8(value & 0xFF)
                bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
                bytes[offset + 2] = UInt8((value >> 16) & 0xFF)
                bytes[offset + 3] = UInt8((value >> 24) & 0xFF)
            }
            func u16(_ value: UInt16, at offset: Int) {
                bytes[offset] = UInt8(value & 0xFF)
                bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
            }
            let bits = format.bitsPerSample
            let blockAlign = UInt16(2 * bits / 8)
            let byteRate = UInt32(sampleRate.rounded()) * UInt32(blockAlign)
            tag("RIFF", at: 0)
            u32(UInt32(dataBytes + 36), at: 4)
            tag("WAVE", at: 8)
            tag("fmt ", at: 12)
            u32(16, at: 16)
            u16(format.tag, at: 20)
            u16(2, at: 22)
            u32(UInt32(sampleRate.rounded()), at: 24)
            u32(byteRate, at: 28)
            u16(blockAlign, at: 32)
            u16(bits, at: 34)
            tag("data", at: 36)
            u32(UInt32(dataBytes), at: 40)
        }
        try handle.seek(toOffset: 0)
        try writeData(header)
    }

    private func writeData(_ data: Data) throws {
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw EngineError.exportFailed("write: \(error.localizedDescription)")
        }
    }
}
