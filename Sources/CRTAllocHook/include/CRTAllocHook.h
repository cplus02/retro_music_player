// SPDX-License-Identifier: GPL-3.0-or-later
// E21: thread-filtered allocation counter for the real-time zero-alloc test.
// Counts heap allocations made BY THE CALLING THREAD ONLY while armed, so
// parallel test activity on other threads never pollutes the measurement.
//
// Mechanism: fishhook-style GOT rebinding (see alloc_hook.c for why the
// textbook interpose / malloc_logger / zone-pointer hooks all fail on
// macOS 27). The hook is inert (one relaxed atomic load per call) unless
// armed via RTAllocHook_begin.
//
// Test-only: only MidiSequencerTests links this target.
#ifndef CRTALLOCHOOK_H
#define CRTALLOCHOOK_H

#include <stdint.h>
/// Debug stats from the last ensure_patched pass (test eyes only).
uint64_t RTAllocHook_patchedSlots(void);
uint64_t RTAllocHook_protectFailures(void);
uint64_t RTAllocHook_imageCount(void);

/// Arms the hook on the calling thread and zeroes the counter. The measured
/// section must not suspend (no await): thread identity is the filter.
void RTAllocHook_begin(void);

/// Disarms the hook and returns allocations counted on the armed thread.
/// Safe to call without a matching begin (returns 0, stays disarmed).
uint64_t RTAllocHook_end(void);

#endif
