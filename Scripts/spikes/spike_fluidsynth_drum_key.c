/* S02 Spike 1: per-drum-key params via public voice API.
 *
 * Question (ENGINE_SPEC §10.1): can fluid_synth_noteon -> get_voicelist ->
 * fluid_voice_gen_set + fluid_voice_update_param retune ONE drum key with
 * zero extra malloc, leaving other keys untouched?
 *
 * KEY FINDING (mechanism): update_param only PUSHES rvoice events into a
 * staging area; they become visible to the render thread only after a
 * FLUSH, which happens exclusively in synth-level api_exit()
 * (fluid_rvoice_event.c: push stages via queue_stored; flush in
 * fluid_rvoice_event.h commits; render_blocks dispatches at block start).
 * Voice-level calls alone therefore NEVER take effect. E16's working
 * pattern is: noteon -> voicelist -> gen_set -> update_param ->
 * flush_events() (a cheap wrapped get_voicelist) -> render.
 *
 * Verdicts:
 *   (a0) pre-render update WITHOUT flush is inert (trap documentation);
 *   (a3) pre-render / +1-frame / +64-frame update WITH flush takes effect
 *        (kick +1200 cents i.e. COARSE+12, hard-panned);
 *   (b)  snare voice gens read back at defaults while kick is modded;
 *   (c)  500 steady-state iterations of the E16 pattern allocate 0 bytes.
 *
 * Build (from repo root):
 *   INC=Vendor/build/stage-fluidsynth/include
 *   LIB=Vendor/Frameworks/FluidSynth.xcframework/macos-arm64
 *   clang -O2 -o /tmp/spike1 Scripts/spikes/spike_fluidsynth_drum_key.c \
 *     -I"$INC" "$LIB"/libfluidsynth.*.dylib -framework Accelerate \
 *     -Wl,-rpath,"$PWD/$LIB"
 * Run: /tmp/spike1 Vendor/SoundFonts/GeneralUser-GS.sf2
 * Exit 0 = all verdicts PASS; 1 = any FAIL (reasons printed).
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <malloc/malloc.h>
#include <fluidsynth.h>
#include <Accelerate/Accelerate.h>

#define SR 48000
#define CH_DRUM 9 /* 0-based Ch10 */
#define KICK 36
#define SNARE 38

static float *g_l = NULL, *g_r = NULL; /* render scratch (1s stereo) */

/* Render n frames into g_l/g_r. Returns 0 on success. */
static int render(fluid_synth_t *s, int n)
{
    return fluid_synth_write_float(s, n, g_l, 0, 1, g_r, 0, 1);
}

/* Render n frames into g_l/g_r starting at frame offset off. */
static int render_at(fluid_synth_t *s, int n, int off)
{
    return fluid_synth_write_float(s, n, g_l, off, 1, g_r, off, 1);
}

static double rms(const float *b, int n)
{
    double acc = 0.0;
    for (int i = 0; i < n; i++)
    {
        acc += (double)b[i] * (double)b[i];
    }
    return sqrt(acc / (double)n);
}

/* Peak-bin freq + centroid over first N frames (Hann + 4096 complex FFT). */
static void spectrum(const float *l, const float *r, int n,
                     double *peak_hz, double *centroid)
{
    const int N = 4096, HALF = N / 2, LOGN = 12;
    DSPComplex *tc = malloc(sizeof(DSPComplex) * (size_t)N);
    float *realp = malloc(sizeof(float) * (size_t)N);
    float *imagp = malloc(sizeof(float) * (size_t)N);
    float *mags = malloc(sizeof(float) * (size_t)HALF);
    for (int i = 0; i < N; i++)
    {
        double w = 0.5 - 0.5 * cos(2.0 * M_PI * (double)i / (double)(N - 1));
        double s = (i < n) ? (double)l[i] + (double)r[i] : 0.0;
        tc[i].real = (float)(s * w);
        tc[i].imag = 0.0f;
    }
    DSPSplitComplex sc = { realp, imagp };
    FFTSetup setup = vDSP_create_fftsetup(LOGN, kFFTRadix2);
    /* NB: vDSP complex strides count floats, hence input stride 2. */
    vDSP_ctoz(tc, 2, &sc, 1, N);
    vDSP_fft_zip(setup, &sc, 1, LOGN, kFFTDirection_Forward);
    vDSP_zvmags(&sc, 1, mags, 1, HALF);
    vDSP_destroy_fftsetup(setup);
    int best = 1;
    for (int i = 2; i < HALF; i++)
    {
        if (mags[i] > mags[best])
        {
            best = i;
        }
    }
    double num = 0.0, den = 0.0;
    for (int i = 1; i < HALF; i++)
    {
        num += (double)i * (double)mags[i];
        den += (double)mags[i];
    }
    double bin_hz = (double)SR / (double)N;
    *peak_hz = (double)best * bin_hz;
    *centroid = (den > 0.0) ? (num / den) * bin_hz : 0.0;
    free(tc);
    free(realp);
    free(imagp);
    free(mags);
}

/* Find the playing voice for (chan,key) using a caller-owned buffer. */
static fluid_voice_t *find_voice(fluid_synth_t *s, int chan, int key,
                                 fluid_voice_t **buf, int bufsize)
{
    fluid_synth_get_voicelist(s, buf, bufsize, -1);
    for (int i = 0; i < bufsize && buf[i] != NULL; i++)
    {
        if (fluid_voice_get_channel(buf[i]) == chan &&
            fluid_voice_get_key(buf[i]) == key)
        {
            return buf[i];
        }
    }
    return NULL;
}

/* Commit staged rvoice events. update_param() only pushes to staging; the
 * commit happens in synth-level api_exit(). This minimal wrapped call
 * (bufsize 1: stops at the first playing voice) is E16's flush vehicle:
 * lock-free under synth.threadsafe-api=0 (atomic ringbuffer commit). */
static void flush_events(fluid_synth_t *s)
{
    fluid_voice_t *dummy = NULL;
    fluid_synth_get_voicelist(s, &dummy, 1, -1);
}

static size_t zone_in_use(void)
{
    malloc_statistics_t st;
    malloc_zone_statistics(malloc_default_zone(), &st);
    return st.size_in_use;
}

static void silence(fluid_synth_t *s)
{
    fluid_synth_all_sounds_off(s, -1);
    render(s, SR / 10);
}

int main(int argc, char **argv)
{
    if (argc != 2)
    {
        fprintf(stderr, "usage: %s <GeneralUser-GS.sf2>\n", argv[0]);
        return 2;
    }
    int fails = 0;
    g_l = malloc(sizeof(float) * SR);
    g_r = malloc(sizeof(float) * SR);

    fluid_settings_t *settings = new_fluid_settings();
    fluid_settings_setnum(settings, "synth.sample-rate", (double)SR);
    fluid_settings_setint(settings, "synth.audio-channels", 1);
    fluid_settings_setint(settings, "synth.midi-channels", 16);
    fluid_settings_setint(settings, "synth.threadsafe-api", 0); /* E16 config */
    fluid_settings_setint(settings, "synth.reverb.active", 0);
    fluid_settings_setint(settings, "synth.chorus.active", 0);
    fluid_settings_setint(settings, "synth.polyphony", 256);
    fluid_synth_t *s = new_fluid_synth(settings);
    int sfid = fluid_synth_sfload(s, argv[1], 1);
    if (sfid < 0)
    {
        fprintf(stderr, "sfload failed\n");
        return 2;
    }
    fluid_synth_program_select(s, CH_DRUM, (unsigned)sfid, 128u, 0u);

    /* ---- CONTROL: kick alone, unmodded ---- */
    fluid_synth_noteon(s, CH_DRUM, KICK, 100);
    render(s, SR);
    fluid_synth_noteoff(s, CH_DRUM, KICK);
    double k0_peak, k0_cent, k0_lr;
    {
        double rl = rms(g_l, SR), rr = rms(g_r, SR);
        spectrum(g_l, g_r, SR, &k0_peak, &k0_cent);
        k0_lr = rl / (rr + 1e-9);
        printf("[control] kick peak=%.1fHz centroid=%.1fHz L/R=%.3f (L=%.4f R=%.4f)\n",
               k0_peak, k0_cent, k0_lr, rl, rr);
    }
    silence(s);

    /* ---- (a0) TRAP: pre-render update WITHOUT flush must be inert ---- */
    fluid_voice_t *vbuf[256];
    fluid_synth_noteon(s, CH_DRUM, KICK, 100);
    fluid_voice_t *kick = find_voice(s, CH_DRUM, KICK, vbuf, 256);
    if (kick == NULL)
    {
        printf("[FAIL] kick voice not visible before first render\n");
        return 1;
    }
    float d_coarse = fluid_voice_gen_get(kick, GEN_COARSETUNE);
    float d_pan = fluid_voice_gen_get(kick, GEN_PAN);
    printf("[a0] kick defaults: COARSETUNE=%.1f PAN=%.1f\n", d_coarse, d_pan);
    /* +12 semitones == +1200 cents; pan to the opposite extreme. */
    float pan_set = (d_pan >= 250.0f) ? d_pan - 500.0f : d_pan + 500.0f;
    fluid_voice_gen_set(kick, GEN_COARSETUNE, d_coarse + 12.0f);
    fluid_voice_update_param(kick, GEN_COARSETUNE);
    fluid_voice_gen_set(kick, GEN_PAN, pan_set);
    fluid_voice_update_param(kick, GEN_PAN);
    /* NOTE: deliberately no flush. */
    render(s, SR);
    fluid_synth_noteoff(s, CH_DRUM, KICK);
    {
        double rl = rms(g_l, SR), rr = rms(g_r, SR);
        double p, c;
        spectrum(g_l, g_r, SR, &p, &c);
        double pr = p / (k0_peak + 1e-9), cr = c / (k0_cent + 1e-9);
        double lr = rl / (rr + 1e-9);
        double sw = (lr > k0_lr) ? (lr / (k0_lr + 1e-9)) : (k0_lr / (lr + 1e-9));
        printf("[a0] no-flush ratios: peak x%.2f centroid x%.2f swing %.2fx (want ~1.0)\n",
               pr, cr, sw);
        if (pr < 0.95 || pr > 1.05 || cr < 0.95 || cr > 1.05 || sw > 1.5)
        {
            printf("[FAIL] (a0) unflushed update had an effect (model changed?)\n");
            fails++;
        }
        else
        {
            printf("[PASS] (a0) unflushed update is inert (trap confirmed)\n");
        }
    }
    silence(s);

    /* ---- (a3) E16 PATTERN with flush: pre / +1 frame / +64 frames ---- */
    {
        static const int KS[] = { -1, 1, 64 };
        for (int vi = 0; vi < 3; vi++)
        {
            int K = KS[vi];
            double c_peak, c_cent, c_lr, m_peak, m_cent, m_lr;
            silence(s);
            fluid_synth_noteon(s, CH_DRUM, KICK, 100);
            if (K < 0)
            {
                render(s, SR);
            }
            else
            {
                render_at(s, K, 0);
                render_at(s, SR - K, K);
            }
            fluid_synth_noteoff(s, CH_DRUM, KICK);
            {
                double rl = rms(g_l, SR), rr = rms(g_r, SR);
                spectrum(g_l, g_r, SR, &c_peak, &c_cent);
                c_lr = rl / (rr + 1e-9);
            }
            silence(s);
            fluid_synth_noteon(s, CH_DRUM, KICK, 100);
            if (K >= 0)
            {
                render_at(s, K, 0);
            }
            kick = find_voice(s, CH_DRUM, KICK, vbuf, 256);
            if (kick == NULL)
            {
                printf("[FAIL] (a3,K=%d) voice not found\n", K);
                fails++;
                continue;
            }
            fluid_voice_gen_set(kick, GEN_COARSETUNE, d_coarse + 12.0f);
            fluid_voice_update_param(kick, GEN_COARSETUNE);
            fluid_voice_gen_set(kick, GEN_PAN, pan_set);
            fluid_voice_update_param(kick, GEN_PAN);
            flush_events(s);
            if (K < 0)
            {
                render(s, SR);
            }
            else
            {
                render_at(s, SR - K, K);
            }
            fluid_synth_noteoff(s, CH_DRUM, KICK);
            {
                double rl = rms(g_l, SR), rr = rms(g_r, SR);
                spectrum(g_l, g_r, SR, &m_peak, &m_cent);
                m_lr = rl / (rr + 1e-9);
            }
            double pr = m_peak / (c_peak + 1e-9), cr = m_cent / (c_cent + 1e-9);
            double sw = (m_lr > c_lr) ? (m_lr / (c_lr + 1e-9)) : (c_lr / (m_lr + 1e-9));
            printf("[a3,K=%d] peak %.1f->%.1f (x%.2f) centroid %.1f->%.1f (x%.2f) L/R %.3f->%.3f (swing %.1fx)\n",
                   K, c_peak, m_peak, pr, c_cent, m_cent, cr, c_lr, m_lr, sw);
            if (pr < 1.6 || pr > 2.4 || cr < 1.5 || cr > 2.5 || sw < 4.0)
            {
                printf("[FAIL] (a3,K=%d) flushed update ineffective\n", K);
                fails++;
            }
            else
            {
                printf("[PASS] (a3,K=%d) flushed update takes effect\n", K);
            }
            silence(s);
        }
    }

    /* ---- (b) ISOLATION: modded kick + pristine snare together ---- */
    fluid_synth_noteon(s, CH_DRUM, KICK, 100);
    kick = find_voice(s, CH_DRUM, KICK, vbuf, 256);
    fluid_voice_gen_set(kick, GEN_COARSETUNE, d_coarse + 12.0f);
    fluid_voice_update_param(kick, GEN_COARSETUNE);
    fluid_voice_gen_set(kick, GEN_PAN, pan_set);
    fluid_voice_update_param(kick, GEN_PAN);
    flush_events(s);
    fluid_synth_noteon(s, CH_DRUM, SNARE, 100);
    fluid_voice_t *snare = find_voice(s, CH_DRUM, SNARE, vbuf, 256);
    if (kick == NULL || snare == NULL)
    {
        printf("[FAIL] (b) voices missing (kick=%p snare=%p)\n",
               (void *)kick, (void *)snare);
        fails++;
    }
    else
    {
        float s_coarse = fluid_voice_gen_get(snare, GEN_COARSETUNE);
        float s_pan = fluid_voice_gen_get(snare, GEN_PAN);
        float k_coarse = fluid_voice_gen_get(kick, GEN_COARSETUNE);
        float k_pan = fluid_voice_gen_get(kick, GEN_PAN);
        printf("[iso] snare gens: COARSE=%.1f PAN=%.1f | kick gens: COARSE=%.1f PAN=%.1f\n",
               s_coarse, s_pan, k_coarse, k_pan);
        if (s_coarse != d_coarse || s_pan != d_pan)
        {
            printf("[FAIL] (b) snare gens leaked (want COARSE=%.1f PAN=%.1f)\n",
                   d_coarse, d_pan);
            fails++;
        }
        else
        {
            printf("[PASS] (b) snare untouched while kick modded\n");
        }
    }
    render(s, SR); /* combined ring-out; must not crash */
    {
        double rl = rms(g_l, SR), rr = rms(g_r, SR);
        printf("[iso] combined RMS L=%.4f R=%.4f\n", rl, rr);
        if (rl < 1e-4 && rr < 1e-4)
        {
            printf("[FAIL] (b) combined render silent\n");
            fails++;
        }
    }
    silence(s);

    /* ---- (c) MALLOC: E16 pattern (pre-render + flush) must not grow heap -- */
    for (int i = 0; i < 50; i++) /* warmup */
    {
        fluid_synth_noteon(s, CH_DRUM, KICK, 100);
        fluid_synth_noteon(s, CH_DRUM, SNARE, 90);
        kick = find_voice(s, CH_DRUM, KICK, vbuf, 256);
        if (kick != NULL)
        {
            fluid_voice_gen_set(kick, GEN_COARSETUNE, d_coarse + 12.0f);
            fluid_voice_update_param(kick, GEN_COARSETUNE);
            fluid_voice_gen_set(kick, GEN_PAN, pan_set);
            fluid_voice_update_param(kick, GEN_PAN);
            flush_events(s);
        }
        render(s, 64);
        fluid_synth_noteoff(s, CH_DRUM, KICK);
        fluid_synth_noteoff(s, CH_DRUM, SNARE);
        render(s, 64);
    }
    size_t before = zone_in_use();
    for (int i = 0; i < 500; i++)
    {
        fluid_synth_noteon(s, CH_DRUM, KICK, 100);
        fluid_synth_noteon(s, CH_DRUM, SNARE, 90);
        kick = find_voice(s, CH_DRUM, KICK, vbuf, 256);
        if (kick != NULL)
        {
            fluid_voice_gen_set(kick, GEN_COARSETUNE, d_coarse + 12.0f);
            fluid_voice_update_param(kick, GEN_COARSETUNE);
            fluid_voice_gen_set(kick, GEN_PAN, pan_set);
            fluid_voice_update_param(kick, GEN_PAN);
            flush_events(s);
        }
        render(s, 64);
        fluid_synth_noteoff(s, CH_DRUM, KICK);
        fluid_synth_noteoff(s, CH_DRUM, SNARE);
        render(s, 64);
    }
    size_t after = zone_in_use();
    printf("[verdict-c] zone bytes before=%zu after=%zu delta=%zd (want 0)\n",
           before, after, (ssize_t)(after - before));
    if (after != before)
    {
        printf("[FAIL] (c) heap grew during steady-state drum-key path\n");
        fails++;
    }
    else
    {
        printf("[PASS] (c) zero heap growth over 500 iterations\n");
    }

    delete_fluid_synth(s);
    delete_fluid_settings(settings);
    free(g_l);
    free(g_r);
    printf(fails ? "SPIKE1 RESULT: FAIL (%d)\n" : "SPIKE1 RESULT: PASS\n", fails);
    return fails ? 1 : 0;
}
