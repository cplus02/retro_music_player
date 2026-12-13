/* S02 Spike 3 helper: dump every (bank, preset, name) in a SoundFont.
 *
 * Output (stdout, TSV): bank<TAB>program<TAB>name, one preset per line.
 * Used to evaluate the SC-88 sub-capital fallback (CC0 & 0x78, prog)
 * against GeneralUser GS's actual bank layout.
 *
 * Build (from repo root):
 *   INC=Vendor/build/stage-fluidsynth/include
 *   LIB=Vendor/Frameworks/FluidSynth.xcframework/macos-arm64
 *   clang -O2 -o /tmp/spike3dump Scripts/spikes/spike_sc88_bank_dump.c \
 *     -I"$INC" "$LIB"/libfluidsynth.*.dylib -Wl,-rpath,"$PWD/$LIB"
 * Run: /tmp/spike3dump Vendor/SoundFonts/GeneralUser-GS.sf2
 */
#include <stdio.h>
#include <fluidsynth.h>

int main(int argc, char **argv)
{
    if (argc != 2)
    {
        fprintf(stderr, "usage: %s <soundfont>\n", argv[0]);
        return 2;
    }
    /* NB: settings must outlive the synth (it borrows the pointer). */
    fluid_settings_t *st = new_fluid_settings();
    fluid_settings_setint(st, "synth.threadsafe-api", 0);
    fluid_synth_t *s = new_fluid_synth(st);
    int id = fluid_synth_sfload(s, argv[1], 1);
    if (id < 0)
    {
        fprintf(stderr, "sfload failed\n");
        return 1;
    }
    fluid_sfont_t *sf = fluid_synth_get_sfont_by_id(s, id);
    fluid_sfont_iteration_start(sf);
    fluid_preset_t *p;
    int n = 0;
    while ((p = fluid_sfont_iteration_next(sf)) != NULL)
    {
        printf("%d\t%d\t%s\n", fluid_preset_get_banknum(p),
               fluid_preset_get_num(p), fluid_preset_get_name(p));
        n++;
    }
    fprintf(stderr, "presets: %d\n", n);
    delete_fluid_synth(s);
    delete_fluid_settings(st);
    return 0;
}
