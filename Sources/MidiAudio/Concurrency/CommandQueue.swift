// SPDX-License-Identifier: GPL-3.0-or-later
// sequenced control↔RT command channel with guaranteed completions (§7.4).
//
// Every command carries a sequence + generation. Completions ride an
// independent return ring with 1:1 reserved capacity: a post is accepted only
// when BOTH a command slot is free AND fewer than `completionCapacity`
// commands are outstanding (accepted-minus-consumed, tracked atomically).
// Accepted-minus-consumed is exactly unread-completions + in-RT-flight, so a
// free return slot provably exists whenever RT completes — the RT side's
// completion post is infallible by construction (a failure means RT
// completed something it never received, and traps). Full queues make the
// CONTROL side wait (poll + microsleep, never drop/reorder); the RT side
// never waits and never touches a lock — wakeups are intentionally
// poll-based so no RT→control signal path exists.
//
// Roles: control posts commands (multi-thread posters are serialized by an
// internal control-side lock) and drains completions (single logical reader,
// normally the MIDIPlayerEngine actor); RT receives commands and posts completions.
// Protocol (both sides must honor it): RT completes every received command
// exactly once, and control eventually consumes every completion it awaits.
// A command accepted but never consumed holds its return slot forever
// (correct backpressure — MIDIPlayerEngine always pairs posts with receives).

import Foundation
import Synchronization

/// One sequenced envelope. Sequence is assigned by the queue (FIFO order);
/// generation is assigned by MIDIPlayerEngine (song/backend generation for retirement).
public struct Sequenced<Payload: Sendable>: Sendable {
    public var sequence: UInt64
    public var generation: UInt64
    public var payload: Payload

    public init(sequence: UInt64, generation: UInt64, payload: Payload) {
        self.sequence = sequence
        self.generation = generation
        self.payload = payload
    }
}

public final class CommandQueue<Command: Sendable, Completion: Sendable>: @unchecked Sendable {
    private let commands: SPSCRingBuffer<Sequenced<Command>>
    private let completions: SPSCRingBuffer<Sequenced<Completion>>
    /// Serializes control-side posters (never touched by RT).
    private let postLock = NSLock()
    private var nextSequence: UInt64 = 0
    /// Accepted-minus-consumed commands (unread completions + in-RT-flight,
    /// exactly). Posters increment under `postLock`, the completion reader
    /// decrements; pairing is release(acquire so backpressure converges.
    private let outstanding = Atomic<Int>(0)

    /// - Parameters:
    ///   - commandCapacity: in-flight command ceiling (power of 2 ≥ 2).
    ///   - completionCapacity: return-ring size; defaults to `commandCapacity`
    ///     (1:1 reservation — every accepted command owns a return slot).
    ///     Must be ≥ `commandCapacity`, else RT completion could block.
    public init(commandCapacity: Int, completionCapacity: Int? = nil) {
        let ret = completionCapacity ?? commandCapacity
        precondition(
            ret >= commandCapacity, "completion capacity must cover every in-flight command"
        )
        self.commands = SPSCRingBuffer(capacity: commandCapacity)
        self.completions = SPSCRingBuffer(capacity: ret)
    }

    // MARK: - Control side (may block; never call from RT)

    /// Posts a command, waiting for space until `timeout` (recommended 1–2 s;
    /// RT drains every block). Returns the assigned sequence, or nil on
    /// timeout (MIDIPlayerEngine converts to an error, e.g. device failure — §7.4).
    /// Never drops, overwrites, or reorders accepted commands.
    @discardableResult
    public func post(_ command: Command, generation: UInt64, timeout: TimeInterval) -> UInt64? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            postLock.lock()
            // Reservation rule (§7.4): accept only with a command slot AND a
            // return slot still unowned. `outstanding` (accepted − consumed)
            // is exactly unread-completions + in-RT-flight — including work
            // RT already received — so unlike a bare `completions.isFull`
            // check it cannot over-subscribe the return ring. The isFull
            // conjunct stays as defense-in-depth (refusals only ever err
            // toward waiting, never toward over-accepting).
            if !commands.isFull, !completions.isFull,
                outstanding.load(ordering: .acquiring) < completions.capacity
            {
                let sequence = nextSequence
                nextSequence &+= 1
                let accepted = commands.tryWrite(
                    Sequenced(sequence: sequence, generation: generation, payload: command)
                )
                if accepted {
                    outstanding.add(1, ordering: .relaxed)
                }
                postLock.unlock()
                // tryWrite cannot fail here (we hold the only producer lock and
                // just observed space), but never trust a race with RT's reader
                // half of the count — retry instead of mis-sequencing (and
                // only count actually-accepted commands above).
                if accepted { return sequence }
            } else {
                postLock.unlock()
            }
            if Date() >= deadline { return nil }
            Thread.sleep(forTimeInterval: 0.0001)
        }
    }

    /// Non-blocking post (nil when contended or full — MIDIPlayerEngine retries).
    public func tryPost(_ command: Command, generation: UInt64) -> UInt64? {
        guard postLock.try() else { return nil }
        defer { postLock.unlock() }
        guard !commands.isFull, !completions.isFull,
            outstanding.load(ordering: .acquiring) < completions.capacity
        else { return nil }
        let sequence = nextSequence
        nextSequence &+= 1
        guard
            commands.tryWrite(
                Sequenced(sequence: sequence, generation: generation, payload: command)
            )
        else { return nil }
        outstanding.add(1, ordering: .relaxed)
        return sequence
    }
    /// Blocking completion wait (control side; RT never signals — by design,
    /// so RT takes no locks). Completions arrive in command order (single RT
    /// thread preserves FIFO).
    public func receiveCompletion(timeout: TimeInterval) -> Sequenced<Completion>? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let done = completions.tryRead() {
                // Release the return slot this completion owns (releasing:
                // pairs with the post-side acquiring check).
                outstanding.add(-1, ordering: .releasing)
                return done
            }
            if Date() >= deadline { return nil }
            Thread.sleep(forTimeInterval: 0.0005)
        }
    }

    /// Non-blocking completion poll.
    public func tryReceiveCompletion() -> Sequenced<Completion>? {
        guard let done = completions.tryRead() else { return nil }
        outstanding.add(-1, ordering: .releasing)
        return done
    }

    /// RT-safe, zero-alloc, lock-free. Takes the next command, if any.
    public func tryReceive() -> Sequenced<Command>? {
        commands.tryRead()
    }

    /// RT-safe, zero-alloc, lock-free. Infallible by the 1:1 reservation made
    /// at post time (accepted-minus-consumed accounting); traps in any build
    /// if RT ever completes something it never received.
    public func postCompletion(_ completion: Completion, sequence: UInt64, generation: UInt64) {
        let ok = completions.tryWrite(
            Sequenced(sequence: sequence, generation: generation, payload: completion)
        )
        precondition(ok, "completion ring full: RT completed without reservation")
    }

    // MARK: - Introspection (either side; approximate across threads)

    public var pendingCommandCount: Int { commands.count }
    public var pendingCompletionCount: Int { completions.count }
}
