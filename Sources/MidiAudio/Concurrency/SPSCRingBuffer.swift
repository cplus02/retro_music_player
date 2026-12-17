// SPDX-License-Identifier: GPL-3.0-or-later
// single-producer/single-consumer lock-free ring (§7.4 infrastructure).
//
// Roles are fixed per instance: one producer thread owns the write index, one
// consumer thread owns the read index. Cross-thread visibility uses
// acquire/release pairing only (no locks, no CAS loops, no allocation after
// `init`). Payloads crossing threads should be `Sendable` values; heap-backed
// payloads add handoff-only ARC traffic (accepted for MIDIPlayerEngine's command channel).

import Synchronization

/// Lock-free bounded SPSC queue. Full ⟺ `tryWrite` fails (never overwrites,
/// never blocks); empty ⟺ `tryRead` returns nil. Counts are approximate
/// across threads (documented at each accessor).
public final class SPSCRingBuffer<Element>: @unchecked Sendable {
    private let slots: UnsafeMutablePointer<Element>
    private let mask: Int
    private let writeIndex: Atomic<Int>
    private let readIndex: Atomic<Int>

    /// - Parameter capacity: slot count; must be a power of 2 ≥ 2.
    public init(capacity: Int) {
        precondition(
            capacity >= 2 && capacity & (capacity - 1) == 0, "capacity must be a power of 2 ≥ 2")
        self.slots = UnsafeMutablePointer<Element>.allocate(capacity: capacity)
        self.mask = capacity - 1
        self.writeIndex = Atomic(0)
        self.readIndex = Atomic(0)
    }

    deinit {
        // Control side only. Drains initialized slots ([read, write)).
        while tryRead() != nil {}
        slots.deallocate()
    }

    public var capacity: Int { mask + 1 }

    /// Producer only. RT-safe, zero-alloc, lock-free. Returns false when full.
    @discardableResult
    public func tryWrite(_ element: Element) -> Bool {
        let tail = writeIndex.load(ordering: .relaxed)
        let head = readIndex.load(ordering: .acquiring)
        guard tail &- head < capacity else { return false }
        (slots + (tail & mask)).initialize(to: element)
        writeIndex.store(tail &+ 1, ordering: .releasing)
        return true
    }

    /// Consumer only. RT-safe, zero-alloc, lock-free. Returns nil when empty.
    public func tryRead() -> Element? {
        let head = readIndex.load(ordering: .relaxed)
        let tail = writeIndex.load(ordering: .acquiring)
        guard head != tail else { return nil }
        let element = (slots + (head & mask)).move()
        readIndex.store(head &+ 1, ordering: .releasing)
        return element
    }

    /// Approximate occupancy (each end sees a slightly stale peer index).
    public var count: Int {
        let tail = writeIndex.load(ordering: .relaxed)
        let head = readIndex.load(ordering: .relaxed)
        return tail &- head
    }

    public var isEmpty: Bool { count == 0 }
    public var isFull: Bool { count >= capacity }
}
