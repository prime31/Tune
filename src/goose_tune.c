#include "goose_tune.h"
#include "tune.h"

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* A Goose handle owns the engine, the copied blob and the copied sample
 * bank. The engine itself stays zero-copy and is unchanged by this wrapper. */
typedef struct GooseTune {
    Tune* tune;
    unsigned char* blob;
    unsigned char* bank;
    size_t bank_len;
} GooseTune;

static GooseTune* as_goose(uint64_t handle) {
    return (GooseTune*)(uintptr_t)handle;
}

static Tune* as_tune(uint64_t handle) {
    GooseTune* goose = as_goose(handle);
    return goose ? goose->tune : NULL;
}

static bool valid_blob(goose_u8_slice blob) {
    return blob.data && blob.len > 0 && (uint64_t)blob.len <= SIZE_MAX;
}

uint64_t tune_goose_create(int64_t sample_rate) {
    GooseTune* goose;
    if (sample_rate < 8000 || sample_rate > 192000) return 0;
    goose = (GooseTune*)calloc(1, sizeof(*goose));
    if (!goose) return 0;
    goose->tune = tune_create((int32_t)sample_rate);
    if (!goose->tune) {
        free(goose);
        return 0;
    }
    return (uint64_t)(uintptr_t)goose;
}

void tune_goose_destroy(uint64_t handle) {
    GooseTune* goose = as_goose(handle);
    if (!goose) return;
    tune_destroy(goose->tune);
    free(goose->blob);
    free(goose->bank);
    free(goose);
}

/* Copies the bank and keeps it for every later load of this handle. Songs
 * packed with --bank read their PCM from here. */
bool tune_goose_set_bank(uint64_t handle, goose_u8_slice blob) {
    GooseTune* goose = as_goose(handle);
    unsigned char* copy;
    if (!goose || !goose->tune || !valid_blob(blob)) return false;
    copy = (unsigned char*)malloc((size_t)blob.len);
    if (!copy) return false;
    memcpy(copy, blob.data, (size_t)blob.len);
    if (tune_set_bank(goose->tune, copy, (size_t)blob.len) != 0) {
        free(copy);
        return false;
    }
    free(goose->bank);
    goose->bank = copy;
    goose->bank_len = (size_t)blob.len;
    return true;
}

void tune_goose_clear_bank(uint64_t handle) {
    GooseTune* goose = as_goose(handle);
    if (!goose || !goose->tune) return;
    tune_clear_bank(goose->tune);
    free(goose->bank);
    goose->bank = NULL;
    goose->bank_len = 0;
}

bool tune_goose_load(uint64_t handle, goose_u8_slice blob) {
    GooseTune* goose = as_goose(handle);
    if (!goose || !goose->tune || !valid_blob(blob)) return false;
    if (tune_load_music(goose->tune, blob.data, (size_t)blob.len) != 0) return false;
    free(goose->blob);
    goose->blob = NULL;
    return true;
}

bool tune_goose_load_copy(uint64_t handle, goose_u8_slice blob) {
    GooseTune* goose = as_goose(handle);
    unsigned char* copy;
    if (!goose || !goose->tune || !valid_blob(blob)) return false;
    copy = (unsigned char*)malloc((size_t)blob.len);
    if (!copy) return false;
    memcpy(copy, blob.data, (size_t)blob.len);
    if (tune_load_music(goose->tune, copy, (size_t)blob.len) != 0) {
        free(copy);
        return false;
    }
    free(goose->blob);
    goose->blob = copy;
    return true;
}

bool tune_goose_reset(uint64_t handle) {
    Tune* tune = as_tune(handle);
    return tune && tune_reset(tune) == 0;
}

void tune_goose_set_intensity(uint64_t handle, float value) {
    tune_set_intensity(as_tune(handle), value);
}

void tune_goose_set_filter(uint64_t handle, float lowpass_hz, float highpass_hz) {
    tune_set_filter(as_tune(handle), lowpass_hz, highpass_hz);
}

bool tune_goose_render(uint64_t handle, goose_f32_slice out) {
    Tune* tune = as_tune(handle);
    if (!tune || !out.data || out.len < 2) return false;
    tune_render(tune, out.data, (uint32_t)(out.len / 2));
    return true;
}

bool tune_goose_render_add(uint64_t handle, goose_f32_slice out) {
    Tune* tune = as_tune(handle);
    if (!tune || !out.data || out.len < 2) return false;
    tune_render_add(tune, out.data, (uint32_t)(out.len / 2));
    return true;
}

int64_t tune_goose_active_voices(uint64_t handle) {
    return (int64_t)tune_active_voices(as_tune(handle));
}

bool tune_goose_is_finished(uint64_t handle) {
    Tune* tune = as_tune(handle);
    return tune && tune_is_finished(tune) != 0;
}

int64_t tune_goose_sample_rate(uint64_t handle) {
    return (int64_t)tune_sample_rate(as_tune(handle));
}

int64_t tune_goose_loop_frames(uint64_t handle) {
    return (int64_t)tune_loop_frames(as_tune(handle));
}

int64_t tune_goose_tail_frames(uint64_t handle) {
    return (int64_t)tune_tail_frames(as_tune(handle));
}

bool tune_goose_is_looping(uint64_t handle) {
    return tune_is_looping(as_tune(handle)) != 0;
}

int64_t tune_goose_error_copy(uint64_t handle, goose_u8_slice out) {
    const char* error = tune_last_error(as_tune(handle));
    size_t n = error ? strlen(error) : 0;
    if (out.data && out.len > 0 && n > 0) {
        size_t copy = n < (size_t)out.len ? n : (size_t)out.len;
        memcpy(out.data, error, copy);
    }
    return (int64_t)n;
}
