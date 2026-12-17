// SPDX-License-Identifier: GPL-3.0-or-later
// Concurrency and edge-case tests for thread-local CRTAllocHook.

import CRTAllocHook
import Foundation
import Synchronization
import Testing

private let allocAddressAnchor = Atomic<Int>(0)

/// Prevents LLVM `-O` heap-to-stack / dead-malloc elimination by letting the
/// raw pointer address escape into a thread-safe atomic anchor before `free`.
@inline(never)
private func doOpaqueMallocAndFree(bytes: Int) -> UInt8 {
    guard let p = malloc(bytes) else { return 0 }
    let bits = Int(bitPattern: p)
    allocAddressAnchor.wrappingAdd(bits, ordering: .relaxed)
    free(p)
    return UInt8(truncatingIfNeeded: bits >> 4)
}

@inline(never)
private func pureComputeLoop(_ iterations: Int) -> UInt64 {
    var acc: UInt64 = 0x9E37_79B9_7F4A_7C15
    for i in 0..<iterations {
        acc = acc &* 6_364_136_223_846_793_005 &+ UInt64(i)
    }
    return acc
}

@Suite struct CRTAllocHookConcurrencyTests {

    @Test func concurrentThreadsMeasureIndependently() {
        // Warm up patching before the timed barrier rounds.
        RTAllocHook_begin()
        _ = RTAllocHook_end()

        let rounds = 50
        let expectedAllocs = 16

        let stopNoise = Atomic<Bool>(false)
        let noiseDone = DispatchGroup()
        noiseDone.enter()
        // Thread C: unarmed background noise continuously allocating.
        Thread.detachNewThread {
            var sink: UInt8 = 0
            while !stopNoise.load(ordering: .relaxed) {
                for _ in 0..<32 {
                    sink &+= doOpaqueMallocAndFree(bytes: 64)
                }
            }
            _ = sink
            noiseDone.leave()
        }

        defer {
            stopNoise.store(true, ordering: .relaxed)
            noiseDone.wait()
        }

        for round in 0..<rounds {
            let ready = DispatchSemaphore(value: 0)
            let start = DispatchSemaphore(value: 0)
            let bothArmed = DispatchSemaphore(value: 0)
            let releaseEnd = DispatchSemaphore(value: 0)
            let finished = DispatchGroup()

            let countA = Atomic<UInt64>(.max)
            let countB = Atomic<UInt64>(.max)

            finished.enter()
            Thread.detachNewThread {
                ready.signal()
                start.wait()
                RTAllocHook_begin()
                bothArmed.signal()
                releaseEnd.wait()
                var sink: UInt8 = 0
                for k in 0..<expectedAllocs {
                    sink &+= doOpaqueMallocAndFree(bytes: 32 + k)
                }
                countA.store(RTAllocHook_end(), ordering: .relaxed)
                _ = sink
                finished.leave()
            }

            finished.enter()
            Thread.detachNewThread {
                ready.signal()
                start.wait()
                RTAllocHook_begin()
                bothArmed.signal()
                releaseEnd.wait()
                let acc = pureComputeLoop(4_000)
                countB.store(RTAllocHook_end(), ordering: .relaxed)
                _ = acc
                finished.leave()
            }

            // Wait for both worker threads to be alive, release them to arm together,
            // wait until BOTH are armed simultaneously, then let both execute and end.
            ready.wait()
            ready.wait()
            start.signal()
            start.signal()
            bothArmed.wait()
            bothArmed.wait()
            releaseEnd.signal()
            releaseEnd.signal()
            finished.wait()

            let a = countA.load(ordering: .relaxed)
            let b = countB.load(ordering: .relaxed)
            #expect(
                a == UInt64(expectedAllocs),
                "Round \(round): Thread A expected \(expectedAllocs) allocs, got \(a)")
            #expect(
                b == 0,
                "Round \(round): Thread B expected 0 allocs, got \(b)")
        }
    }

    @Test func unmatchedEndAndDoubleBeginAreSafe() {
        // Unmatched end returns 0 without underflowing armed thread count.
        #expect(RTAllocHook_end() == 0)

        // Normal begin -> 1 malloc -> end counts 1.
        RTAllocHook_begin()
        _ = doOpaqueMallocAndFree(bytes: 48)
        #expect(RTAllocHook_end() == 1)

        // Double begin resets counter without double-counting armed thread.
        RTAllocHook_begin()
        _ = doOpaqueMallocAndFree(bytes: 48)
        RTAllocHook_begin()
        _ = doOpaqueMallocAndFree(bytes: 48)
        #expect(RTAllocHook_end() == 1)

        // Trailing unmatched end returns 0.
        #expect(RTAllocHook_end() == 0)
    }
}
