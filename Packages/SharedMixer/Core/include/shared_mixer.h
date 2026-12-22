#ifndef SHARED_MIXER_H
#define SHARED_MIXER_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SM_API_VERSION 1u
#define SM_SETTINGS_VERSION 1u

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
} sm_settings;

#define SM_SETTINGS_DEFAULT { SM_SETTINGS_VERSION, { 0.0f }, 0.0f, 1.0f, 1.0f, 0u }

/* Non-realtime. Full bypass is immutable; it provides NO protection. */
sm_status sm_create(uint32_t api_version, uint32_t sample_rate_hz,
                    uint32_t max_frames, uint32_t full_bypass,
                    const sm_settings *initial, sm_mixer **out);
void sm_destroy(sm_mixer *mixer);

/* Realtime, serialized per instance. Tail excludes delay. */
uint32_t sm_delay_frames(const sm_mixer *mixer);
uint32_t sm_max_tail_frames(const sm_mixer *mixer);
sm_status sm_set_settings(sm_mixer *mixer, const sm_settings *target);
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
