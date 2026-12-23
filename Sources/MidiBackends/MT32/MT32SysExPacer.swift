// SPDX-License-Identifier: GPL-3.0-or-later
// sample-counted SysEx pacer (§7.2 item 3).
//
// For live events, setup and offline folds, protect Rev.0 from MIDI buffer
// overflow with physical pacing: 31,250 bps wire time per byte plus a 40 ms guard
// gap between messages. Timing derives STRICTLY from rendered sample
// counts (advance() per render) — never wall-clock — so realtime playback
// and offline export pace identically, frame for frame.
//
// Storage is fixed: a message-header ring plus a byte ring with a fixed
// scratch staging area, all allocated once in init. Every pop immediately
// recycles its header slot and bytes, so sustained partially-drained use
// never grows, never tops out, and never drops a fittable message. All
// entry points are bounded, lock-free, and allocation-free after init.
// Overflow (a single message bigger than the arena, or more live bytes
// than it holds — absurd in practice) drops with a sticky counter.
public struct MT32SysExPacer: Sendable {
    /// MIDI wire rate: 31,250 bps = 3,125 bytes/sec at 10 bits/byte.
    public static let wireBytesPerSecond = 3125
    /// Post-SysEx guard gap (40 ms @ 48 kHz): DT1 processing time on the
    /// device (the Rev.0 overflow protection). Short MIDI messages process
    /// instantly, so only wire serialization chains them (no gap).
    public static let gapFrames: Int64 = 1920
    /// Output sample rate the frame math assumes (engine-fixed).
    public static let sampleRate: Int64 = 48_000
    public static let maxMessages = 2048
    public static let arenaBytes = 1 << 20
    /// Max messages emitted per render block (fixed per-block work cap;
    /// 64 lib calls + shadow records run well under a millisecond).
    public static let maxPopPerBlock = 64

    private struct Header {
        var offset: Int
        var length: Int
        var readyTime: Int64
        var suppressed: Bool
    }

    /// Fixed-length header ring (no append/removeAll on RT — ever).
    private var headers: [Header]
    /// Fixed-length byte ring (messages may straddle the wrap; see popDue).
    private var arena: [UInt8]
    /// Fixed-length reassembly staging for straddling messages on pop.
    private var scratch: [UInt8]
    /// Ring head: index of the oldest live header.
    private var head = 0
    /// Live header count (pending messages).
    private var liveCount = 0
    /// Next arena write offset.
    private var writePos = 0
    /// Live bytes held in the arena (exact free-space accounting).
    private var usedBytes = 0
    private var renderedSamples: Int64 = 0
    private var lastReadyTime: Int64 = 0
    private var lastSpacing: Int64 = 0
    public private(set) var droppedCount = 0

    // The firmware consumes bytes while rendering, not when a packet is submitted.
    // A seek may cancel queued packets, but cannot retract the one on the UART.
    private let waitsForWire: Bool
    private var inFlightUntil: Int64 = 0

    public init(waitsForWire: Bool = false) {
        self.waitsForWire = waitsForWire
        headers = [Header](
            repeating: Header(offset: 0, length: 0, readyTime: 0, suppressed: false),
            count: Self.maxMessages)
        arena = [UInt8](repeating: 0, count: Self.arenaBytes)
        scratch = [UInt8](repeating: 0, count: Self.arenaBytes)
    }

    /// Test seams: fixed-buffer capacities (constant for life — any growth
    /// is an RT-allocation regression; see the sustained non-empty test).
    func headerCapacityForTesting() -> Int { headers.capacity }
    func arenaCapacityForTesting() -> Int { arena.capacity }

    /// Frames to transmit `byteCount` bytes on the wire (ceiling-exact).
    public static func transmitFrames(byteCount: Int) -> Int64 {
        // ceil(bytes * 48000 / 3125).
        (Int64(byteCount) * Self.sampleRate + Int64(Self.wireBytesPerSecond) - 1)
            / Int64(Self.wireBytesPerSecond)
    }

    public var pendingCount: Int {
        liveCount == 0 && renderedSamples < inFlightUntil ? 1 : liveCount
    }
    public var pendingBytes: Int {
        var total = 0
        for slot in 0..<liveCount {
            total += headers[(head + slot) % Self.maxMessages].length
        }
        return total
    }

    public var isPacing: Bool { pendingCount > 0 }
    public var renderedSampleCount: Int64 { renderedSamples }

    /// Include the final transmission and guard time for a physical UART.
    public func framesRemaining() -> Int64 {
        guard liveCount > 0 else { return max(0, inFlightUntil - renderedSamples) }
        return max(0, lastReadyTime + (waitsForWire ? lastSpacing : 0) - renderedSamples)
    }

    /// Whether the head message is due at the current clock (headers queue
    /// in readyTime order — enqueue chains non-decreasing — so the head is
    /// always earliest).
    public var hasDue: Bool {
        liveCount > 0 && headers[head].readyTime <= renderedSamples
    }

    /// Frames until the head message matures (nil when empty; 0 when due).
    /// O(1) head peek; drives the backend's sub-block loop.
    public func framesUntilNextDue() -> Int64? {
        guard liveCount > 0 else { return nil }
        return max(0, headers[head].readyTime - renderedSamples)
    }

    /// Queues one wire message: F0-led SysEx (F0…F7 included, wire time +
    /// the 40 ms processing gap) or a short MIDI message (wire time only —
    /// shorts process instantly on real hardware too). Returns false (and
    /// counts a drop) only when the fixed storage is exhausted.
    public mutating func enqueue(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard tryEnqueue(bytes, acceleratedRestore: false) else {
            droppedCount += 1
            return false
        }
        return true
    }

    /// A restore cursor retains rejected messages for the next feed. Backpressure
    /// is not data loss; only the non-retrying live entry point counts drops.
    mutating func tryEnqueue(_ bytes: UnsafeBufferPointer<UInt8>, acceleratedRestore: Bool) -> Bool {
        guard
            !bytes.isEmpty, liveCount < Self.maxMessages,
            bytes.count <= Self.arenaBytes - usedBytes
        else {
            return false
        }
        // Chain from the previous transmission (even when already popped:
        // its bytes still occupy the wire); idle gaps collapse via max().
        // The gap travels with the PRECEDING message (SysEx processing).
        let ready = max(renderedSamples, lastReadyTime + lastSpacing)
        let offset = writePos
        writeRing(bytes)
        headers[(head + liveCount) % Self.maxMessages] = Header(
            offset: offset, length: bytes.count, readyTime: ready, suppressed: false
        )
        liveCount += 1
        usedBytes += bytes.count
        lastReadyTime = ready
        if acceleratedRestore && !waitsForWire {
            // Only immediate-mode emulators can consume faster than the UART.
            // Keep render intervals between packets (not a synchronous dump):
            // at most 64 shorts or 16 DT1s per 512 frames, fewer for large writes.
            lastSpacing = bytes[0] == 0xF0 ? 32 + Int64(bytes.count / 4) : 8
        } else {
            lastSpacing = Self.wireSpacing(status: bytes[0], count: bytes.count)
        }
        return true
    }

    private static func wireSpacing(status: UInt8, count: Int) -> Int64 {
        transmitFrames(byteCount: count) + (status == 0xF0 ? gapFrames : 0)
    }

    /// Copies bytes into the arena ring at writePos (wrapping as needed).
    private mutating func writeRing(_ bytes: UnsafeBufferPointer<UInt8>) {
        var at = writePos
        for index in 0..<bytes.count {
            arena[at] = bytes[index]
            at += 1
            if at == Self.arenaBytes { at = 0 }
        }
        writePos = at
    }

    /// Advances the sample clock (call once per render, before popping).
    public mutating func advance(frames: Int) {
        renderedSamples += Int64(max(0, frames))
    }
    /// Pops up to `max` due messages (readyTime <= now), oldest first,
    /// invoking body with each message's contiguous bytes. Returns the
    /// number popped. Every pop immediately recycles its header slot and
    /// bytes; straddling messages reassemble through the fixed scratch.
    @discardableResult
    public mutating func popDue(
        max: Int = Self.maxPopPerBlock,
        _ body: (UnsafeBufferPointer<UInt8>) -> Void
    ) -> Int {
        var popped = 0
        while popped < max, liveCount > 0,
            headers[head].readyTime <= renderedSamples
        {
            let header = headers[head]
            if !header.suppressed {
                if waitsForWire {
                    inFlightUntil = renderedSamples + Self.wireSpacing(
                        status: arena[header.offset], count: header.length)
                }
                deliver(header: header, body)
            }
            head = (head + 1) % Self.maxMessages
            liveCount -= 1
            usedBytes -= header.length
            popped += 1
        }
        if liveCount == 0 {
            // Fully drained: re-anchor both rings at zero (maximizes future
            // contiguity; indices only, no memmove, no allocation).
            head = 0
            writePos = 0
            usedBytes = 0
        }
        return popped
    }

    /// Invokes body with one live message's contiguous bytes: direct arena
    /// slice when whole, else reassembled through the fixed scratch.
    private mutating func deliver(
        header: Header, _ body: (UnsafeBufferPointer<UInt8>) -> Void
    ) {
        if header.offset + header.length <= Self.arenaBytes {
            arena.withUnsafeBufferPointer { buf in
                let base = buf.baseAddress!
                body(
                    UnsafeBufferPointer(
                        start: base + header.offset, count: header.length
                    ))
            }
            return
        }
        let firstLeg = Self.arenaBytes - header.offset
        for index in 0..<header.length {
            scratch[index] =
                index < firstLeg
                ? arena[header.offset + index] : arena[index - firstLeg]
        }
        scratch.withUnsafeBufferPointer { buf in
            body(
                UnsafeBufferPointer(
                    start: buf.baseAddress!, count: header.length
                ))
        }
    }

    /// Suppresses queued Note On messages (0x9n with velocity > 0) so
    /// allNotesOff / allSoundOff cannot be overtaken by a previously queued
    /// note-on later. Pending SysEx and state-changing shorts stay intact.
    public mutating func suppressPendingNoteOns() {
        for slot in 0..<liveCount {
            let idx = (head + slot) % Self.maxMessages
            let header = headers[idx]
            guard !header.suppressed, header.length >= 3 else { continue }
            let status = arena[header.offset]
            guard (status & 0xF0) == 0x90 else { continue }
            let velocity = arena[(header.offset + 2) % Self.arenaBytes]
            if velocity > 0 {
                headers[idx].suppressed = true
            }
        }
    }

    /// Drops all unflushed messages (seek/fold invalidation: stale state).
    public mutating func invalidate() {
        liveCount = 0
        head = 0
        writePos = 0
        usedBytes = 0
        lastReadyTime = inFlightUntil
        lastSpacing = 0
    }

}
