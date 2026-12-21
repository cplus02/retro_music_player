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

// ymfm's ymf262 keeps its FM engine protected; expose it read-only.
class ProbeChip final : public ymfm::ymf262 {
public:
    using ymfm::ymf262::ymf262;
    ymfm::ymf262::fm_engine &fm() { return m_fm; }
};

using Engine = ymfm::ymf262::fm_engine;
using Chan = ymfm::fm_channel<ymfm::opl3_registers>;
using Op = ymfm::fm_operator<ymfm::opl3_registers>;

// Upstream EG_QUIET: past this attenuation an operator contributes
// nothing the mixer can hear.
constexpr uint16_t kQuietAttenuation = 0x380;

// True when every carrier of a settled group (2op or 4op on `chan`)
// is quiet. Carriers by OPL3 algorithm: 2op FM = op2 only, 2op AM =
// both; 4op algorithms 8...11 select op4 / op1+op4 / op2+op4 /
// op1+op3+op4 (upstream s_algorithm_ops). Modulators never gate.
// Also requires: EG_SUSTAIN only under key-on, EG_RELEASE only under
// key-off (a B0 change not yet clocked stays pending), and a prepare
// cache equal to freshly computed register data — comparing only the
// fields cache_operator_data() fills (eg_shift/EG_REVERB are never
// filled upstream and must not be read here).
bool carriers_quiet(Engine &fm, Chan *chan, uint32_t nops) {
    auto &regs = fm.regs();
    Op *ops[4] = {nullptr, nullptr, nullptr, nullptr};
    for (uint32_t i = 0; i < nops; i++) {
        ops[i] = chan->debug_operator(i);
        if (ops[i] == nullptr) return false;
    }
    const uint32_t choffs = chan->choffs();
    const bool keyon = (regs.read(static_cast<uint16_t>(0xB0 + choffs)) & 0x20) != 0;
    uint32_t sel[4];
    uint32_t nsel = 0;
    if (nops == 2) {
        if (regs.ch_algorithm(choffs) & 1u) {
            sel[nsel++] = 0;
            sel[nsel++] = 1;
        } else {
            sel[nsel++] = 1;
        }
    } else {
        switch (regs.ch_algorithm(choffs)) {
            case 8: sel[nsel++] = 3; break;
            case 9: sel[nsel++] = 0; sel[nsel++] = 3; break;
            case 10: sel[nsel++] = 1; sel[nsel++] = 3; break;
            case 11: sel[nsel++] = 0; sel[nsel++] = 2; sel[nsel++] = 3; break;
            default: return false;
        }
    }
    for (uint32_t s = 0; s < nsel; s++) {
        Op *op = ops[sel[s]];
        const ymfm::envelope_state st = op->debug_eg_state();
        const bool quiet_sustain = (st == ymfm::EG_SUSTAIN) && keyon;
        const bool quiet_release = (st == ymfm::EG_RELEASE) && !keyon;
        if ((st != ymfm::EG_SUSTAIN && st != ymfm::EG_RELEASE) ||
            op->debug_eg_attenuation() <= kQuietAttenuation ||
            !(quiet_sustain || quiet_release)) {
            return false;
        }
        ymfm::opdata_cache expected{};
        regs.cache_operator_data(choffs, op->opoffs(), expected);
        const ymfm::opdata_cache &actual = op->debug_cache();
        if (expected.waveform != actual.waveform ||
            expected.phase_step != actual.phase_step ||
            expected.total_level != actual.total_level ||
            expected.block_freq != actual.block_freq ||
            expected.detune != actual.detune ||
            expected.multiple != actual.multiple ||
            expected.eg_sustain != actual.eg_sustain) {
            return false;
        }
        for (uint32_t r = ymfm::EG_DEPRESS; r <= ymfm::EG_RELEASE; r++) {
            if (expected.eg_rate[r] != actual.eg_rate[r]) return false;
        }
    }
    return true;
}

}  // namespace

struct CYMF262 {
    Interface intf;
    ProbeChip chip;
    uint32_t master_clock;
    // Operator caches are uninitialised until the engine prepares
    // them during generation; silent_mask() must not touch them
    // before the first generated frame (or after reset).
    bool has_generated;
    CYMF262(uint32_t clock) : chip(intf), master_clock(clock), has_generated(false) {}
};

CYMF262 *cymf262_new(uint32_t master_clock) { return new CYMF262(master_clock); }

void cymf262_free(CYMF262 *chip) { delete chip; }

void cymf262_reset(CYMF262 *chip) { chip->chip.reset(); chip->has_generated = false; }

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
    if (frames > 0) chip->has_generated = true;
}

uint32_t cymf262_silent_mask(CYMF262 *chip) {
    if (chip == nullptr || !chip->has_generated) return 0;
    Engine &fm = chip->chip.fm();
    auto &regs = fm.regs();
    const bool rhythm = regs.rhythm_enable() != 0;
    const uint32_t fourop = regs.fourop_enable();
    uint32_t mask = 0;

    // Paired channels: primary/pseudo halves share one 104 bit. A
    // register/topology disagreement means the last 104 write has not
    // been clocked into an operator assignment yet: exclude both.
    struct Pair { uint32_t prim; uint32_t pseudo; uint32_t bit; };
    static constexpr Pair kPairs[] = {
        {0, 3, 0}, {1, 4, 1}, {2, 5, 2}, {9, 12, 3}, {10, 13, 4}, {11, 14, 5},
    };
    for (const Pair &p : kPairs) {
        Chan *prim = fm.debug_channel(p.prim);
        Chan *pseudo = fm.debug_channel(p.pseudo);
        if (prim == nullptr || pseudo == nullptr) continue;
        const bool want4 = (fourop >> p.bit) & 1u;
        const bool prim4 = prim->is4op();
        const bool pseudo_has_ops = pseudo->debug_operator(0) != nullptr;
        if (want4) {
            if (!prim4 || pseudo_has_ops) continue;
            if (carriers_quiet(fm, prim, 4)) {
                mask |= (1u << p.prim) | (1u << p.pseudo);
            }
        } else {
            if (prim4 || !pseudo_has_ops) continue;
            if (carriers_quiet(fm, prim, 2)) mask |= (1u << p.prim);
            if (carriers_quiet(fm, pseudo, 2)) mask |= (1u << p.pseudo);
        }
    }

    // Unpaired channels. Rhythm reserves only 6...8; the second
    // bank's 15...17 remain ordinary melodic channels.
    static constexpr uint32_t kSingles[] = {6, 7, 8, 15, 16, 17};
    for (uint32_t ch : kSingles) {
        if (rhythm && ch <= 8) continue;
        Chan *chan = fm.debug_channel(ch);
        if (chan == nullptr || chan->is4op()) continue;
        if (carriers_quiet(fm, chan, 2)) mask |= (1u << ch);
    }
    return mask;
}
