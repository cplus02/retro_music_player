#ifndef SHARED_MIXER_H
#define SHARED_MIXER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SM_API_VERSION 1u
#define SM_SETTINGS_VERSION 2u
/* 0x00MMmmpp. Compare with sm_library_version() to detect a stale binary. */
#define SM_LIBRARY_VERSION 0x010400u

typedef struct sm_mixer sm_mixer;
typedef int32_t sm_status;
enum {
    SM_OK = 0,
    SM_ERR_VERSION = 1,
    SM_ERR_ARGUMENT = 2,
    SM_ERR_MEMORY = 3,
    SM_ERR_STATE = 4,
    SM_ERR_FAULT = 5
};

/* Complete target snapshot. Ranges and band order: docs/API.md. */
typedef struct sm_settings {
    uint32_t version;
    float eq_db[10];
    float reverb_mix;
    float width;
    float master_gain;
    uint32_t crossfeed;
    /* v2 */
    float output_ceiling_db;  /* -6.0 .. 0.0 dBFS; 0.0 (default) equals pre-v2 behaviour */
} sm_settings;

#define SM_SETTINGS_DEFAULT { SM_SETTINGS_VERSION, { 0.0f }, 0.0f, 1.0f, 1.0f, 0u, 0.0f }

#define SM_REVERB_VERSION 1u
/* Reverb space. Fill it from a preset, or choose any values for a custom space. */
typedef struct sm_reverb_space {
    uint32_t version;
    float room_ms; /* size, 10..200 */
    float decay_s; /* nominal 60 dB decay, 0.3..4 */
} sm_reverb_space;
#define SM_REVERB_SPACE_DEFAULT { SM_REVERB_VERSION, 80.0f, 3.0f } /* large hall */

enum {
    SM_REVERB_SMALL_ROOM = 0,
    SM_REVERB_CHAMBER_HALL = 1,
    SM_REVERB_MEDIUM_HALL = 2,
    SM_REVERB_LARGE_HALL = 3
};
/* Pure lookup, any thread. suggested_mix is for sm_settings.reverb_mix. */
sm_status sm_reverb_preset(uint32_t preset, sm_reverb_space *space, float *suggested_mix);

/* SM_LIBRARY_VERSION of the built library. Callable from any thread. */
uint32_t sm_library_version(void);

/* Non-realtime. Full bypass is immutable; it provides NO protection. */
sm_status sm_create(uint32_t api_version, uint32_t sample_rate_hz,
                    uint32_t max_frames, uint32_t full_bypass,
                    const sm_settings *initial, sm_mixer **out);
void sm_destroy(sm_mixer *mixer);

/* Offline only: complete interleaved stereo track. Silence returns -INFINITY. */
sm_status sm_measure_lufs(uint32_t sample_rate_hz, const float *lr, uint32_t frames,
                          float *lufs);

/* Offline only: the same measurement in pieces. Destroy at any time to cancel. */
typedef struct sm_meter sm_meter;
sm_status sm_meter_create(uint32_t sample_rate_hz, sm_meter **out);
void sm_meter_destroy(sm_meter *meter);
sm_status sm_meter_add(sm_meter *meter, const float *lr, uint32_t frames);
/* Everything added so far. Silence returns -INFINITY for both. */
sm_status sm_meter_read(const sm_meter *meter, float *lufs, float *true_peak_dbtp);

/* Realtime, serialized per instance. Tail excludes delay. */
uint32_t sm_delay_frames(const sm_mixer *mixer);
uint32_t sm_max_tail_frames(const sm_mixer *mixer);
sm_status sm_set_settings(sm_mixer *mixer, const sm_settings *target);
/* Like sm_set_settings, but also accepted while draining. */
sm_status sm_update_settings(sm_mixer *mixer, const sm_settings *target);
/* Also accepted while draining. The mix stays in sm_settings.reverb_mix. */
sm_status sm_set_reverb_space(sm_mixer *mixer, const sm_reverb_space *target);
/* Target -36..-10 LUFS. Pass -INFINITY as measured_lufs to disable. */
sm_status sm_set_track_loudness(sm_mixer *mixer, float measured_lufs, float target_lufs);
sm_status sm_reset(sm_mixer *mixer);

/* In-place stereo Float32; counts are frames, not samples. */
sm_status sm_process_planar(sm_mixer *mixer, float *left, float *right,
                            uint32_t frames);
sm_status sm_process_interleaved(sm_mixer *mixer, float *lr, uint32_t frames);

/* Output only. done is 0 or 1; written excludes zero padding. */
sm_status sm_drain_planar(sm_mixer *mixer, float *left, float *right,
                          uint32_t capacity, uint32_t *written, uint32_t *done);
sm_status sm_drain_interleaved(sm_mixer *mixer, float *lr, uint32_t capacity,
                               uint32_t *written, uint32_t *done);

#ifdef __cplusplus
}
#endif
#endif
