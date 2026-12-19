// SPDX-License-Identifier: GPL-3.0-or-later
// C facade over ymfm's YMF262 (OPL3), the chip the single-FM-engine driver
// (WP2) will talk to. Register-level only: no timers, no WOPL parsing, no
// resampling — the Swift driver owns patch tables and sample-rate
// conversion; this facade owns one chip instance and its register file.
//
// ymfm is BSD-3-Clause (c) 2021 Aaron Giles. This facade: GPL-3.0-or-later.
#ifndef CYMF262_H
#define CYMF262_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CYMF262 CYMF262;

// Create a chip clocked at `master_clock` Hz. The native output sample
// rate is master_clock / 288 (prescale 8 x 36 operators), e.g.
// 14,318,180 Hz -> 49,716 Hz.
CYMF262 *cymf262_new(uint32_t master_clock);
void cymf262_free(CYMF262 *chip);

// Reset every register and the engine state (power-on state).
void cymf262_reset(CYMF262 *chip);

// Native output sample rate for the creation clock (see above).
uint32_t cymf262_sample_rate(const CYMF262 *chip);

// One OPL3 register write with the full 9-bit register address
// (0x000-0x1FF; bit 8 selects the high register bank, like writing the
// address-low/high pair 0x105's "new" mode expects).
void cymf262_write(CYMF262 *chip, uint16_t address, uint8_t data);

// Render `frames` stereo samples into left/right (int32, headroom left
// for host mixing/resampling). Channel routing follows the C0-C8 output
// bits: left = CHA mixed output (data[0]), right = CHB mixed output
// (data[1]); the discrete CHC/CHD pins (data[2]/data[3]) are dropped.
void cymf262_generate(
    CYMF262 *chip, int32_t *left, int32_t *right, uint32_t frames);

#ifdef __cplusplus
}
#endif

#endif
