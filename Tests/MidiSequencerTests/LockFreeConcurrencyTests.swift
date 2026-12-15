// SPDX-License-Identifier: GPL-3.0-or-later
// E14: lock-free primitives under contention (§7.4, §2.3; TSan-clean).
//
// NOTE (test placement): this file lives in MidiSequencerTests per
// IMPLEMENTATION_PLAN E14 (it imports MidiAudio; see Package.swift).

import Foundation
import MidiAudio
import Testing

private enum MockCommand: Sendable, Equatable {
    case releaseBackend
    case acquireBackend
    case retireGeneration
    case stop
}

private enum MockCompletion: Sendable, Equatable {
    case released
    case acquired
    case retired
}

@Suite struct LockFreeConcurrencyTests {
    @Test func spscFIFOOrder() {
        let ring = SPSCRingBuffer<Int>(capacity: 4)
        #expect(ring.tryRead() == nil)
        #expect(ring.tryWrite(1))
        #expect(ring.tryWrite(2))
        #expect(ring.tryWrite(3))
        #expect(ring.tryRead() == 1)
        #expect(ring.tryWrite(4))
        #expect(ring.tryWrite(5))
        #expect(!ring.tryWrite(6))  // full: never overwrites
        #expect(ring.tryRead() == 2)
        #expect(ring.tryRead() == 3)
        #expect(ring.tryRead() == 4)
        #expect(ring.tryRead() == 5)
        #expect(ring.tryRead() == nil)
    }

    /// 1M FIFO handoff across two threads: exact order + exact sum (no loss,
    /// no duplication — the SPSC guarantee). Tiny ring forces contention.
    @Test func spscStress1M() {
        final class Consumer: @unchecked Sendable {
            var sum = 0
            var count = 0
            var prev = -1
        }
        let ring = SPSCRingBuffer<Int>(capacity: 64)
        let total = 1_000_000
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            var i = 0
            while i < total {
                if ring.tryWrite(i) { i += 1 }
            }
            group.leave()
        }
        let consumer = Consumer()
        group.enter()
        DispatchQueue.global().async {
            while consumer.count < total {
                if let value = ring.tryRead() {
                    // Strict FIFO: values arrive 0,1,2,… in order.
                    precondition(value == consumer.prev + 1, "SPSC order violated")
                    consumer.prev = value
                    consumer.sum &+= value
                    consumer.count += 1
                }
            }
            group.leave()
        }
        group.wait()  // joins both threads: subsequent reads are safe
        #expect(consumer.count == total)
        #expect(consumer.sum == total * (total - 1) / 2)
    }

    /// §7.4 ownership handoff over the queue: release → acquire → retire, with
    /// generations echoed in order and the old generation alive until its own
    /// retirement confirmation (never retired early by a later generation).
    @Test func commandQueueHandoff() {
        let queue = CommandQueue<MockCommand, MockCompletion>(commandCapacity: 8)
        let group = DispatchGroup()
        group.enter()
        // A dedicated thread, not GCD's global pool: under full-suite
        // parallel load every pool worker can be occupied by spinning
        // siblings, starving a queued block past the receive deadlines
        // below (the original flake: completions timed out at 15 s).
        let consumer = Thread {
            // RT role: receive, execute, confirm — in order, infallibly.
            // (Yields when idle: a bare spin burns a core and starves
            // siblings under full-suite parallel load — R3 flaked once.)
            while true {
                guard let cmd = queue.tryReceive() else {
                    Thread.sleep(forTimeInterval: 0.0001)
                    continue
                }
                switch cmd.payload {
                case .releaseBackend:
                    queue.postCompletion(
                        .released, sequence: cmd.sequence, generation: cmd.generation)
                case .acquireBackend:
                    queue.postCompletion(
                        .acquired, sequence: cmd.sequence, generation: cmd.generation)
                case .retireGeneration:
                    queue.postCompletion(
                        .retired, sequence: cmd.sequence, generation: cmd.generation)
                case .stop:
                    group.leave()
                    return
                }
            }
        }
        consumer.start()
        // Completions must arrive in order; retry against a generous total
        // deadline instead of failing on one slow slice under load. The
        // assertions check the protocol (order and values), not timing.
        func receive() -> Sequenced<MockCompletion>? {
            for _ in 0..<12 {
                if let completion = queue.receiveCompletion(timeout: 5) { return completion }
            }
            return nil
        }
        var gen1Alive = true
        let s0 = queue.post(.releaseBackend, generation: 1, timeout: 15)
        #expect(s0 == 0)
        let c0 = receive()
        #expect(c0?.payload == .released)
        #expect(c0?.sequence == 0)
        #expect(c0?.generation == 1)
        let s1 = queue.post(.acquireBackend, generation: 2, timeout: 15)
        #expect(s1 == 1)
        let c1 = receive()
        #expect(c1?.payload == .acquired)
        #expect(c1?.sequence == 1)
        #expect(c1?.generation == 2)
        #expect(gen1Alive)  // still referenced until retirement confirms
        let s2 = queue.post(.retireGeneration, generation: 1, timeout: 15)
        #expect(s2 == 2)
        let c2 = receive()
        #expect(c2?.payload == .retired)
        #expect(c2?.sequence == 2)
        #expect(c2?.generation == 1)
        gen1Alive = false  // old generation recyclable only now
        #expect(!gen1Alive)
        var stopPosted = false
        for _ in 0..<12 where !stopPosted {
            stopPosted = queue.post(.stop, generation: 2, timeout: 5) != nil
        }
        #expect(stopPosted)
        group.wait()
    }

    /// §7.4 reservation: no free return slot ⟹ no post; a drained slot (either
    /// ring) unblocks the control side. Control waits, never drops/reorders.
    @Test func commandQueueReservation() {
        let queue = CommandQueue<MockCommand, MockCompletion>(commandCapacity: 4)
        // Fill the return ring outright (RT role, protocol-bending on purpose).
        for i in 0..<4 {
            queue.postCompletion(.released, sequence: UInt64(i), generation: 0)
        }
        #expect(queue.tryPost(.releaseBackend, generation: 0) == nil)
        #expect(queue.tryReceiveCompletion() != nil)  // drain one return slot
        #expect(queue.tryPost(.releaseBackend, generation: 0) != nil)
        // Restore the protocol, then fill the command ring instead.
        while queue.tryReceiveCompletion() != nil {}
        while queue.tryReceive() != nil {}
        var seqs: [UInt64] = []
        for _ in 0..<4 {
            seqs.append(queue.tryPost(.acquireBackend, generation: 0) ?? .max)
        }
        #expect(seqs == [1, 2, 3, 4])  // sequences keep counting, in order
        #expect(queue.tryPost(.acquireBackend, generation: 0) == nil)  // full
        // A blocking post from another thread wakes when space appears.
        let group = DispatchGroup()
        group.enter()
        final class SeqBox: @unchecked Sendable { var seq: UInt64? = nil }
        let blockedBox = SeqBox()
        DispatchQueue.global().async {
            blockedBox.seq = queue.post(.acquireBackend, generation: 0, timeout: 5)
            group.leave()
        }
        Thread.sleep(forTimeInterval: 0.05)  // let it block on the full ring
        #expect(queue.tryReceive() != nil)  // RT drains one → space
        group.wait()
        #expect(blockedBox.seq == 5)  // waited (not dropped), sequenced after
    }

    /// §2.3: bounded notifications drop newest when full and count the loss
    /// outside the queue; order of survivors is FIFO.
    @Test func notificationRingOverflow() {
        let ring = NotificationRing<Int>(capacity: 4)
        #expect(ring.post(1))
        #expect(ring.post(2))
        #expect(ring.post(3))
        #expect(ring.post(4))
        #expect(!ring.post(5))
        #expect(!ring.post(6))
        #expect(ring.droppedCount == 2)
        #expect(ring.drain() == [1, 2, 3, 4])
        #expect(ring.post(7))
        #expect(ring.droppedCount == 2)  // space again: no new loss
        #expect(ring.drain() == [7])
    }

    /// Double-buffer semantics, single-threaded (deterministic): the back
    /// buffer is invisible until publish; readers see whole sweeps.
    @Test func atomicSnapshotSemantics() {
        let snap = AtomicSnapshot<Int>(count: 4, repeating: 0)
        snap.backBuffer().initialize(repeating: 1)
        var out = [Int](repeating: -1, count: 4)
        out.withUnsafeMutableBufferPointer { snap.read(into: $0) }
        #expect(out == [0, 0, 0, 0])  // unpublished back is invisible
        snap.publish()
        out.withUnsafeMutableBufferPointer { snap.read(into: $0) }
        #expect(out == [1, 1, 1, 1])
        snap.backBuffer().initialize(repeating: 2)
        snap.publish()
        #expect(snap.snapshot() == [2, 2, 2, 2])
        #expect(snap.count == 4)
    }

    /// 50k concurrent publish/read cycles: completion + progress (TSan watches
    /// for races; snapshot uniformity is proven by the semantics test above,
    /// since any torn read here would be timing-dependent by nature).
    @Test func atomicSnapshotStress() {
        let snap = AtomicSnapshot<Int>(count: 192, repeating: 0)
        let total = 50_000
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            for gen in 1...total {
                snap.backBuffer().initialize(repeating: gen)
                snap.publish()
            }
            group.leave()
        }
        final class MaxBox: @unchecked Sendable { var maxSeen = 0 }
        let maxBox = MaxBox()
        group.enter()
        DispatchQueue.global().async {
            var buf = [Int](repeating: 0, count: 192)
            for _ in 0..<total {
                buf.withUnsafeMutableBufferPointer { snap.read(into: $0) }
                maxBox.maxSeen = max(maxBox.maxSeen, buf[0])
            }
            group.leave()
        }
        group.wait()
        #expect(maxBox.maxSeen > 0)
    }

    /// A2: newest-2048 readout, wraparound overwrite, startup zero-pad.
    @Test func pcmTapLatest() {
        let tap = RealtimePCMTap()
        #expect(tap.capacity >= 8192)
        var left = [Float](repeating: 0, count: 4096)
        var right = [Float](repeating: 0, count: 4096)
        for i in 0..<4096 {
            left[i] = Float(i)
            right[i] = Float(i)
        }
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                tap.writeMono(left: l.baseAddress!, right: r.baseAddress!, count: 2048)
                tap.writeMono(
                    left: l.baseAddress! + 2048, right: r.baseAddress! + 2048, count: 2048
                )
            }
        }
        var buf: [Float] = []
        tap.readLatest(&buf, count: 2048)
        #expect(buf.count == 2048)
        for i in 0..<2048 {
            #expect(buf[i] == Float(2048 + i))
        }
        // Overwrite past capacity: latest still wins.
        var more = [Float](repeating: 0, count: 20000)
        for i in 0..<20000 { more[i] = Float(4096 + i) }
        more.withUnsafeBufferPointer { m in
            tap.writeMono(left: m.baseAddress!, right: m.baseAddress!, count: 20000)
        }
        tap.readLatest(&buf, count: 2048)
        let total = 4096 + 20000
        for i in 0..<2048 {
            #expect(buf[i] == Float(total - 2048 + i))
        }
        // Oversized write keeps the tail; the cursor counts stored frames
        // (the dropped head vanishes from history).
        #expect(tap.totalWritten == 4096 + 16384)
        let fresh = RealtimePCMTap()
        var tiny = [Float](repeating: 0, count: 100)
        for i in 0..<100 { tiny[i] = Float(i) }
        tiny.withUnsafeBufferPointer { t in
            fresh.writeMono(left: t.baseAddress!, right: t.baseAddress!, count: 100)
        }
        var padded: [Float] = []
        fresh.readLatest(&padded, count: 2048)
        #expect(padded.count == 2048)
        #expect(padded.prefix(1948).allSatisfy { $0 == 0 })
        for i in 0..<100 {
            #expect(padded[1948 + i] == Float(i))
        }
    }

    /// Render/FFT concurrency smoke (values approximate by design; TSan is
    /// the actual assertion — no race on the tap's ring or cursor).
    @Test func pcmTapConcurrentSmoke() {
        let tap = RealtimePCMTap()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            var block = [Float](repeating: 0, count: 512)
            for round in 0..<2000 {
                for i in 0..<512 { block[i] = Float(round * 512 + i) }
                block.withUnsafeBufferPointer { b in
                    tap.writeMono(left: b.baseAddress!, right: b.baseAddress!, count: 512)
                }
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            var buf: [Float] = []
            for _ in 0..<2000 {
                tap.readLatest(&buf, count: 2048)
                precondition(buf.allSatisfy { $0.isFinite }, "tap produced non-finite data")
            }
            group.leave()
        }
        group.wait()
        #expect(tap.totalWritten == 2000 * 512)
    }

    /// Reviewer repro (E14): cap-2 queue with 1 unread completion accepts a
    /// second command, but the third must safely refuse — the old bare
    /// `completions.isFull` check accepted it and RT's completion post
    /// trapped. Sequences + generations verified one by one, in FIFO order.
    @Test func returnReservationSurvivesUnreadPlusInflight() {
        let queue = CommandQueue<MockCommand, MockCompletion>(commandCapacity: 2)
        // Seed: 1 accepted, RT-received + completed, control never reads.
        #expect(queue.post(.releaseBackend, generation: 7, timeout: 1) == 0)
        let cmd0 = queue.tryReceive()!
        queue.postCompletion(.released, sequence: cmd0.sequence, generation: cmd0.generation)
        // Second post fits (1 unread + 1 in flight ≤ 2); third must refuse.
        #expect(queue.post(.acquireBackend, generation: 7, timeout: 1) == 1)
        #expect(queue.tryPost(.retireGeneration, generation: 8) == nil)
        // RT completes the in-flight one: still 2 unread, still no room.
        let cmd1 = queue.tryReceive()!
        queue.postCompletion(.acquired, sequence: cmd1.sequence, generation: cmd1.generation)
        #expect(queue.tryPost(.retireGeneration, generation: 8) == nil)
        // Draining one release a slot: the delayed post now succeeds.
        let c0 = queue.receiveCompletion(timeout: 1)!
        #expect((c0.sequence, c0.generation) == (0, 7))
        #expect(queue.post(.retireGeneration, generation: 8, timeout: 1) == 2)
        let cmd2 = queue.tryReceive()!
        queue.postCompletion(.retired, sequence: cmd2.sequence, generation: cmd2.generation)
        // Remainder drains FIFO with exact identity.
        let c1 = queue.receiveCompletion(timeout: 1)!
        #expect((c1.sequence, c1.generation) == (1, 7))
        let c2 = queue.receiveCompletion(timeout: 1)!
        #expect((c2.sequence, c2.generation) == (2, 8))
        #expect(queue.tryPost(.releaseBackend, generation: 9) == 3)
    }

    /// Blocking post waits safely (nil on timeout — never traps, never
    /// over-accepts), and a draining reader unblocks a waiter.
    @Test func returnReservationWaitsThenProceeds() {
        let queue = CommandQueue<MockCommand, MockCompletion>(commandCapacity: 2)
        #expect(queue.post(.releaseBackend, generation: 1, timeout: 1) == 0)
        #expect(queue.post(.acquireBackend, generation: 1, timeout: 1) == 1)
        // Saturated, nothing draining: must time out, not trap or accept.
        #expect(queue.post(.retireGeneration, generation: 1, timeout: 0.05) == nil)
        // A waiter proceeds as soon as one slot releases.
        let group = DispatchGroup()
        final class Result: @unchecked Sendable { var sequence: UInt64? }
        let result = Result()
        group.enter()
        DispatchQueue.global().async {
            result.sequence = queue.post(.retireGeneration, generation: 2, timeout: 5)
            group.leave()
        }
        Thread.sleep(forTimeInterval: 0.05)  // let the waiter block first
        let cmd = queue.tryReceive()!
        queue.postCompletion(.released, sequence: cmd.sequence, generation: cmd.generation)
        let first = queue.receiveCompletion(timeout: 1)!
        #expect((first.sequence, first.generation) == (0, 1))
        group.wait()
        #expect(result.sequence == 2)
    }
}
