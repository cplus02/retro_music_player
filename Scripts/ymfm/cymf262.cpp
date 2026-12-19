// SPDX-License-Identifier: GPL-3.0-or-later
// C facade over ymfm's YMF262. See cymf262.h.
#include "cymf262.h"

#include "ymfm.h"
#include "ymfm_fm.h"
#include "ymfm_opl.h"

namespace {

// No engine callbacks are needed: timers are never armed and the host
// (the Swift driver) paces everything.
class Interface final : public ymfm::ymfm_interface {};

}  // namespace

struct CYMF262 {
    Interface intf;
    ymfm::ymf262 chip;
    uint32_t master_clock;
    CYMF262(uint32_t clock) : chip(intf), master_clock(clock) {}
};

CYMF262 *cymf262_new(uint32_t master_clock) { return new CYMF262(master_clock); }

void cymf262_free(CYMF262 *chip) { delete chip; }

void cymf262_reset(CYMF262 *chip) { chip->chip.reset(); }

uint32_t cymf262_sample_rate(const CYMF262 *chip) {
    return chip->chip.sample_rate(chip->master_clock);
}

void cymf262_write(CYMF262 *chip, uint16_t address, uint8_t data) {
    // ymf262::write() takes a PORT offset, not a register address; the
    // register path is address (+ hi-address for the upper bank) + data.
    if (address & 0x100) {
        chip->chip.write_address_hi(static_cast<uint8_t>(address & 0xFF));
    } else {
        chip->chip.write_address(static_cast<uint8_t>(address & 0xFF));
    }
    chip->chip.write_data(data);
}

void cymf262_generate(CYMF262 *chip, int32_t *left, int32_t *right, uint32_t frames) {
    for (uint32_t i = 0; i < frames; i++) {
        ymfm::ymf262::output_data sample;
        chip->chip.generate(&sample, 1);
        // Stereo mix is CHA (left, data[0]) / CHB (right, data[1]); the
        // discrete CHC/CHD pins (data[2]/data[3]) are not part of it.
        left[i] = sample.data[0];
        right[i] = sample.data[1];
    }
}
