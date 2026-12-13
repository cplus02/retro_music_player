/* S02 Spike 2: do two fluid_synth_t instances share sample RAM?
 *
 * Question (ENGINE_SPEC §10.1): when E16/E19 holds an active + a candidate
 * synth loaded with the same SF2/SF3, does sample memory double?
 *
 * Method: load in stages, each verified audible (functional proof):
 *   A = fileA, B = fileA (same path), C = fileB-or-fileA.
 * After each stage print zone/RSS marginals AND self-vmmap MALLOC_LARGE /
 * MALLOC_SMALL / TOTAL lines (region-level ground truth: one ~30MB LARGE
 * region total => shared; N of them => duplicated).
 * C from a byte-identical DIFFERENT PATH distinguishes path-keyed caching.
 * Then: extended-range probe (lazy decode?), survivorship after deleting
 * siblings, and retained-bytes after deleting all (cache eviction?).
 *
 * Build (from repo root):
 *   INC=Vendor/build/stage-fluidsynth/include
 *   LIB=Vendor/Frameworks/FluidSynth.xcframework/macos-arm64
 *   clang -O2 -o /tmp/spike2 Scripts/spikes/spike_fluidsynth_sample_cache.c \
 *     -I"$INC" "$LIB"/libfluidsynth.*.dylib -Wl,-rpath,"$PWD/$LIB"
 * Run: /tmp/spike2 <fileA> [<fileB>]
 * Exit 0 = experiment valid; 1 = a synth failed to render (untrustworthy).
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <unistd.h>
#include <malloc/malloc.h>
#include <mach/mach.h>
#include <fluidsynth.h>

#define SR 48000

static size_t zone_in_use(void)
{
    malloc_statistics_t st;
    malloc_zone_statistics(malloc_default_zone(), &st);
    return st.size_in_use;
}

static size_t rss_bytes(void)
{
    struct mach_task_basic_info info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO,
                  (task_info_t)&info, &count) != KERN_SUCCESS)
    {
        return 0;
    }
    return (size_t)info.resident_size;
}

static long file_size(const char *path)
{
    FILE *f = fopen(path, "rb");
    long n = -1;
    if (f != NULL)
    {
        fseek(f, 0, SEEK_END);
        n = ftell(f);
        fclose(f);
    }
    return n;
}

/* Print this process's vmmap summary lines for key regions. */
static void vmmap_lines(const char *tag)
{
    char cmd[128];
    snprintf(cmd, sizeof(cmd), "vmmap -summary %d 2>/dev/null", (int)getpid());
    FILE *p = popen(cmd, "r");
    if (p == NULL)
    {
        printf("[vmmap %s] (unavailable)\n", tag);
        return;
    }
    char line[256];
    while (fgets(line, sizeof(line), p) != NULL)
    {
        if (strstr(line, "MALLOC_LARGE") != NULL ||
            strstr(line, "MALLOC_SMALL") != NULL ||
            strstr(line, "MALLOC_NANO") != NULL ||
            (strstr(line, "TOTAL") != NULL && strstr(line, "REGION") == NULL))
        {
            /* squeeze to one informative line */
            char *nl = strchr(line, '\n');
            if (nl != NULL)
            {
                *nl = '\0';
            }
            printf("[vmmap %s] %s\n", tag, line);
        }
    }
    pclose(p);
}

/* Count MALLOC_LARGE regions (each big sample blob is usually one). */
static int vmmap_large_count(void)
{
    char cmd[128];
    snprintf(cmd, sizeof(cmd), "vmmap %d 2>/dev/null", (int)getpid());
    FILE *p = popen(cmd, "r");
    int n = -1;
    if (p != NULL)
    {
        char line[256];
        n = 0;
        while (fgets(line, sizeof(line), p) != NULL)
        {
            if (strstr(line, "MALLOC_LARGE") != NULL &&
                strstr(line, "REGION TYPE") == NULL)
            {
                n++;
            }
        }
        pclose(p);
    }
    return n;
}

static fluid_synth_t *make_synth(void)
{
    /* NB: the synth borrows the settings object for its whole lifetime;
     * deleting it early is use-after-free. Spike intentionally leaks it. */
    fluid_settings_t *st = new_fluid_settings();
    fluid_settings_setnum(st, "synth.sample-rate", (double)SR);
    fluid_settings_setint(st, "synth.threadsafe-api", 0);
    fluid_settings_setint(st, "synth.reverb.active", 0);
    fluid_settings_setint(st, "synth.chorus.active", 0);
    fluid_settings_setint(st, "synth.polyphony", 1024);
    return new_fluid_synth(st);
}

static double render_rms(fluid_synth_t *s, int frames)
{
    static float L[4800], R[4800];
    double acc = 0.0;
    int left = frames;
    while (left > 0)
    {
        int n = (left > 4800) ? 4800 : left;
        fluid_synth_write_float(s, n, L, 0, 1, R, 0, 1);
        for (int i = 0; i < n; i++)
        {
            acc += (double)L[i] * (double)L[i];
        }
        left -= n;
    }
    return sqrt(acc / (double)frames);
}

static double play_scale(fluid_synth_t *s, int sfont)
{
    unsigned id = (unsigned)sfont;
    fluid_synth_program_select(s, 0, id, 0u, 0u);
    fluid_synth_program_select(s, 1, id, 0u, 48u);
    fluid_synth_program_select(s, 9, id, 128u, 0u);
    for (int k = 36; k <= 84; k += 4)
    {
        fluid_synth_noteon(s, 0, k, 90);
        fluid_synth_noteon(s, 1, k, 80);
    }
    fluid_synth_noteon(s, 9, 36, 100);
    fluid_synth_noteon(s, 9, 38, 100);
    fluid_synth_noteon(s, 9, 42, 100);
    double rms = render_rms(s, SR / 2);
    fluid_synth_all_sounds_off(s, -1);
    render_rms(s, SR / 10);
    return rms;
}

static double play_extended(fluid_synth_t *s, int sfont)
{
    unsigned id = (unsigned)sfont;
    fluid_synth_program_select(s, 2, id, 0u, 0u);
    for (int k = 0; k < 128; k++)
    {
        fluid_synth_noteon(s, 2, k, 70);
    }
    for (int k = 35; k <= 81; k++)
    {
        fluid_synth_noteon(s, 9, k, 80);
    }
    double rms = render_rms(s, SR / 2);
    fluid_synth_all_sounds_off(s, -1);
    render_rms(s, SR / 10);
    return rms;
}

static fluid_synth_t *load_stage(const char *tag, const char *path,
                                 double *marginal)
{
    static double prev_z = 0.0;
    static int first = 1;
    fluid_synth_t *s = make_synth();
    int id = fluid_synth_sfload(s, path, 1);
    if (id < 0)
    {
        fprintf(stderr, "[FAIL] %s sfload failed\n", tag);
        exit(1);
    }
    double rms = play_scale(s, id);
    size_t z = zone_in_use(), r = rss_bytes();
    double dz = ((double)z - (first ? 0.0 : prev_z)) / 1048576.0;
    if (first)
    {
        dz = 0.0; /* baseline stage reports absolute */
        first = 0;
    }
    prev_z = (double)z;
    printf("[%s] sfid=%d rms=%.4f zone=%.1f MB (marginal %+.1f) rss=%.1f MB large_regions=%d\n",
           tag, id, rms, (double)z / 1048576.0, dz,
           (double)r / 1048576.0, vmmap_large_count());
    vmmap_lines(tag);
    if (rms < 1e-4)
    {
        fprintf(stderr, "[FAIL] %s renders silence\n", tag);
        exit(1);
    }
    if (marginal != NULL)
    {
        *marginal = dz;
    }
    return s;
}

int main(int argc, char **argv)
{
    if (argc < 2 || argc > 3)
    {
        fprintf(stderr, "usage: %s <fileA> [<fileB>]\n", argv[0]);
        return 2;
    }
    const char *fa = argv[1];
    const char *fb = (argc == 3) ? argv[2] : argv[1];
    printf("=== A=%s (%.1f MB) B=same-path C=%s (%.1f MB) ===\n", fa,
           (double)file_size(fa) / 1048576.0, fb, (double)file_size(fb) / 1048576.0);
    size_t z0 = zone_in_use(), r0 = rss_bytes();
    printf("[baseline] zone=%.1f MB rss=%.1f MB\n",
           (double)z0 / 1048576.0, (double)r0 / 1048576.0);

    double mA, mB, mC;
    fluid_synth_t *a = load_stage("A", fa, &mA);
    fluid_synth_t *b = load_stage("B", fa, &mB);
    fluid_synth_t *c = load_stage("C", fb, &mC);
    (void)mA;
    printf("[verdict] same-path marginal B=%+.1f MB, other-path C=%+.1f MB\n", mB, mC);

    size_t zx = zone_in_use();
    double xrms = play_extended(c, 1);
    printf("[extended on C] rms=%.4f zone %+.1f MB\n", xrms,
           ((double)zone_in_use() - (double)zx) / 1048576.0);

    delete_fluid_synth(a);
    delete_fluid_synth(b);
    double srms = play_scale(c, 1);
    printf("[survivor C] rms=%.4f %s\n", srms,
           (srms < 1e-4) ? "(BROKEN!)" : "(healthy)");
    if (srms < 1e-4)
    {
        fprintf(stderr, "[FAIL] survivor went silent\n");
        return 1;
    }
    delete_fluid_synth(c);
    double retained = ((double)zone_in_use() - (double)z0) / 1048576.0;
    printf("[all deleted] zone retained %+.1f MB %s\n", retained,
           (retained < 5.0) ? "(evicted)" : "(retained?)");
    (void)r0;
    return 0;
}
