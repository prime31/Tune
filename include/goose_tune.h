#ifndef GOOSE_TUNE_H
#define GOOSE_TUNE_H

#include <stdbool.h>
#include <stdint.h>

/* The C ABI of the Goose package. Goose passes a slice as a data pointer and
 * a length; these are the same layout as its generated sl_u8 and sl_f32. */
typedef struct { uint8_t *data; int64_t len; } goose_u8_slice;
typedef struct { float *data; int64_t len; } goose_f32_slice;

uint64_t tune_goose_create(int64_t sample_rate);
void tune_goose_destroy(uint64_t handle);

/* Zero-copy: the caller must keep the blob alive until the next load or
 * destroy. tune_goose_load_copy is the safe default for Goose callers. */
bool tune_goose_load(uint64_t handle, goose_u8_slice blob);
/* Copies the blob. The caller may free or reuse it after this returns. */
bool tune_goose_load_copy(uint64_t handle, goose_u8_slice blob);
bool tune_goose_reset(uint64_t handle);

/* Copies a .tunebank file and keeps it for every later load of this handle.
 * Call it before loading songs that were packed with --bank. */
bool tune_goose_set_bank(uint64_t handle, goose_u8_slice blob);
void tune_goose_clear_bank(uint64_t handle);

void tune_goose_set_intensity(uint64_t handle, float value);
void tune_goose_set_filter(uint64_t handle, float lowpass_hz, float highpass_hz);

bool tune_goose_render(uint64_t handle, goose_f32_slice out);
bool tune_goose_render_add(uint64_t handle, goose_f32_slice out);

int64_t tune_goose_active_voices(uint64_t handle);
bool tune_goose_is_finished(uint64_t handle);

int64_t tune_goose_sample_rate(uint64_t handle);
int64_t tune_goose_loop_frames(uint64_t handle);
int64_t tune_goose_tail_frames(uint64_t handle);
bool tune_goose_is_looping(uint64_t handle);

/* Copies the last error without a terminator and returns its full length. */
int64_t tune_goose_error_copy(uint64_t handle, goose_u8_slice out);

#endif
