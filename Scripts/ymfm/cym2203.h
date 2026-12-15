// C facade over ymfm's YM2203 (3 FM + 3 SSG channels), the chip the PLAY5
// driver talks to. Only what the OPNA backend needs: register writes and
// sample generation. Timers are never armed: the host paces the driver logic.
//
// ymfm is BSD-3-Clause (c) 2021 Aaron Giles. This facade: GPL-3.0-or-later.
#ifndef CYM2203_H
#define CYM2203_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CYM2203 CYM2203;

// fidelity: 0 = clock/24, 1 = clock/12, 2 = clock/4 output rate (see ymfm
// opn_fidelity). The FM engine itself always runs at clock/72 = 55,466 Hz.
CYM2203 *cym2203_new(int fidelity);
void cym2203_free(CYM2203 *chip);

// Reset every register and the engine state (power-on state).
void cym2203_reset(CYM2203 *chip);

// Native output sample rate for the chosen fidelity (166400 / 332800 / 998400).
uint32_t cym2203_sample_rate(const CYM2203 *chip);

// One OPN register write, exactly like the driver's port 0x188 / 0x18A pair.
// Addresses 0x00-0x0F go to the SSG, everything else to the FM core.
void cym2203_write(CYM2203 *chip, uint8_t address, uint8_t data);

// Render wide mono samples; preserve headroom before host resampling.
void cym2203_generate(CYM2203 *chip, int32_t *out, uint32_t frames);

#ifdef __cplusplus
}
#endif

#endif
