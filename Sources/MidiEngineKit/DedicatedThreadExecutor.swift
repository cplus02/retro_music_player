// SPDX-License-Identifier: GPL-3.0-or-later
// Serial executor that runs one actor's isolated code on a dedicated thread.

import Foundation

/// The engine actor waits synchronously for render-thread completions
/// (`runCommand`), by design: the sequenced return protocol and the
/// multi-step commit/handoff sequences rely on actor code that is never
/// interleaved. A synchronous wait must not occupy a Swift cooperative-pool
/// thread, so each `MIDIPlayerEngine` runs its isolated code on its own
/// thread instead (one actor = one thread, stopped from the actor's `deinit`).
final class DedicatedThreadExecutor: SerialExecutor, @unchecked Sendable {
    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []
    private var stopped = false
    private var thread: Thread?

    func enqueue(_ job: UnownedJob) {
        condition.lock()
        jobs.append(job)
        if thread == nil, !stopped {
            let thread = Thread { [weak self] in self?.run() }
            thread.name = "MIDIPlayerEngine"
            thread.qualityOfService = .userInitiated
            self.thread = thread
            thread.start()
        }
        condition.signal()
        condition.unlock()
    }

    /// Lets the thread exit once the queued jobs have run. No job can arrive
    /// afterwards: every queued job holds a strong reference to the actor,
    /// so this is only reachable from the actor's `deinit`.
    func stop() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }

    private func run() {
        while true {
            condition.lock()
            while jobs.isEmpty, !stopped { condition.wait() }
            if jobs.isEmpty {
                condition.unlock()
                return
            }
            let job = jobs.removeFirst()
            condition.unlock()
            job.runSynchronously(on: asUnownedSerialExecutor())
        }
    }
}
