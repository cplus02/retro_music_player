// C facade over ymfm's YM2203. See cym2203.h.
#include "cym2203.h"

#include "ymfm.h"
#include "ymfm_fm.h"
#include "ymfm_opn.h"

namespace {

// Every hook has a usable default; the driver's Timer B only exists to pace
// the host, which the OPNA backend does itself.
class Interface final : public ymfm::ymfm_interface {};

constexpr uint32_t MASTER_CLOCK = 3993600;  // PC-98 86 board

}  // namespace

struct CYM2203 {
    Interface intf;
    ymfm::ym2203 chip;
    explicit CYM2203(int fidelity) : chip(intf) {
        using F = ymfm::opn_fidelity;
        chip.set_fidelity(fidelity <= 0   ? F::OPN_FIDELITY_MIN
                          : fidelity == 1 ? F::OPN_FIDELITY_MED
                                          : F::OPN_FIDELITY_MAX);
    }
};

CYM2203 *cym2203_new(int fidelity) { return new CYM2203(fidelity); }

void cym2203_free(CYM2203 *chip) { delete chip; }

void cym2203_reset(CYM2203 *chip) { chip->chip.reset(); }

uint32_t cym2203_sample_rate(const CYM2203 *chip) {
    return chip->chip.sample_rate(MASTER_CLOCK);
}

void cym2203_write(CYM2203 *chip, uint8_t address, uint8_t data) {
    chip->chip.write_address(address);
    chip->chip.write_data(data);
}

void cym2203_generate(CYM2203 *chip, int32_t *out, uint32_t frames) {
    for (uint32_t i = 0; i < frames; i++) {
        ymfm::ym2203::output_data sample;
        chip->chip.generate(&sample, 1);
        // PC-9801-26 attenuates the three SSG outputs relative to FM.
        // This initial mix is not calibrated against a particular board.
        int32_t ssg = sample.data[1] + sample.data[2] + sample.data[3];
        out[i] = sample.data[0] + ssg * 7 / 10;
    }
}
