#include "shared_mixer.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <memory>
#include <mutex>
#include <new>

#include <bs2b.h>
#include <ebur128.h>
#include <signalsmith-basics/reverb.h>
#include <signalsmith-basics/limiter.h>

namespace {
using Stereo = std::array<double, 2>;
static_assert(std::atomic<double>::is_always_lock_free && std::atomic<int>::is_always_lock_free
              && std::atomic<bool>::is_always_lock_free, "STFX needs lock-free parameters");

struct Settings {
    std::array<double, 10> eq{};
    double mix = 0, width = 1, gain = 1;
    uint32_t crossfeed = 0;
    double ceilingDb = 0;
};

sm_status validate(const sm_settings *s, Settings &out) {
    if (!s) return SM_ERR_ARGUMENT;
    // Version decides whether the caller's snapshot holds the v2 trailing
    // field; reading it from a v1 snapshot would be out of bounds.
    if (s->version != 1 && s->version != 2) return SM_ERR_VERSION;
    out.ceilingDb = 0;
    if (s->version == 2) {
        if (!(s->output_ceiling_db >= -6.0f && s->output_ceiling_db <= 0.0f))
            return SM_ERR_ARGUMENT;
        out.ceilingDb = s->output_ceiling_db;
    }
    for (float db : s->eq_db)
        if (!(db >= -12 && db <= 12)) return SM_ERR_ARGUMENT;
    if (!(s->reverb_mix >= 0 && s->reverb_mix <= 1 && s->width >= 0 && s->width <= 2
        && s->master_gain >= 0 && s->master_gain <= 2 && s->crossfeed <= 1))
        return SM_ERR_ARGUMENT;
    for (int i = 0; i < 10; ++i) out.eq[i] = s->eq_db[i];
    out.mix = s->reverb_mix;
    out.width = s->width;
    out.gain = s->master_gain;
    out.crossfeed = s->crossfeed;
    return SM_OK;
}

sm_status validate(const sm_reverb_space *s) {
    if (!s) return SM_ERR_ARGUMENT;
    if (s->version != SM_REVERB_VERSION) return SM_ERR_VERSION;
    return s->room_ms >= 10 && s->room_ms <= 200 && s->decay_s >= 0.3f && s->decay_s <= 4
        ? SM_OK : SM_ERR_ARGUMENT;
}

struct Ramp {
    double value = 0, target = 0, step = 0;
    uint32_t left = 0;

    void set(double next, uint32_t length) {
        if (!length) {
            value = target = next;
            left = 0;
        } else if (next != target) {
            target = next;
            step = (next - value)/length;
            left = length;
        }
    }
    double tick() {
        if (left) value = --left ? value + step : target;
        return value;
    }
};

struct Band {
    signalsmith::filters::BiquadStatic<double, true> filter[2];
    Ramp db, active;
    double frequency = 0;

    void configure() {
        filter[0].peakDb(frequency, db.value);
        filter[1].copyFrom(filter[0]); // coefficients only, retain each channel's history
    }
    void apply(Stereo &x) {
        if (db.left) {
            db.tick();
            configure();
        }
        // A unity-gain filter still carries the previous resonance. Fade
        // that history out instead of abruptly bypassing on a zero crossing.
        active.tick();
        for (int c = 0; c < 2; ++c) {
            double filtered = filter[c](x[c]);
            x[c] = x[c]*(1 - active.value) + filtered*active.value;
        }
    }
};

// Structure and parameters mirror ChannelEnvelope in
// vendor/basics/include/signalsmith-basics/limiter.h (PeakHold + two
// BoxFilters + released/releaseSlew); we only run it in the oversampled
// domain, with the same 5 ms attack / 50 ms release / hold 0 values.
struct TruePeakEnvelope {
    signalsmith::envelopes::PeakHold<double> peakHold{0};
    signalsmith::envelopes::BoxFilter<double> smoother1{0}, smoother2{0};
    double released = 1, releaseSlew = 1;
    int attack = 0;

    void configure(int attackSamples, double slew) {
        attack = attackSamples;
        peakHold.resize(attackSamples);
        smoother1.resize(attackSamples + 1);
        smoother2.resize(1);
        peakHold.set(attackSamples);
        smoother1.set(attackSamples + 1);
        smoother2.set(1);
        releaseSlew = slew;
        reset();
    }
    void reset() {
        // PeakHold::reset preserves its current length; normalize first so a
        // fresh and a previously used instance start alike (as sm_mixer does
        // for the main limiter).
        peakHold.set(attack);
        peakHold.reset(-1.0);
        smoother1.reset(1.0);
        smoother2.reset(1.0);
        released = 1;
    }
    double operator()(double maxGain) {
        double gain = -peakHold(-maxGain);
        released += (gain - released)*releaseSlew;
        released = std::min(gain, released);
        return smoother1(smoother2(released));
    }
};

// On arm64 STFX's StopDenormals saves the modified FPCR. Restore the caller's
// original register even on an early fault return.
struct AudioScope {
#if defined(__aarch64__)
    uint64_t saved;
    AudioScope() { asm volatile("mrs %0, fpcr" : "=r"(saved)); }
    ~AudioScope() { asm volatile("msr fpcr, %0" : : "r"(saved)); }
#endif
};

double clean(float sample) {
    return std::isfinite(sample) ? std::clamp(sample, -16.f, 16.f) : 0;
}

double peak(const Stereo &x) { return std::max(std::abs(x[0]), std::abs(x[1])); }
} // namespace

struct sm_mixer {
    uint32_t rate, maximum, delay, tail;
    bool bypass, started, draining, fault;
    uint32_t drained, pending, roomHold, quiet;
    Band bands[10];
    Ramp wet, width, feed, gain;
    Ramp track{1, 1};
    Ramp ceiling{1, 1};
    bool truePeakOn = false, tpRunning = false;
    double ceilingBlend = 0, ceilingBlendFrom = 0, ceilingFrom = 1;
    int tpFactor = 4, tpHistLen = 13, tpAttack = 0;
    int tpPos = 0;
    std::array<double, 49> tpCoeff{};
    std::array<std::array<double, 25>, 2> tpHistory{};
    // One envelope is enough: the linked channels feed it identical
    // input (see truePeakStep), so a second instance would only repeat it.
    TruePeakEnvelope tpEnv;
    signalsmith::basics::ReverbDouble room;
    signalsmith::basics::LimiterDouble limiter;
    std::unique_ptr<t_bs2bd, decltype(&bs2b_close)> phones{bs2b_open(), bs2b_close};

    bool prepare(uint32_t hz, uint32_t frames, bool raw) {
        rate = hz;
        maximum = frames;
        bypass = raw;
        bs2b_set_srate(phones.get(), rate);
        bs2b_set_level(phones.get(), BS2B_DEFAULT_CLEVEL);
        if (bs2b_get_srate(phones.get()) != rate || bs2b_get_level(phones.get()) != BS2B_DEFAULT_CLEVEL)
            return false;
        // After configuration only the reverb space changes, using STFX's own
        // 20 ms fade. All other host automation lives in Ramp.
        room.dry = 0;
        room.wet = 1;
        space(SM_REVERB_SPACE_DEFAULT);
        limiter.attackMs = 5;
        limiter.outputLimit = 1;
        limiter.linkChannels = 1;
        limiter.releaseMs = 50;
        if (!room.configure(rate, 1) || !limiter.configure(rate, 1)) return false;
        delay = raw ? 0 : limiter.latencySamples();
        tail = raw ? 0 : rate*4;
        // True-peak detector: coefficients computed once here (libebur128
        // interp_create formula, 49 taps), fixed-size state, no later
        // allocation. 4x below 96 kHz, 2x at 96 kHz, as in sm_meter_read.
        tpFactor = rate < 96000 ? 4 : 2;
        tpHistLen = (49 + tpFactor - 1)/tpFactor;
        {
            constexpr double pi = 3.14159265358979323846;
            for (int j = 0; j < 49; ++j) {
                double m = j - (49 - 1)/2.0;
                double c = std::abs(m) < 1e-6 ? 1.0
                    : std::sin(m*pi/tpFactor)/(m*pi/tpFactor);
                c *= 0.5*(1 - std::cos(2*pi*j/(49 - 1))); // Hann window
                tpCoeff[j] = c;
            }
        }
        tpAttack = int((uint64_t(rate)*uint64_t(tpFactor)*5 + 999)/1000);
        {
            const double releaseSamples = double(rate)*tpFactor*50/1000;
            constexpr double ln2 = 0.69314718056; // as in vendor limiter
            const double slew = ln2/(releaseSamples + ln2);
            tpEnv.configure(tpAttack, slew);
        }
        clearTruePeak();
        for (int i = 0; i < 10; ++i) bands[i].frequency = 31.25*(1 << i)/rate;
        return raw || delay == (rate + 199)/200;
    }

    void space(const sm_reverb_space &s) {
        room.roomMs = s.room_ms;
        room.rt20 = s.decay_s/3.0;
    }

    // Reflection gaps grow with the room. Rooms up to 80 ms keep 150 ms.
    uint32_t quietWindow() const {
        return std::max(rate*15/100, static_cast<uint32_t>(rate*double(room.roomMs)*1.875/1000));
    }

    void clearTruePeak() {
        for (auto &h : tpHistory) h.fill(0);
        tpPos = 0;
        tpEnv.reset();
    }

    // One base-rate frame of the pre-limiter (scaled) signal. Fills gains
    // with the detector gains to apply to the limiter output now. Timing:
    // the envelope's box smoothing already spans the lookahead (attack ==
    // limiter delay, as in the vendor limiter, whose envelope output at
    // step t is applied to the sample emitted at t), and the interpolation
    // filter's group delay D only makes the fully-smoothed gain available
    // D steps after emission, at ~97% of its drop. Delaying the smoothed
    // gain by a further delay-D steps would double-count the attack
    // window and miss the first ~5 ms of any onset (the extra-ring
    // experiment was measured with the earlier absolute-gain detector;
    // without the ring this detector measures -0.98 dBTP on the same
    // whole-stream square wave at ceiling -1 dBFS). No ring.
    void truePeakStep(const Stereo &x, Stereo &gains) {
        for (int c = 0; c < 2; ++c) tpHistory[c][tpPos] = x[c];
        int center = tpPos - 24/tpFactor;
        if (center < 0) center += tpHistLen;
        const int next = center + 1 == tpHistLen ? 0 : center + 1;
        double perBase[2] = {1, 1};
        // flooredBase[c] is max(1, base) for channel c (see the base
        // explanation below); base brackets this frame's oversampled
        // points and does not depend on the subframe f, so compute it
        // once here instead of once per subframe.
        double flooredBase[2];
        for (int c = 0; c < 2; ++c) {
            const double base = std::max(std::abs(tpHistory[c][center]),
                                         std::abs(tpHistory[c][next]));
            flooredBase[c] = std::max(1.0, base);
        }
        for (int f = 0; f < tpFactor; ++f) {
            double raw[2];
            for (int c = 0; c < 2; ++c) {
                double acc = 0;
                for (int j = f; j < 49; j += tpFactor) {
                    int idx = tpPos - j/tpFactor;
                    if (idx < 0) idx += tpHistLen;
                    acc += tpCoeff[j]*tpHistory[c][idx];
                }
                // Relative gain only: the main limiter already brings
                // the sample peak to 1 in this pre-scaled domain (the
                // ceiling c after the post-scale), so the detector
                // only has to supply samplePeak/truePeak on top of it.
                // The product is 1/truePeak; the old absolute form
                // 1/truePeak here double-compressed at the ceiling
                // (a full-scale sine at ceiling -1 dBFS measured
                // -1.99 dBFS). Where |acc| < base (interpolation
                // ripple valleys) the ratio exceeds 1 and is clamped.
                // base is the sample peak bracketing this
                // oversampled point: the subframes are centred
                // (49-1)/2/tpFactor steps behind the current input
                // (the interpolation filter's group delay) and
                // cover the interval up to the next base sample, so
                // the larger of those two samples is the peak the
                // limiter acts on for this point. Pairing acc with
                // the current x[c] misaligns by the group delay,
                // and with the left sample alone it fires on every
                // rising edge (measured: 12 kHz sine at ceiling
                // -6 dBFS came out at -11.3 dBFS instead of -6).
                raw[c] = std::min(1.0,
                    flooredBase[c]/std::max(1.0, std::abs(acc)));
            }
            const double linked = std::min(raw[0], raw[1]); // linkChannels = 1
            // Both channels feed the envelope the identical linked
            // sequence, so a single step serves both channels.
            const double out = tpEnv(linked);
            if (out < perBase[0]) perBase[0] = out;
            if (out < perBase[1]) perBase[1] = out;
        }
        if (++tpPos == tpHistLen) tpPos = 0;
        gains[0] = perBase[0];
        gains[1] = perBase[1];
    }

    void settings(const Settings &s, uint32_t length) {
        for (int i = 0; i < 10; ++i) {
            bands[i].db.set(s.eq[i], length);
            bands[i].active.set(s.eq[i] != 0, length);
        }
        wet.set(s.mix, length);
        width.set(s.width, length);
        feed.set(s.crossfeed, length);
        gain.set(s.gain, length);
        // Ceiling ramp runs 20 ms; detector keys off the target, not the
        // ramp's current value, so it is already measuring during a fade in.
        // The detector gain itself is blended in/out over the same ramp
        // (ceilingBlend): switching it on/off abruptly would step the
        // post gain by 1/g at the switch moment, clicking on loud signals.
        ceilingFrom = ceiling.value;
        ceilingBlendFrom = ceilingBlend;
        ceiling.set(std::pow(10.0, s.ceilingDb/20), length ? (rate*20 + 999)/1000 : 0);
        const bool on = s.ceilingDb < 0;
        if (on && !truePeakOn && !tpRunning) clearTruePeak();
        truePeakOn = on;
        if (!length) ceilingBlend = ceilingBlendFrom = on ? 1 : 0;
    }

    void reset() {
        started = draining = fault = false;
        drained = pending = roomHold = 0;
        quiet = quietWindow();
        for (auto &b : bands) {
            b.db.set(b.db.target, 0);
            b.active.set(b.active.target, 0);
            b.configure();
            for (auto &f : b.filter) f.reset();
        }
        for (Ramp *r : {&wet, &width, &feed, &gain, &track, &ceiling}) r->set(r->target, 0);
        ceilingBlend = ceilingBlendFrom = truePeakOn ? 1 : 0;
        ceilingFrom = ceiling.value;
        tpRunning = truePeakOn;
        room.reset();
        bs2b_clear(phones.get());
        // PeakHold::reset preserves its current length. Normalize before
        // resetting so a fresh and a previously used instance start alike.
        for (auto &e : limiter.channelEnvelopes) e.peakHold.set(delay);
        limiter.reset();
        clearTruePeak();
    }

    bool done() const {
        return bypass || !started || drained >= delay + tail ||
               (drained >= delay && !pending && !roomHold);
    }

    bool render(float &left, float &right) {
        Stereo x = draining ? Stereo{} : Stereo{clean(left), clean(right)};
        for (auto &b : bands) b.apply(x);
        // Keep both effects warm even at zero mix. One-frame STFX calls keep
        // reverb LFO phase wrapping independent of host block boundaries.
        Stereo echoes = x;
        double *channels[] = {&echoes[0], &echoes[1]};
        room.process(channels, 1);
        const double mix = wet.tick();
        if (roomHold) --roomHold;
        // Bridge sparse early reflections, including when wet is enabled late.
        if (peak(x) > 1e-6) roomHold = quiet;
        for (int c = 0; c < 2; ++c) x[c] = x[c]*(1 - mix) + echoes[c]*mix;

        using Matrix = signalsmith::mix::Hadamard<double, 2>;
        if (width.tick() != 1) {
            Matrix::unscaledInPlace(x);
            x[1] *= width.value;
            Matrix::unscaledInPlace(x);
            for (auto &v : x) v *= 0.5;
        }
        Stereo crossed = x;
        bs2b_cross_feed_d(phones.get(), crossed.data(), 1);
        feed.tick();
        const double level = gain.tick()*track.tick();
        for (int c = 0; c < 2; ++c) {
            x[c] = (x[c]*(1 - feed.value) + crossed[c]*feed.value)*level;
            if (!std::isfinite(x[c])) return false;
        }
        // Future non-silent effects enter the lookahead line before the last
        // delayed frame is returned. Allow gaps between room reflections.
        if (draining) {
            ++drained;
            if (pending) --pending;
            if (peak(x) > 1e-5) pending = delay; // -100 dBFS
            // Late peaks can be separated by more than the limiter delay.
            // Require a quiet window with 6 dB margin only for audible reverb.
            if ((!mix && !wet.target) || (!gain.value && !gain.target)) roomHold = 0;
            else if (peak(x) > 5e-6) roomHold = quiet;
        }
        // Ceiling: pre-scale by 1/c, post-scale by c (limiter outputLimit
        // stays 1.0), detector gain from the oversampled domain blended in
        // over the ramp. At c == 1 with no detector target the whole
        // segment is skipped, keeping the default path identical.
        const double c = ceiling.tick();
        if (!ceiling.left) ceilingBlend = truePeakOn ? 1 : 0;
        else {
            const double denom = ceiling.target - ceilingFrom;
            double frac = denom ? (c - ceilingFrom)/denom : 1;
            if (frac < 0) frac = 0;
            if (frac > 1) frac = 1;
            ceilingBlend = ceilingBlendFrom +
                ((truePeakOn ? 1 : 0) - ceilingBlendFrom)*frac;
        }
        const bool active = truePeakOn || c != 1.0 || ceilingBlend != 0;
        Stereo gains{1, 1};
        if (active) {
            x[0] /= c;
            x[1] /= c;
            Stereo detected;
            truePeakStep(x, detected);
            gains[0] = 1 - (1 - detected[0])*ceilingBlend;
            gains[1] = 1 - (1 - detected[1])*ceilingBlend;
            tpRunning = true;
        } else tpRunning = false;
        double *out[] = {&x[0], &x[1]};
        limiter.process(out, 1);
        if (active) {
            x[0] *= c*gains[0];
            x[1] *= c*gains[1];
        }
        if (!std::isfinite(x[0]) || !std::isfinite(x[1])) return false;
        const double bound = active ? c : 1.0;
        left = static_cast<float>(std::clamp(x[0], -bound, bound));
        right = static_cast<float>(std::clamp(x[1], -bound, bound));
        return true;
    }
};

static bool supportedRate(uint32_t rate) {
    return rate == 44100 || rate == 48000 || rate == 96000;
}

namespace {
// libebur128 1.2.6 rewrites shared gate tables in ebur128_init and reads them
// while adding and gating, so every libebur128 call holds this lock.
// Offline only; rendering never takes it.
std::mutex ebur128Lock;

sm_status meterStatus(int status) {
    if (status == EBUR128_SUCCESS) return SM_OK;
    return status == EBUR128_ERROR_NOMEM ? SM_ERR_MEMORY : SM_ERR_FAULT;
}
} // namespace

struct sm_meter {
    ebur128_state *state = nullptr;
    bool failed = false;

    sm_meter() = default;
    sm_meter(const sm_meter &) = delete;
    sm_meter &operator=(const sm_meter &) = delete;
    ~sm_meter() {
        if (!state) return;
        try {
            std::lock_guard<std::mutex> lock(ebur128Lock);
            ebur128_destroy(&state);
        } catch (...) {}
    }

    sm_status open(uint32_t rate, int mode) {
        std::lock_guard<std::mutex> lock(ebur128Lock);
        state = ebur128_init(2, rate, mode);
        return state ? SM_OK : SM_ERR_MEMORY;
    }

    sm_status add(const float *lr, uint32_t frames) {
        std::array<float, 2048> block;
        while (frames) {
            const auto n = std::min(frames, 1024u);
            for (uint32_t i = 0; i < 2*n; ++i) block[i] = clean(*lr++);
            // One block per lock, so concurrent measurements interleave.
            std::lock_guard<std::mutex> lock(ebur128Lock);
            const int status = ebur128_add_frames_float(state, block.data(), n);
            if (status != EBUR128_SUCCESS) return meterStatus(status);
            frames -= n;
        }
        return SM_OK;
    }

    sm_status loudness(float *lufs) const {
        std::lock_guard<std::mutex> lock(ebur128Lock);
        double result = 0;
        const int status = ebur128_loudness_global(state, &result);
        if (status == EBUR128_SUCCESS) *lufs = static_cast<float>(result);
        return meterStatus(status);
    }

    sm_status truePeak(float *dbtp) const {
        std::lock_guard<std::mutex> lock(ebur128Lock);
        double highest = 0;
        for (unsigned c = 0; c < 2; ++c) {
            double value = 0;
            const int status = ebur128_true_peak(state, c, &value);
            if (status != EBUR128_SUCCESS) return meterStatus(status);
            highest = std::max(highest, value);
        }
        *dbtp = highest > 0 ? static_cast<float>(20*std::log10(highest)) : -INFINITY;
        return SM_OK;
    }
};

sm_status sm_measure_lufs(uint32_t rate, const float *lr, uint32_t frames, float *lufs) {
    if (!supportedRate(rate) || !lr || !frames || !lufs) return SM_ERR_ARGUMENT;
    try {
        sm_meter meter;
        auto status = meter.open(rate, EBUR128_MODE_I); // no true peak: keep it fast
        if (status == SM_OK) status = meter.add(lr, frames);
        if (status == SM_OK) status = meter.loudness(lufs);
        return status;
    } catch (...) {
        return SM_ERR_FAULT;
    }
}

sm_status sm_meter_create(uint32_t rate, sm_meter **out) {
    if (!out) return SM_ERR_ARGUMENT;
    *out = nullptr;
    if (!supportedRate(rate)) return SM_ERR_ARGUMENT;
    try {
        auto meter = std::make_unique<sm_meter>();
        const auto status = meter->open(rate, EBUR128_MODE_I | EBUR128_MODE_TRUE_PEAK);
        if (status == SM_OK) *out = meter.release();
        return status;
    } catch (const std::bad_alloc &) {
        return SM_ERR_MEMORY;
    } catch (...) {
        return SM_ERR_FAULT;
    }
}

void sm_meter_destroy(sm_meter *meter) { delete meter; }

sm_status sm_meter_add(sm_meter *meter, const float *lr, uint32_t frames) {
    if (!meter || !lr || !frames) return SM_ERR_ARGUMENT;
    if (meter->failed) return SM_ERR_FAULT;
    sm_status status = SM_ERR_FAULT;
    try {
        status = meter->add(lr, frames);
    } catch (...) {}
    // A partly added input cannot be resumed.
    meter->failed = status != SM_OK;
    return status;
}

sm_status sm_meter_read(const sm_meter *meter, float *lufs, float *true_peak_dbtp) {
    if (!meter || !lufs || !true_peak_dbtp) return SM_ERR_ARGUMENT;
    if (meter->failed) return SM_ERR_FAULT;
    try {
        float loudness = 0, truePeak = 0;
        auto status = meter->loudness(&loudness);
        if (status == SM_OK) status = meter->truePeak(&truePeak);
        if (status == SM_OK) {
            *lufs = loudness;
            *true_peak_dbtp = truePeak;
        }
        return status;
    } catch (...) {
        return SM_ERR_FAULT;
    }
}

sm_status sm_set_track_loudness(sm_mixer *m, float measured, float target) {
    if (!m || !(target >= -36 && target <= -10) ||
        !(measured == -INFINITY || (measured >= -70 && measured <= 60)))
        return SM_ERR_ARGUMENT;
    if (m->fault) return SM_ERR_FAULT;
    if (m->draining) return SM_ERR_STATE;
    const double scale = measured == -INFINITY ? 1.0 :
        std::pow(10.0, std::min(12.0, double(target) - measured)/20);
    m->track.set(scale, (m->rate + 99)/100);
    return SM_OK;
}

sm_status sm_create(uint32_t version, uint32_t rate, uint32_t frames, uint32_t bypass,
                    const sm_settings *initial, sm_mixer **out) {
    if (!out) return SM_ERR_ARGUMENT;
    *out = nullptr;
    if (version != SM_API_VERSION) return SM_ERR_VERSION;
    Settings initialSettings;
    if (auto status = validate(initial, initialSettings)) return status;
    if (!supportedRate(rate) ||
        !frames || frames > 65536 || bypass > 1) return SM_ERR_ARGUMENT;
    try {
        auto m = std::make_unique<sm_mixer>();
        if (!m->phones) return SM_ERR_MEMORY;
        if (!m->prepare(rate, frames, bypass)) return SM_ERR_FAULT;
        m->settings(initialSettings, 0);
        m->reset();
        *out = m.release();
        return SM_OK;
    } catch (const std::bad_alloc &) {
        return SM_ERR_MEMORY;
    } catch (...) {
        return SM_ERR_FAULT;
    }
}

uint32_t sm_library_version(void) { return SM_LIBRARY_VERSION; }
void sm_destroy(sm_mixer *m) { delete m; }
uint32_t sm_delay_frames(const sm_mixer *m) { return m ? m->delay : 0; }
uint32_t sm_max_tail_frames(const sm_mixer *m) { return m ? m->tail : 0; }

static sm_status retarget(sm_mixer *m, const sm_settings *s, bool whileDraining) {
    if (!m) return SM_ERR_ARGUMENT;
    Settings targetSettings;
    if (auto status = validate(s, targetSettings)) return status;
    if (m->fault) return SM_ERR_FAULT;
    if (m->draining && !whileDraining) return SM_ERR_STATE;
    m->settings(targetSettings, (m->rate + 99)/100);
    return SM_OK;
}

sm_status sm_set_settings(sm_mixer *m, const sm_settings *s) {
    return retarget(m, s, false);
}

sm_status sm_update_settings(sm_mixer *m, const sm_settings *s) {
    return retarget(m, s, true);
}

sm_status sm_reverb_preset(uint32_t preset, sm_reverb_space *space, float *suggested_mix) {
    static constexpr struct { float room_ms, decay_s, mix; } presets[] = {
        {30, 0.51f, 0.37f}, {60, 1.2f, 0.38f}, {70, 1.98f, 0.41f}, {80, 3, 0.44f}};
    if (preset > SM_REVERB_LARGE_HALL || !space || !suggested_mix) return SM_ERR_ARGUMENT;
    *space = {SM_REVERB_VERSION, presets[preset].room_ms, presets[preset].decay_s};
    *suggested_mix = presets[preset].mix;
    return SM_OK;
}

sm_status sm_set_reverb_space(sm_mixer *m, const sm_reverb_space *s) {
    if (!m) return SM_ERR_ARGUMENT;
    if (auto status = validate(s)) return status;
    if (m->fault) return SM_ERR_FAULT;
    if (double(m->room.roomMs) == s->room_ms && double(m->room.rt20) == s->decay_s/3.0) return SM_OK;
    m->space(*s);
    // Moved delay taps can bring older echoes back after the countdown ran out,
    // so count again unless the drain is over. Never shrink the window: echoes
    // of the previous space may still be sounding.
    m->quiet = std::max(m->quiet, m->quietWindow());
    if (!m->done()) m->roomHold = m->quiet;
    return SM_OK;
}

sm_status sm_reset(sm_mixer *m) {
    if (!m) return SM_ERR_ARGUMENT;
    try {
        m->reset();
        return SM_OK;
    } catch (...) {
        m->fault = true;
        return SM_ERR_FAULT;
    }
}

namespace {
sm_status run(sm_mixer *m, float *l, float *r, uint32_t stride, uint32_t n,
              bool drain, uint32_t *written = nullptr, uint32_t *done = nullptr) {
    if (written) *written = 0;
    if (done) *done = 0;
    if (!m || !n || n > m->maximum || !l || !r) return SM_ERR_ARGUMENT;
    auto silence = [&](uint32_t from, sm_status status) {
        for (uint32_t i = from; i < n; ++i) l[i*stride] = r[i*stride] = 0;
        return status;
    };
    if (drain && (!written || !done)) return silence(0, SM_ERR_ARGUMENT);
    if (m->fault) return silence(0, SM_ERR_FAULT);
    if (!drain && m->draining) return silence(0, SM_ERR_STATE);
    if (drain) m->draining = true;
    else {
        m->started = true;
        if (m->bypass) return SM_OK;
    }
    try {
        [[maybe_unused]] AudioScope scope;
        [[maybe_unused]] stfx::StopDenormals flush;
        uint32_t i = 0;
        for (; i < n && !(drain && m->done()); ++i) {
            if (!m->render(l[i*stride], r[i*stride])) {
                m->fault = true;
                return silence(0, SM_ERR_FAULT);
            }
        }
        if (drain) {
            *written = i;
            *done = m->done();
            return silence(i, SM_OK);
        }
        return SM_OK;
    } catch (...) {
        m->fault = true;
        return silence(0, SM_ERR_FAULT);
    }
}
} // namespace

sm_status sm_process_planar(sm_mixer *m, float *l, float *r, uint32_t n) {
    return run(m, l, r, 1, n, false);
}
sm_status sm_process_interleaved(sm_mixer *m, float *lr, uint32_t n) {
    return run(m, lr, lr ? lr + 1 : nullptr, 2, n, false);
}
sm_status sm_drain_planar(sm_mixer *m, float *l, float *r, uint32_t n,
                          uint32_t *written, uint32_t *done) {
    return run(m, l, r, 1, n, true, written, done);
}
sm_status sm_drain_interleaved(sm_mixer *m, float *lr, uint32_t n,
                              uint32_t *written, uint32_t *done) {
    return run(m, lr, lr ? lr + 1 : nullptr, 2, n, true, written, done);
}
