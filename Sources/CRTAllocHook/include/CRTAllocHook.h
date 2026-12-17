// SPDX-License-Identifier: GPL-3.0-or-later
// Thread-local allocation counter for real-time zero-allocation tests.
// Counts heap allocations made BY THE CALLING THREAD ONLY while armed, so
// multiple threads can measure concurrently without mutexes or cross-thread
// interference.
//
// Mechanism: fishhook-style GOT rebinding (patched once per loaded image) +
// inline pthread TSD state `(count << 1) | armed` (zero heap allocation).
// Disarmed overhead is one relaxed atomic load per allocation.
//
// Test-only: only MidiSequencerTests links this target.
#ifndef CRTALLOCHOOK_H
#define CRTALLOCHOOK_H

#include <stdint.h>

/// Cumulative debug stats across ensure_patched passes (test eyes only).
uint64_t RTAllocHook_patchedSlots(void);
uint64_t RTAllocHook_protectFailures(void);
uint64_t RTAllocHook_imageCount(void);

/// Arms the hook on the calling thread and zeroes its thread-local counter.
/// Calling begin() twice without end() resets the calling thread's counter
/// cleanly without leaking the global armed-thread count.
/// The measured section must not suspend (no await): thread identity is the filter.
void RTAllocHook_begin(void);

/// Disarms the hook on the calling thread and returns its allocation count.
/// Safe to call without a matching begin (returns 0, stays disarmed).
uint64_t RTAllocHook_end(void);

#endif
