#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct RMPMU RMPMU;
RMPMU *rmp_mu_open(const char *dir, int usb);
int rmp_mu_sequence(RMPMU *, const uint8_t *, long size);
void rmp_mu_close(RMPMU *);
int rmp_mu_add(RMPMU *, double, uint8_t, const uint8_t *, long);
void rmp_mu_start(RMPMU *, double rate);
void rmp_mu_sync(RMPMU *, double seconds, double speed, uint64_t mute, int transpose);
float rmp_mu_peak(const RMPMU *, int part);
void rmp_mu_read(RMPMU *, float *, float *, int, double);
#ifdef __cplusplus
}
#endif
