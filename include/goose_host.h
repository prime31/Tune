#ifndef GOOSE_HOST_H
#define GOOSE_HOST_H

#include "goose_tune.h"

bool tune_goose_host_init(void);
void tune_goose_host_shutdown(void);

bool tune_goose_host_load(goose_u8_slice blob);

/* Copies a .tunebank file and uses it for every song loaded after this. Songs
 * packed with --bank carry only references; they fail without their bank. */
bool tune_goose_host_set_bank(goose_u8_slice blob);
void tune_goose_host_clear_bank(void);
bool tune_goose_host_restart(bool play);
void tune_goose_host_play(void);
void tune_goose_host_pause(void);
void tune_goose_host_stop(void);

void tune_goose_host_set_intensity(float value);
void tune_goose_host_set_filter(float lowpass_hz, float highpass_hz);
void tune_goose_host_set_volume(float value);

bool tune_goose_host_loaded(void);
bool tune_goose_host_playing(void);
bool tune_goose_host_paused(void);
bool tune_goose_host_finished(void);
bool tune_goose_host_looping(void);

int64_t tune_goose_host_file_rate(void);
int64_t tune_goose_host_device_rate(void);
int64_t tune_goose_host_active_voices(void);
float tune_goose_host_duration(void);
float tune_goose_host_peak(void);
float tune_goose_host_rms(void);
int64_t tune_goose_host_error_copy(goose_u8_slice out);

#endif
