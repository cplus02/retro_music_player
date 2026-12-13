// SPDX-License-Identifier: GPL-3.0-or-later
// E14: RT→telemetry snapshots + bounded notifications (§7.4, §2.3).
//
// `AtomicSnapshot` publishes whole sweeps (e.g. per-destination-channel
// telemetry) via a double buffer + atomic flip: readers always see one
// complete published sweep, never a torn mix. `NotificationRing` carries
// bounded notifications (lyrics/diagnostics/state changes, §2.3): drops
// newest when full and counts the loss outside the queue, so the publisher
// can report "N dropped" even when every notification was lost.

import Synchronization

/// Double-buffered fixed array. Single RT writer fills the back buffer and
/// publishes; non-RT readers snapshot the front. Prefer value-type entries
/// (class entries add ARC traffic on the writer side).
public final class AtomicSnapshot<Entry>: @unchecked Sendable {
    private let slots: UnsafeMutablePointer<Entry>
    private let entryCount: Int
    /// Published front-buffer index (0/1), flipped by the writer.
    private let published: Atomic<Int>

    /// Two buffers are allocated and filled with `repeating` (control side).
    public init(count: Int, repeating: Entry) {
        precondition(count > 0, "snapshot needs at least one entry")
        self.slots = UnsafeMutablePointer<Entry>.allocate(capacity: count * 2)
        self.entryCount = count
        for i in 0..<(count * 2) {
            (slots + i).initialize(to: repeating)
        }
        self.published = Atomic(0)
    }

    deinit {
        for i in 0..<(entryCount * 2) {
            (slots + i).deinitialize(count: 1)
        }
        slots.deallocate()
    }

    public var count: Int { entryCount }

    /// Writer only (single RT writer). RT-safe, zero-alloc, lock-free.
    /// Valid until the next `publish`.
    public func backBuffer() -> UnsafeMutableBufferPointer<Entry> {
        let back = 1 - published.load(ordering: .relaxed)
        return UnsafeMutableBufferPointer(start: slots + back * entryCount, count: entryCount)
    }

    /// Writer only. RT-safe, zero-alloc, lock-free. Publishes the back buffer.
    public func publish() {
        let back = 1 - published.load(ordering: .relaxed)
        published.store(back, ordering: .releasing)
    }

    /// Reader only (non-RT). Copies the front buffer (up to `dst.count`).
    /// Rechecks the published index once and recopies on a mid-copy flip, so
    /// a reader slower than the writer still usually lands a clean sweep.
    public func read(into dst: UnsafeMutableBufferPointer<Entry>) {
        for _ in 0..<2 {
            let front = published.load(ordering: .acquiring)
            let n = min(dst.count, entryCount)
            let src = UnsafeBufferPointer(start: slots + front * entryCount, count: n)
            _ = dst.initialize(from: src)
            if published.load(ordering: .acquiring) == front { return }
        }
    }

    /// Reader only (non-RT). Allocating convenience over `read(into:)`.
    public func snapshot() -> [Entry] {
        var out = [Entry](
            repeating: UnsafeMutableBufferPointer(start: slots, count: 1)[0], count: entryCount
        )
        out.withUnsafeMutableBufferPointer { read(into: $0) }
        return out
    }
}

/// Bounded notification ring (RT writer, non-RT reader). Full ⟹ the incoming
/// notification is dropped and `droppedCount` increments (§2.3: loss is
/// reported outside the queue, queryable even when all entries were lost).
public final class NotificationRing<Event: Sendable>: @unchecked Sendable {
    private let ring: SPSCRingBuffer<Event>
    /// Monotonic drop counter (single writer stores, control loads).
    private let dropped: Atomic<Int>

    public init(capacity: Int) {
        self.ring = SPSCRingBuffer(capacity: capacity)
        self.dropped = Atomic(0)
    }

    public var capacity: Int { ring.capacity }

    /// Writer only. RT-safe, zero-alloc, lock-free, never blocks. Returns
    /// false when the notification was dropped (counted).
    @discardableResult
    public func post(_ event: Event) -> Bool {
        if ring.tryWrite(event) { return true }
        dropped.store(dropped.load(ordering: .relaxed) &+ 1, ordering: .relaxed)
        return false
    }

    /// Reader only. RT-safe, zero-alloc, lock-free (single reader).
    public func tryRead() -> Event? {
        ring.tryRead()
    }

    /// Reader only (non-RT). Allocating drain, in FIFO order.
    public func drain(max: Int = Int.max) -> [Event] {
        var out: [Event] = []
        while out.count < max, let event = ring.tryRead() {
            out.append(event)
        }
        return out
    }

    /// Control queries (eventually consistent; single-writer counter).
    public var droppedCount: Int { dropped.load(ordering: .relaxed) }
    public var pendingCount: Int { ring.count }
}
