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

sm_status validate(const sm_settings *s) {
    if (!s) return SM_ERR_ARGUMENT;
    if (s->version != SM_SETTINGS_VERSION) return SM_ERR_VERSION;
    for (float db : s->eq_db)
        if (!(db >= -12 && db <= 12)) return SM_ERR_ARGUMENT;
    return s->reverb_mix >= 0 && s->reverb_mix <= 1 && s->width >= 0 && s->width <= 2
        && s->master_gain >= 0 && s->master_gain <= 2 && s->crossfeed <= 1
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
    uint32_t drained, pending, roomHold;
    Band bands[10];
    Ramp wet, width, feed, gain;
    Ramp track{1, 1};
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
        // Backend parameters never change after configuration: avoid STFX's
        // independent 20 ms fades. Host automation lives entirely in Ramp.
        room.dry = 0;
        room.wet = 1;
        limiter.attackMs = 5;
        limiter.outputLimit = 1;
        limiter.linkChannels = 1;
        limiter.releaseMs = 50;
        if (!room.configure(rate, 1) || !limiter.configure(rate, 1)) return false;
        delay = raw ? 0 : limiter.latencySamples();
        tail = raw ? 0 : rate*4;
        for (int i = 0; i < 10; ++i) bands[i].frequency = 31.25*(1 << i)/rate;
        return raw || delay == (rate + 199)/200;
    }

    void settings(const sm_settings &s, uint32_t length) {
        for (int i = 0; i < 10; ++i) {
            bands[i].db.set(s.eq_db[i], length);
            bands[i].active.set(s.eq_db[i] != 0, length);
        }
        wet.set(s.reverb_mix, length);
        width.set(s.width, length);
        feed.set(s.crossfeed, length);
        gain.set(s.master_gain, length);
    }

    void reset() {
        started = draining = fault = false;
        drained = pending = roomHold = 0;
        for (auto &b : bands) {
            b.db.set(b.db.target, 0);
            b.active.set(b.active.target, 0);
            b.configure();
            for (auto &f : b.filter) f.reset();
        }
        for (Ramp *r : {&wet, &width, &feed, &gain, &track}) r->set(r->target, 0);
        room.reset();
        bs2b_clear(phones.get());
        // PeakHold::reset preserves its current length. Normalize before
        // resetting so a fresh and a previously used instance start alike.
        for (auto &e : limiter.channelEnvelopes) e.peakHold.set(delay);
        limiter.reset();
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
        if (peak(x) > 1e-6) roomHold = rate*15/100;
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
            // Require 150 ms of quiet with 6 dB margin only for audible reverb.
            if ((!mix && !wet.target) || (!gain.value && !gain.target)) roomHold = 0;
            else if (peak(x) > 5e-6) roomHold = rate*15/100;
        }
        double *out[] = {&x[0], &x[1]};
        limiter.process(out, 1);
        if (!std::isfinite(x[0]) || !std::isfinite(x[1])) return false;
        left = static_cast<float>(std::clamp(x[0], -1., 1.));
        right = static_cast<float>(std::clamp(x[1], -1., 1.));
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
    if (auto status = validate(initial)) return status;
    if (!supportedRate(rate) ||
        !frames || frames > 65536 || bypass > 1) return SM_ERR_ARGUMENT;
    try {
        auto m = std::make_unique<sm_mixer>();
        if (!m->phones) return SM_ERR_MEMORY;
        if (!m->prepare(rate, frames, bypass)) return SM_ERR_FAULT;
        m->settings(*initial, 0);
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
    if (auto status = validate(s)) return status;
    if (m->fault) return SM_ERR_FAULT;
    if (m->draining && !whileDraining) return SM_ERR_STATE;
    m->settings(*s, (m->rate + 99)/100);
    return SM_OK;
}

sm_status sm_set_settings(sm_mixer *m, const sm_settings *s) {
    return retarget(m, s, false);
}

sm_status sm_update_settings(sm_mixer *m, const sm_settings *s) {
    return retarget(m, s, true);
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
