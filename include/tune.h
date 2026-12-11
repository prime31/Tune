#ifndef TUNE_H
#define TUNE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct Tune Tune;
typedef struct TuneBank TuneBank;

/* Main thread. Allocates the engine. Returns NULL on failure. */
Tune* tune_create(int32_t sample_rate);
void tune_destroy(Tune* tune);

/* Main thread. Loads a .tune blob. The blob must stay valid until unload or
 * destroy; this first slice does not copy it. Returns 0 on success, -1 on
 * failure. Read tune_last_error after a failure. */
int32_t tune_load_music(Tune* tune, const void* data, size_t size);

/* Main thread. Loads a shared sample bank, the bytes of a .tunebank file.
 * The samples are decoded now, into memory the bank owns, so the bytes may be
 * freed when this returns. Returns NULL on failure; if error is not NULL it
 * then points at a fixed message. */
TuneBank* tune_bank_create(const void* data, size_t size, const char** error);
void tune_bank_destroy(TuneBank* bank);

/* Main thread. Sets the bank a Tune reads from, or clears it with NULL. Songs
 * packed with --bank carry no PCM and read it from here, so many songs and
 * many Tunes can share one copy of the samples. The bank must be the one the
 * songs were packed against, and must outlive every Tune it is set on.
 * Setting or clearing it unloads the loaded song. Kept across
 * tune_load_music and tune_reset. */
void tune_set_bank(Tune* tune, const TuneBank* bank);

/* Main thread. Rebuilds the scheduler, voices and effects from the loaded
 * blob. The blob must still be alive. 0 on success, -1 on failure. */
int32_t tune_reset(Tune* tune);

/* Any thread. The target is atomic and the audible change smooths over about
 * 20 ms in tune_render. */
void tune_set_intensity(Tune* tune, float intensity);

/* Any thread. Master one-pole low-pass and high-pass after the compressor.
 * The targets are atomic and smooth over about 20 ms in tune_render.
 * lowpass_hz at 20 kHz or above is open (as is 40% of the file rate);
 * highpass_hz 0 is open. Values are clamped to 0..sample_rate/2. */
void tune_set_filter(Tune* tune, float lowpass_hz, float highpass_hz);

/* Audio thread. Interleaved stereo f32, no allocation and no locks. */
void tune_render(Tune* tune, float* stereo, uint32_t frames);
void tune_render_add(Tune* tune, float* stereo, uint32_t frames);

uint32_t tune_active_voices(const Tune* tune);
/* Immutable song metadata. 0 when no song is loaded. */
int32_t tune_sample_rate(const Tune* tune);
uint32_t tune_loop_frames(const Tune* tune);
uint32_t tune_tail_frames(const Tune* tune);
int32_t tune_is_looping(const Tune* tune);
/* Any thread. True after a one-shot song and its tail have played out. A
 * looping song never reports finished. */
int32_t tune_is_finished(const Tune* tune);
const char* tune_last_error(const Tune* tune);

#ifdef __cplusplus
}
#endif

#endif
