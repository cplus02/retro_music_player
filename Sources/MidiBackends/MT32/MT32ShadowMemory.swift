// SPDX-License-Identifier: GPL-3.0-or-later
// E23: MT-32 memory shadow image + seek/foldback differ (§6.3/§6.4).
//
// The live shadow tracks exactly what was DELIVERED to the emulator (never
// what was merely queued): address→bytes over the linear MT-32 address
// space, plus a sticky flag for channel-specific writes (device < 0x10,
// whose chantable-dependent targets cannot be tracked). Display writes
// (0x20xxxx) are passed live but excluded (cosmetic only).
//
// A diff folds a target write list (E12 order preserved) into a second
// image, decides reset-vs-patch, then streams minimal DT1 runs — all with
// fixed storage and per-block budgets, zero heap allocation on RT.
//
// Address note: E12 stores 7-bit-padded 24-bit addresses; the shadow
// normalizes to linear (MT32EMU_MEMADDR) and converts back (SYSEXMEMADDR)
// when emitting, mirroring libmt32emu's own writeSysex routing.
import MidiCompat
import MidiEngineCore

/// Fixed-storage address image: sorted segments over a bump arena.
/// Segment count and arena bytes are capped; overflow sets a sticky flag
/// (callers fall back to the always-correct reset path).
public struct MT32MemoryImage: Sendable {
    public static let maxSegments = 256
    public static let arenaBytes = 65536

    private struct Segment {
        var start: UInt32  // linear address, inclusive
        var offset: Int  // byte offset into arena
        var length: Int
    }

    private var segments: [Segment] = []
    private var arena: [UInt8] = []
    public private(set) var overflowed = false

    public init() {
        segments.reserveCapacity(Self.maxSegments)
        arena.reserveCapacity(Self.arenaBytes)
    }

    public var isEmpty: Bool { segments.isEmpty && !overflowed }
    public var segmentCount: Int { segments.count }
    public var usedBytes: Int { arena.count }
    public mutating func clear() {
        segments.removeAll(keepingCapacity: true)
        arena.removeAll(keepingCapacity: true)
        overflowed = false
    }

    /// Value at a linear address (nil = untracked).
    public func value(atLinear address: UInt32) -> UInt8? {
        var low = 0
        var high = segments.count
        while low < high {
            let mid = (low + high) / 2
            let segment = segments[mid]
            if address < segment.start {
                high = mid
            } else if address >= segment.start + UInt32(segment.length) {
                low = mid + 1
            } else {
                return arena[segment.offset + Int(address - segment.start)]
            }
        }
        return nil
    }

    /// Records bytes at a linear address (last write wins). Overlapped old
    /// ranges are evicted (trimmed, dropped, or split) so reads never go
    /// stale; exact re-sends are skipped (no arena churn on idempotent
    /// live traffic). Returns false + flags overflow when full (callers
    /// fall back to the always-correct reset path).
    /// Backward-adjacent runs stay split (bounded segment count absorbs
    /// them; merging backward would need a second pass over the arena).
    @discardableResult
    public mutating func record<Bytes>(
        linearAddress: UInt32, bytes: Bytes
    ) -> Bool where Bytes: Collection, Bytes.Element == UInt8 {
        guard !bytes.isEmpty else { return true }
        if overflowed { return false }
        if coveredEqual(address: linearAddress, bytes: bytes) { return true }
        evictOverlaps(
            address: linearAddress, length: bytes.count
        )
        if overflowed { return false }
        for index in segments.indices {
            let segment = segments[index]
            // Forward-coalesce only when arena-contiguous (the run must
            // extend the segment's own bytes, not a stranger's: insertion
            // order is not address order, so abutting addresses need not
            // abut in the arena).
            if linearAddress == segment.start + UInt32(segment.length),
                segment.offset + segment.length == arena.count
            {
                return appendRun(segmentIndex: index, bytes: bytes)
            }
            if linearAddress < segment.start {
                break
            }
        }
        return insertSegment(address: linearAddress, bytes: bytes)
    }

    /// Whether identical bytes already cover the whole range (re-send skip).
    private func coveredEqual<Bytes>(
        address: UInt32, bytes: Bytes
    ) -> Bool where Bytes: Collection, Bytes.Element == UInt8 {
        var index = bytes.startIndex
        var at = address
        while index != bytes.endIndex {
            guard value(atLinear: at) == bytes[index] else { return false }
            bytes.formIndex(after: &index)
            at += 1
        }
        return true
    }

    /// Evicts segment ranges overlapping [address, address+length) (new
    /// write wins). Splits straddled segments (bounded: overflow flags).
    private mutating func evictOverlaps(address: UInt32, length: Int) {
        let end = address + UInt32(length)
        var index = 0
        while index < segments.count {
            let segment = segments[index]
            let segEnd = segment.start + UInt32(segment.length)
            if segEnd <= address || segment.start >= end {
                index += 1  // disjoint
                continue
            }
            if segment.start >= address, segEnd <= end {
                segments.remove(at: index)  // old inside new: drop
                continue  // do not advance (next slid down)
            }
            if segment.start < address, segEnd > end {
                // New inside old: split (bounded segment count).
                guard segments.count < Self.maxSegments else {
                    overflowed = true
                    return
                }
                let tailLength = Int(segEnd - end)
                segments[index].length = Int(address - segment.start)
                segments.insert(
                    Segment(
                        start: end, offset: segment.offset + Int(end - segment.start),
                        length: tailLength
                    ),
                    at: index + 1
                )
                index += 2
                continue
            }
            if segment.start < address {
                segments[index].length = Int(address - segment.start)  // trim tail
            } else {
                // Trim head (start moves forward; offset follows).
                let cut = Int(end - segment.start)
                segments[index].start = end
                segments[index].offset += cut
                segments[index].length -= cut
            }
            index += 1
        }
    }
    /// Sorted segment ranges (for subset walks).
    public func ranges() -> [(start: UInt32, length: Int)] {
        segments.map { ($0.start, $0.length) }
    }

    /// Range of one segment by index (allocation-free; RT streaming uses
    /// this instead of ranges()).
    public func segmentRange(at index: Int) -> (start: UInt32, length: Int)? {
        guard index < segments.count else { return nil }
        let entry = segments[index]
        return (entry.start, entry.length)
    }

    /// Byte at a segment-relative position (bounds-checked).
    public func byte(segment: Int, offset: Int) -> UInt8? {
        guard segment < segments.count else { return nil }
        let entry = segments[segment]
        guard offset < entry.length else { return nil }
        return arena[entry.offset + offset]
    }

    private mutating func appendRun<Bytes>(
        segmentIndex: Int, bytes: Bytes
    ) -> Bool where Bytes: Collection, Bytes.Element == UInt8 {
        guard arena.count + bytes.count <= Self.arenaBytes else {
            overflowed = true
            return false
        }
        arena.append(contentsOf: bytes)
        segments[segmentIndex].length += bytes.count
        return true
    }

    private mutating func insertSegment<Bytes>(
        address: UInt32, bytes: Bytes
    ) -> Bool where Bytes: Collection, Bytes.Element == UInt8 {
        guard segments.count < Self.maxSegments else {
            overflowed = true
            return false
        }
        guard arena.count + bytes.count <= Self.arenaBytes else {
            overflowed = true
            return false
        }
        let offset = arena.count
        arena.append(contentsOf: bytes)
        var at = segments.count
        while at > 0, segments[at - 1].start > address {
            at -= 1
        }
        segments.insert(
            Segment(start: address, offset: offset, length: bytes.count), at: at
        )
        return true
    }
}

/// Live shadow: what the emulator actually holds (sent-image).
/// Value type with preallocated storage; the backend owns one.
public struct MT32ShadowMemory: Sendable {
    public private(set) var image = MT32MemoryImage()
    /// Sticky: a channel-specific write was delivered (its target is
    /// chantable-dependent, so the next diff must reset + replay raw).
    public private(set) var channelSpecificSticky = false

    public init() {}

    public var isEmpty: Bool { image.isEmpty && !channelSpecificSticky }

    /// 7-bit-padded → linear (MT32EMU_MEMADDR).
    public static func linearAddress(_ padded: UInt32) -> UInt32 {
        ((padded & 0x7F00_00) >> 2) | ((padded & 0x7F00) >> 1) | (padded & 0x7F)
    }

    /// Linear → 7-bit-padded (MT32EMU_SYSEXMEMADDR).
    public static func paddedAddress(_ linear: UInt32) -> UInt32 {
        ((linear & 0x1FC0_00) << 2) | ((linear & 0x3F80) << 1) | (linear & 0x7F)
    }

    /// Reset write? (lib checks the first address byte == 0x7F.)
    public static func isResetAddress(_ padded: UInt32) -> Bool {
        (padded >> 16) == 0x7F
    }

    /// Display write? (first byte 0x20: passed live, never shadowed.)
    public static func isDisplayAddress(_ padded: UInt32) -> Bool {
        (padded >> 16) == 0x20
    }

    /// Records a message AT SEND TIME (call only once actually delivered).
    /// - Reset → image cleared (device back to ROM defaults).
    /// - Display → ignored (cosmetic).
    /// - Channel-specific (device < 0x10) → sticky flag (untrackable target).
    public mutating func noteSent<Bytes>(
        address padded: UInt32, device: UInt8, bytes: Bytes
    ) where Bytes: Collection, Bytes.Element == UInt8 {
        if Self.isResetAddress(padded) {
            resetToDefaults()
            return
        }
        if Self.isDisplayAddress(padded) { return }
        guard device >= 0x10 else {
            channelSpecificSticky = true
            return
        }
        _ = image.record(linearAddress: Self.linearAddress(padded), bytes: bytes)
    }

    public mutating func resetToDefaults() {
        image.clear()
        channelSpecificSticky = false
    }
}

// MARK: - Seek/foldback differ (streaming, bounded, zero-alloc)

/// Streams a target write list against the live shadow, emitting minimal
/// DT1 runs. Phases: scan+fold the target (bounded per step), decide
/// reset-vs-patch once, then stream runs (bounded bytes + messages per
/// step). Never touches the live shadow (it moves under sends); reset and
/// channel-specific targets fall back to ordered raw replay, which is
/// correct by construction.
public struct MT32ShadowDiffer: Sendable {
    /// Per-step budgets (fixed work caps per render block).
    public static let scanWritesPerStep = 1024
    public static let streamBytesPerStep = 1024
    public static let streamMsgsPerStep = 16
    public static let maxRunDataBytes = 256

    private enum Phase {
        case idle
        case scanning
        case streaming
    }

    private var phase = Phase.idle
    private var writes: [MT32TargetWrite] = []
    private var target = MT32MemoryImage()
    private var scanIndex = 0
    private var resetFound = false
    private var channelFound = false
    private var rawMode = false
    private var resetPending = false
    private var emitAll = false
    // Image-stream cursors (segments ascend; runs never revisit a byte).
    private var segIndex = 0
    private var byteOffset = 0
    private var runStart = 0
    private var runLength = 0
    // Raw-replay cursor.
    private var rawIndex = 0
    // Staging buffer for one outbound message (header + 256 data + cs).
    private var stage: [UInt8] = []

    public init() {
        stage.reserveCapacity(280)
    }

    public var isActive: Bool { phase != .idle }

    /// Starts a diff over target writes (RT: retains the reference only).
    /// The caller invalidates the pacer first (stale packets die).
    public mutating func begin(writes newWrites: [MT32TargetWrite]) {
        writes = newWrites
        target.clear()
        scanIndex = 0
        resetFound = false
        channelFound = false
        rawMode = false
        resetPending = false
        emitAll = false
        segIndex = 0
        byteOffset = 0
        runStart = 0
        runLength = 0
        rawIndex = 0
        phase = .scanning
    }

    /// Advances the diff by one budgeted step. The emit closure receives
    /// complete DT1 messages (F0…F7) and returns false to pause (pacer
    /// full — the cursor stays put for the next step). Returns true when
    /// the diff is fully emitted. Scanning falls straight through to
    /// streaming in the same step (no idle block between decide and the
    /// first message — delivery times must not depend on block size).
    public mutating func step(
        live: MT32ShadowMemory,
        emit: (UnsafeBufferPointer<UInt8>) -> Bool
    ) -> Bool {
        switch phase {
        case .idle:
            return true
        case .scanning:
            guard scanStep() else { return false }
            decide(live: live)
            return streamStep(live: live, emit: emit)
        case .streaming:
            return streamStep(live: live, emit: emit)
        }
    }

    /// Fold fast path: begins the diff and runs scan + decide + one stream
    /// step inline (bounded: `maxScanSteps` × 1024 writes, then one step).
    /// Lets the caller skip the freeze when nothing needs sending (the
    /// common clean fold); oversized scans simply stay active and stream
    /// over renders like a seek. RT-safe (bounded, pre-reserved).
    public mutating func beginFold(
        writes newWrites: [MT32TargetWrite], live: MT32ShadowMemory,
        maxScanSteps: Int = 4, emit: (UnsafeBufferPointer<UInt8>) -> Bool
    ) {
        begin(writes: newWrites)
        var steps = 0
        while phase == .scanning, steps < max(1, maxScanSteps) {
            guard scanStep() else {
                steps += 1
                continue
            }
            decide(live: live)
            break
        }
        if phase == .streaming {
            _ = streamStep(live: live, emit: emit)
        }
    }

    // MARK: - Scan + fold (bounded writes per step)

    private mutating func scanStep() -> Bool {
        var budget = Self.scanWritesPerStep
        while scanIndex < writes.count, budget > 0 {
            let write = writes[scanIndex]
            if MT32ShadowMemory.isResetAddress(write.address) {
                resetFound = true
                target.clear()
            } else if MT32ShadowMemory.isDisplayAddress(write.address) {
                ()  // cosmetic only; never part of the target image
            } else if write.device < 0x10 {
                channelFound = true
            } else {
                _ = target.record(
                    linearAddress: MT32ShadowMemory.linearAddress(write.address),
                    bytes: write.data
                )
            }
            scanIndex += 1
            budget -= 1
        }
        return scanIndex >= writes.count
    }

    // MARK: - Decision (single block; trivial merge walk)

    /// True when every live-tracked byte sits inside the target image.
    private func liveSubsetOfTarget(live: MT32ShadowMemory) -> Bool {
        var targetIndex = 0
        let liveCount = live.image.segmentCount
        let targetCount = target.segmentCount
        for liveIndex in 0..<liveCount {
            guard let liveRange = live.image.segmentRange(at: liveIndex) else {
                return false
            }
            let liveEnd = liveRange.start + UInt32(liveRange.length)
            while targetIndex < targetCount {
                guard let targetRange = target.segmentRange(at: targetIndex) else {
                    return false
                }
                let targetEnd = targetRange.start + UInt32(targetRange.length)
                if liveRange.start < targetRange.start {
                    return false
                }
                if liveEnd <= targetEnd {
                    break
                }
                targetIndex += 1
            }
            if targetIndex >= targetCount {
                return false
            }
        }
        return true
    }

    // MARK: - Streaming (bounded bytes + messages per step)

    private mutating func streamStep(
        live: MT32ShadowMemory,
        emit: (UnsafeBufferPointer<UInt8>) -> Bool
    ) -> Bool {
        var bytesLeft = Self.streamBytesPerStep
        var msgsLeft = Self.streamMsgsPerStep
        if resetPending {
            guard msgsLeft > 0 else { return false }
            if !emitReset(emit: emit) {
                return false
            }
            msgsLeft -= 1
            resetPending = false
        }
        if rawMode {
            return streamRaw(msgsLeft: &msgsLeft, emit: emit)
        }
        return streamImage(
            live: live, bytesLeft: &bytesLeft, msgsLeft: &msgsLeft, emit: emit
        )
    }

    /// Raw replay: original writes in order, devices preserved.
    private mutating func streamRaw(
        msgsLeft: inout Int, emit: (UnsafeBufferPointer<UInt8>) -> Bool
    ) -> Bool {
        while rawIndex < writes.count, msgsLeft > 0 {
            let write = writes[rawIndex]
            if MT32ShadowMemory.isDisplayAddress(write.address) {
                rawIndex += 1  // display never replays (cosmetic)
                continue
            }
            if !emitMessage(
                device: write.device, address: write.address, data: write.data,
                emit: emit
            ) {
                return false
            }
            rawIndex += 1
            msgsLeft -= 1
        }
        if rawIndex >= writes.count {
            phase = .idle
            return true
        }
        return false
    }

    private mutating func streamImage(
        live: MT32ShadowMemory, bytesLeft: inout Int, msgsLeft: inout Int,
        emit: (UnsafeBufferPointer<UInt8>) -> Bool
    ) -> Bool {
        // NOTE: segments ascend; each byte is visited once, so comparison
        // staleness (live moves as our own messages send) can only add
        // redundant sends in patch mode — and patch mode never replays a
        // reset, so every one of them is still correct. (Reset mode skips
        // comparison entirely: everything differs from defaults.)
        while segIndex < target.segmentCount, bytesLeft > 0 {
            guard let range = targetRange(segIndex) else { break }
            if byteOffset >= range.length {
                guard flushRun(emit: emit, msgsLeft: &msgsLeft) else { return false }
                segIndex += 1
                byteOffset = 0
                runStart = 0
                continue
            }
            guard
                let value = target.byte(segment: segIndex, offset: byteOffset)
            else { break }
            let address = range.start + UInt32(byteOffset)
            let differs = emitAll || live.image.value(atLinear: address) != value
            if differs {
                if runLength >= Self.maxRunDataBytes {
                    if !flushRun(emit: emit, msgsLeft: &msgsLeft) {
                        return false
                    }
                    continue  // retry this byte with a fresh run
                }
                if runLength == 0 {
                    runStart = byteOffset
                }
                runLength += 1
                byteOffset += 1
                bytesLeft -= 1
            } else {
                if runLength > 0 {
                    if !flushRun(emit: emit, msgsLeft: &msgsLeft) {
                        return false
                    }
                    continue  // retry this byte after the flush
                }
                byteOffset += 1
                bytesLeft -= 1
            }
            if msgsLeft <= 0 {
                return false
            }
        }
        if segIndex >= target.segmentCount {
            if runLength > 0 {
                if !flushRun(emit: emit, msgsLeft: &msgsLeft) {
                    return false
                }
            }
            phase = .idle
            return true
        }
        return false
    }

    private func targetRange(_ index: Int) -> (start: UInt32, length: Int)? {
        target.segmentRange(at: index)
    }

    /// Emits the accumulated run as one DT1 (false = pacer full, run kept).
    private mutating func flushRun(
        emit: (UnsafeBufferPointer<UInt8>) -> Bool, msgsLeft: inout Int
    ) -> Bool {
        guard runLength > 0, msgsLeft > 0 else { return runLength == 0 }
        guard let range = targetRange(segIndex) else { return false }
        let address = range.start + UInt32(runStart)
        stage.removeAll(keepingCapacity: true)
        appendDT1Header(device: 0x10)
        let padded = MT32ShadowMemory.paddedAddress(address)
        stage.append(UInt8((padded >> 16) & 0xFF))
        stage.append(UInt8((padded >> 8) & 0xFF))
        stage.append(UInt8(padded & 0xFF))
        for offset in runStart..<runStart + runLength {
            stage.append(target.byte(segment: segIndex, offset: offset) ?? 0)
        }
        stage.append(SysExDecoder.rolandChecksum(of: stage[5...]))
        stage.append(0xF7)
        let accepted = stage.withUnsafeBufferPointer(emit)
        if accepted {
            runLength = 0
            runStart = byteOffset
            msgsLeft -= 1
        }
        return accepted
    }

    /// Emits one complete DT1 (false = pacer full).
    private mutating func emitMessage(
        device: UInt8, address: UInt32, data: [UInt8],
        emit: (UnsafeBufferPointer<UInt8>) -> Bool
    ) -> Bool {
        stage.removeAll(keepingCapacity: true)
        appendDT1Header(device: device)
        stage.append(UInt8((address >> 16) & 0xFF))
        stage.append(UInt8((address >> 8) & 0xFF))
        stage.append(UInt8(address & 0xFF))
        stage.append(contentsOf: data)
        stage.append(SysExDecoder.rolandChecksum(of: stage[5...]))
        stage.append(0xF7)
        return stage.withUnsafeBufferPointer(emit)
    }

    /// Runs once when scanning completes: picks raw vs image mode and
    /// whether a leading reset is required.
    private mutating func decide(live: MT32ShadowMemory) {
        let needReset =
            resetFound || channelFound || live.channelSpecificSticky
            || live.image.overflowed || target.overflowed
            || !liveSubsetOfTarget(live: live)
        rawMode = channelFound || target.overflowed
        emitAll = needReset && !rawMode
        resetPending = needReset
        segIndex = 0
        byteOffset = 0
        runStart = 0
        runLength = 0
        rawIndex = 0
        phase = .streaming
    }

    /// All-parameters reset DT1 (1 data byte, real-file form).
    private mutating func emitReset(
        emit: (UnsafeBufferPointer<UInt8>) -> Bool
    ) -> Bool {
        stage.removeAll(keepingCapacity: true)
        appendDT1Header(device: 0x10)
        stage.append(0x7F)
        stage.append(0x00)
        stage.append(0x00)
        stage.append(0x01)
        stage.append(SysExDecoder.rolandChecksum(of: stage[5...]))
        stage.append(0xF7)
        return stage.withUnsafeBufferPointer(emit)
    }

    /// Appends F0 41 <dev> 16 12 byte-wise (an array literal may heap-allocate).
    private mutating func appendDT1Header(device: UInt8) {
        stage.append(0xF0)
        stage.append(0x41)
        stage.append(device)
        stage.append(0x16)
        stage.append(0x12)
    }
}
