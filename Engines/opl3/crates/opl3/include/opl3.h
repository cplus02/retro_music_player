#ifndef OPL3_H
#define OPL3_H
/*
 * C ABI for the in-house OPL3 engine (MIT, no third-party code).
 *
 * Control thread only — these may allocate:
 *   opl_new, opl_free, opl_set_sample_rate, opl_set_chips, opl_load_wopl
 * opl_select_bank is also control-thread only. It does not allocate.
 *
 * Every other call is safe on the render thread. The success path does
 * not allocate. A panic stays inside the engine: opl_failed() becomes 1
 * and later opl_render() calls write silence.
 */
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct OPL3Engine OPL3Engine;

/* Control thread only. NULL if the engine cannot be built. */
OPL3Engine *opl_new(float sample_rate);
/* Control thread only. */
void opl_free(OPL3Engine *engine);
/* Control thread only. Do not call from the render thread. */
void opl_set_sample_rate(OPL3Engine *engine, float sample_rate);
/* Control thread only. Voices past the new budget are silenced. */
void opl_set_chips(OPL3Engine *engine, int count);
int opl_chips(const OPL3Engine *engine);

/* 1 after a panic. Later renders are silence until the engine is freed. */
int opl_failed(const OPL3Engine *engine);

/* 0 = chip algorithm. 1 = smart clarity fully open. Safe between renders. */
void opl_set_smart_clarity(OPL3Engine *engine, float amount);
float opl_smart_clarity(const OPL3Engine *engine);

/* Honky-tonk modulator x0.75. Default on (1). Does not allocate. */
void opl_set_honky_trim(OPL3Engine *engine, int enabled);
int opl_honky_trim(const OPL3Engine *engine);
/* Modulator tremolo at half depth. Default on (1). Does not allocate. */
void opl_set_mod_tremolo_trim(OPL3Engine *engine, int enabled);
int opl_mod_tremolo_trim(const OPL3Engine *engine);

/* Control thread only. 0 on success, -1 on failure (engine is then failed). */
int opl_load_wopl(OPL3Engine *engine, const uint8_t *data, size_t len);
/* Control thread only. 1 on success, 0 when the index is missing. */
int opl_select_bank(OPL3Engine *engine, size_t index);
int opl_bank_count(const OPL3Engine *engine);
int opl_bank_name(const OPL3Engine *engine, int index, char *out, size_t out_len);

void opl_note_on(OPL3Engine *engine, uint8_t ch, uint8_t note, uint8_t velocity);
void opl_note_off(OPL3Engine *engine, uint8_t ch, uint8_t note);
void opl_cc(OPL3Engine *engine, uint8_t ch, uint8_t cc, uint8_t value);
void opl_program(OPL3Engine *engine, uint8_t ch, uint8_t program);
void opl_pitch_bend(OPL3Engine *engine, uint8_t ch, uint16_t value);
void opl_channel_pressure(OPL3Engine *engine, uint8_t ch, uint8_t pressure);
void opl_key_pressure(OPL3Engine *engine, uint8_t ch, uint8_t note, uint8_t pressure);
void opl_reset(OPL3Engine *engine, uint8_t bend_semitones);
void opl_all_notes_off(OPL3Engine *engine);
void opl_panic(OPL3Engine *engine);
/* Writes silence when engine is NULL, failed, or the call panics. */
void opl_render(OPL3Engine *engine, float *left, float *right, size_t frames);

#ifdef __cplusplus
}
#endif

#endif
