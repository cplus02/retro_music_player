// SPDX-License-Identifier: GPL-3.0-or-later
// pre-sized same-key overlap accounting (ENGINE_SPEC §6.2.1).
//
// Load-time `scan` walks the merged stream once (modeling sustain-held
// Offs) to size one flat slot array; the render loop then pushes/pops ring
// records with zero allocation. Muted/skipped notes still consume slots
// (their late Offs must find a record to consume), so the scan counts every
// On/Off including muted ones. Depths model the LIVE record lifetime:
// records leave a FIFO only on a matching Off (count > 0) or
// `releaseAllSounding` (segment end / loop fold / stop / seek), so scan
// never clears unmatched/held/pedals at SysEx resets — live dispatch does
// not either (batch-4 F2: the old epoch-clearing scan undercounted depth
// and overflowed at runtime). Sustainability-held modeling may overcount
// slightly (live pops at Off time), which is safe. As a safety net for any
// residual scan/live divergence, `noteOn` degrades instead of trapping:
// overflow evicts the oldest same-key record, unseen keys are dropped
// (their Off takes the orphan path), each diagnosed once per load.

import MidiEngineCore

public struct ActiveNoteTracker: Sendable {
    /// One pushed record: what was actually sent (`-1` = muted/transposed
    /// out of range, never sent) and whether it was released early.
    public struct Slot: Sendable, Equatable {
        public var sentPitch: Int8
        public var released: Bool
        /// Note-on velocity (1...127) for notes that may be re-struck when
        /// playback resumes from pause; `0` marks a one-shot (percussion)
        /// that must never be chased.
        public var velocity: UInt8
        /// Cut by a pause (Off already sent, `released` also set) and owed a
        /// re-strike on resume. Cleared by anything that kills the note for
        /// good (mute, seek, transpose, clear).
        public var paused: Bool

        public init(
            sentPitch: Int8, released: Bool, velocity: UInt8 = 0, paused: Bool = false
        ) {
            self.sentPitch = sentPitch
            self.released = released
            self.velocity = velocity
            self.paused = paused
        }
    }

    public enum NoteOffAction: Sendable, Equatable {
        /// A sent, unreleased note: Off goes to the recorded pitch now.
        case send(pitch: UInt8)
        /// A skipped/released note: record consumed, nothing sent.
        case consume
        /// No record (orphan Off): caller sends the raw Off + diagnoses.
        case orphan
    }

    public enum NoteOnOutcome: Sendable, Equatable {
        /// Recorded normally.
        case recorded
        /// FIFO was full: the oldest same-key record was evicted (no Off
        /// sent for it — the new On already covers that source key) and
        /// the new record took its place.
        case overflowEvictedOldest
        /// Key was never sized by the load-time scan (route changed without
        /// recompute, or scan/live divergence): nothing recorded.
        case unseenKeyDropped
    }

    private struct FIFO: Sendable {
        var packed: UInt32
        var start: Int
        var capacity: Int
        var head: Int
        var count: Int
    }

    /// Packed (backend, port, channel, sourceKey) -> FIFO index. Built at
    /// load; the render loop only reads (no allocation, no ARC traffic).
    private var index: [UInt32: Int]
    private var fifos: [FIFO]
    private var slots: [Slot]
    // Per routed channel, the last FIFO slot to trigger each mapped drum.
    // Retire displaced hits without removing their matching Off records.
    private var drumBase: [UInt32: Int] = [:]
    private var drumSlots: [Int] = []
    /// Velocity of the record popped by the latest `.send` Off (0 = one-shot).
    public private(set) var lastOffVelocity: UInt8 = 0

    private init(index: [UInt32: Int], fifos: [FIFO], slots: [Slot]) {
        self.index = index
        self.fifos = fifos
        self.slots = slots
        for fifo in fifos {
            let channel = Self.prefix(fifo.packed)
            if drumBase[channel] == nil { drumBase[channel] = drumBase.count * 128 }
        }
        drumSlots = Array(repeating: -1, count: drumBase.count * 128)
    }

    /// Scans the merged stream for worst-case depths and pre-sizes the
    /// tracker, charging `MemoryBudget` (throws `limitExceeded` when over).
    public static func scan(
        events: [MergedEvent],
        routing: PortRouting,
        budget: inout MemoryBudget
    ) throws -> ActiveNoteTracker {
        var unmatched: [UInt32: Int] = [:]
        var depths: [UInt32: Int] = [:]
        var held: [UInt32: Int] = [:]  // packed key -> sustain-held Off count
        var pedals: [UInt32: UInt8] = [:]  // dest-channel prefix -> CC64/CC66 bits
        for merged in events {
            let event = merged.event
            switch event.kind {
            case .noteOn:
                guard let packed = packedKey(event: event, routing: routing) else { continue }
                let next = unmatched[packed, default: 0] + 1
                unmatched[packed] = next
                depths[packed] = max(depths[packed, default: 0], next)
            case .noteOff:
                guard let packed = packedKey(event: event, routing: routing) else { continue }
                if pedals[prefix(packed), default: 0] != 0 {
                    held[packed, default: 0] += 1
                } else {
                    unmatched[packed] = max(0, unmatched[packed, default: 0] - 1)
                }
            case .controlChange where event.data1 == 64 || event.data1 == 66:
                guard let dest = routed(event: event, routing: routing) else { continue }
                let key = UInt32(dest.backend) << 16 | UInt32(dest.port) << 8 | UInt32(dest.channel)
                let bit: UInt8 = event.data1 == 64 ? 0x01 : 0x02
                if event.data2 >= 64 {
                    pedals[key, default: 0] |= bit
                } else {
                    pedals[key, default: 0] &= ~bit
                    if pedals[key, default: 0] == 0 {
                        for (packed, count) in held where prefix(packed) == key {
                            unmatched[packed] = max(0, unmatched[packed, default: 0] - count)
                            held[packed] = 0
                        }
                    }
                }
            // NOTE: no SysEx epoch clear — live dispatch never discards
            // tracker records on resets (only releaseAllSounding does), so
            // scan depths must accumulate across resets to bound live depth.
            default:
                break
            }
        }
        var index: [UInt32: Int] = [:]
        index.reserveCapacity(depths.count)
        var fifos: [FIFO] = []
        fifos.reserveCapacity(depths.count)
        var total = 0
        for packed in depths.keys.sorted() {
            index[packed] = fifos.count
            fifos.append(
                FIFO(packed: packed, start: total, capacity: depths[packed]!, head: 0, count: 0))
            total += depths[packed]!
        }
        // Slots (4 bytes each) + FIFO headers + dictionary internals (generous).
        try budget.reserve(
            total * MemoryLayout<Slot>.stride + fifos.count * 96, context: "ActiveNoteTracker.scan")
        let channels = Set(depths.keys.map { prefix($0) }).count
        try budget.reserve(channels * (128 * MemoryLayout<Int>.stride + 96), context: "drum keys")
        return ActiveNoteTracker(
            index: index, fifos: fifos,
            slots: [Slot](repeating: Slot(sentPitch: -1, released: false), count: total)
        )
    }

    /// FIFO capacity for a key (test seam + telemetry sizing).
    public func capacity(packed: UInt32) -> Int {
        guard let at = index[packed] else { return 0 }
        return fifos[at].capacity
    }
    /// Pushes a sent (`0...127`) or skipped (`-1`) record. Scan/live
    /// divergence degrades instead of trapping (file content must never
    /// terminate the render thread): overflow evicts the oldest same-key
    /// record, unseen keys are dropped (their Off takes the orphan path).
    /// The `assert`s keep the fail-fast signal in debug builds only.
    @discardableResult
    public mutating func noteOn(
        packed: UInt32, sentPitch: Int8, mappedDrum: Bool = false, velocity: UInt8 = 0
    ) -> NoteOnOutcome {
        guard let at = index[packed] else {
            assert(false, "note key unseen at load (route changed without recompute?)")
            return .unseenKeyDropped
        }
        var fifo = fifos[at]
        guard fifo.capacity > 0 else {
            assert(false, "note key unseen at load (route changed without recompute?)")
            return .unseenKeyDropped
        }
        var outcome: NoteOnOutcome = .recorded
        if fifo.count >= fifo.capacity {
            assert(false, "note FIFO overflow (route changed without recompute?)")
            let evictPosition = fifo.start + fifo.head
            if slots[evictPosition].sentPitch >= 0,
                let base = drumBase[Self.prefix(packed)]
            {
                let key = base + Int(slots[evictPosition].sentPitch)
                if drumSlots[key] == evictPosition { drumSlots[key] = -1 }
            }
            fifo.head = (fifo.head + 1) % fifo.capacity
            fifo.count -= 1
            outcome = .overflowEvictedOldest
        }
        let position = fifo.start + (fifo.head + fifo.count) % fifo.capacity
        if mappedDrum, sentPitch >= 0, let base = drumBase[Self.prefix(packed)] {
            let key = base + Int(sentPitch)
            let prior = drumSlots[key]
            if prior >= 0 { slots[prior].released = true }
            drumSlots[key] = position
        }
        slots[position] = Slot(
            sentPitch: sentPitch, released: false, velocity: velocity
        )
        fifo.count += 1
        fifos[at] = fifo
        return outcome
    }

    /// Pops the oldest record: sent + unreleased notes fire immediately,
    /// skipped/released notes just consume, empty means orphan.
    public mutating func noteOff(packed: UInt32) -> NoteOffAction {
        guard let at = index[packed], fifos[at].count > 0 else { return .orphan }
        let position = fifos[at].start + fifos[at].head
        let slot = slots[position]
        if slot.sentPitch >= 0, let base = drumBase[Self.prefix(packed)] {
            let key = base + Int(slot.sentPitch)
            if drumSlots[key] == position { drumSlots[key] = -1 }
        }
        fifos[at].head = (fifos[at].head + 1) % fifos[at].capacity
        fifos[at].count -= 1
        if slot.sentPitch >= 0, !slot.released {
            lastOffVelocity = slot.velocity
            return .send(pitch: UInt8(slot.sentPitch))
        }
        return .consume
    }

    /// Calls `body` for every sounding record (sent, unreleased) under the
    /// prefix/mask. Non-destructive (telemetry uses this); zero allocation.
    public func forEachSounding(
        prefix: UInt32, mask: UInt32, _ body: (UInt32, UInt8) -> Void
    ) {
        for fifo in fifos where fifo.packed & mask == prefix {
            for offset in 0..<fifo.count {
                let slot = slots[fifo.start + (fifo.head + offset) % fifo.capacity]
                if slot.sentPitch >= 0, !slot.released {
                    body(fifo.packed, UInt8(slot.sentPitch))
                }
            }
        }
    }

    /// Marks every unpopped record under the prefix/mask released (their late
    /// Offs will consume instead of re-sending). Zero allocation.
    public mutating func markReleased(prefix: UInt32, mask: UInt32) {
        for f in fifos.indices where fifos[f].packed & mask == prefix {
            for offset in 0..<fifos[f].count {
                let at = fifos[f].start + (fifos[f].head + offset) % fifos[f].capacity
                slots[at].released = true
                slots[at].paused = false
            }
        }
    }

    /// Pause: emits an Off for every sounding record and marks it released,
    /// remembering (`paused`) the re-strikable ones (velocity > 0) so
    /// `resumePaused` can bring them back. Already-paused records are left
    /// as they are, so repeated pauses (stop = pause + seek) are idempotent.
    public mutating func pauseSounding(emit: (UInt32, UInt8) -> Void) {
        for f in fifos.indices {
            for offset in 0..<fifos[f].count {
                let at = fifos[f].start + (fifos[f].head + offset) % fifos[f].capacity
                let slot = slots[at]
                guard slot.sentPitch >= 0, !slot.released else { continue }
                emit(fifos[f].packed, UInt8(slot.sentPitch))
                slots[at].released = true
                slots[at].paused = slot.velocity > 0
            }
        }
    }

    /// Resume: un-releases every paused record (so its real Off sends again)
    /// and emits it as (packed, pitch, velocity) for a re-strike.
    public mutating func resumePaused(emit: (UInt32, UInt8, UInt8) -> Void) {
        for f in fifos.indices {
            for offset in 0..<fifos[f].count {
                let at = fifos[f].start + (fifos[f].head + offset) % fifos[f].capacity
                guard slots[at].paused else { continue }
                slots[at].paused = false
                slots[at].released = false
                emit(fifos[f].packed, UInt8(slots[at].sentPitch), slots[at].velocity)
            }
        }
    }

    /// Emits + marks sounding records in one pass (mute/seek/foldback path).
    public mutating func drainSounding(
        prefix: UInt32, mask: UInt32, emit: (UInt32, UInt8) -> Void
    ) {
        forEachSounding(prefix: prefix, mask: mask, emit)
        markReleased(prefix: prefix, mask: mask)
    }

    /// Drops all records, keeping allocations (loop foldback / seek tail).
    public mutating func clear() {
        for i in drumSlots.indices { drumSlots[i] = -1 }
        for f in fifos.indices {
            fifos[f].count = 0
            fifos[f].head = 0
        }
    }

    // MARK: - Scan helpers

    private static func routed(event: RawMIDIEvent, routing: PortRouting) -> RouteDestination? {
        routing[event.port, event.channel]
    }

    private static func packedKey(event: RawMIDIEvent, routing: PortRouting) -> UInt32? {
        routed(event: event, routing: routing)?.packed(sourceKey: event.data1)
    }

    private static func prefix(_ packed: UInt32) -> UInt32 {
        packed & 0xFFFF_FF00
    }
}
