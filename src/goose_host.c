#define SOKOL_IMPL
#include "sokol_audio.h"

#include "goose_host.h"
#include "tune.h"

#include <float.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
static SRWLOCK g_lock = SRWLOCK_INIT;
static void lock_state(void) { AcquireSRWLockExclusive(&g_lock); }
static void unlock_state(void) { ReleaseSRWLockExclusive(&g_lock); }
#else
#include <pthread.h>
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static void lock_state(void) { pthread_mutex_lock(&g_lock); }
static void unlock_state(void) { pthread_mutex_unlock(&g_lock); }
#endif

#define DEVICE_RATE 48000
#define MAX_FILE_BYTES (256u * 1024u * 1024u)
#define MAX_BANK_BYTES (512u * 1024u * 1024u)
#define HEADER_BYTES 128u
#define SOURCE_FRAMES 65536

static Tune* g_tune = NULL;
static unsigned char* g_blob = NULL;
static size_t g_blob_size = 0;
static unsigned char* g_bank = NULL;
static size_t g_bank_size = 0;
static uint32_t g_file_rate = 0;
static uint32_t g_loop_frames = 0;
static uint32_t g_tail_frames = 0;
static uint32_t g_flags = 0;
static float g_duration = 0.0f;
static int g_device_rate = DEVICE_RATE;
static double g_step = 1.0;
static int g_source_count = 0;
static double g_source_pos = 0.0;
static float g_source[SOURCE_FRAMES * 2];
static int g_audio_up = 0;

static atomic_int g_loaded = 0;
static atomic_int g_playing = 0;
static atomic_int g_paused = 0;
static atomic_uint g_volume_bits = 0;
static atomic_uint g_peak_bits = 0;
static atomic_uint g_rms_bits = 0;

static float g_intensity = 0.7f;
static float g_lowpass = 20000.0f;
static float g_highpass = 0.0f;
static char g_error[256] = "";

static uint16_t read_u16(const unsigned char* p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t read_u32(const unsigned char* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint32_t float_bits(float x) {
    uint32_t bits;
    memcpy(&bits, &x, sizeof(bits));
    return bits;
}

static float bits_float(uint32_t bits) {
    float x;
    memcpy(&x, &bits, sizeof(x));
    return x;
}

static bool finite_value(float x) {
    return x == x && x >= -FLT_MAX && x <= FLT_MAX;
}

static void set_error(const char* text) {
    snprintf(g_error, sizeof(g_error), "%s", text ? text : "");
}

static void reset_source(void) {
    g_source_count = 0;
    g_source_pos = 0.0;
}

static void reset_meters(void) {
    atomic_store_explicit(&g_peak_bits, 0, memory_order_relaxed);
    atomic_store_explicit(&g_rms_bits, 0, memory_order_relaxed);
}

struct FileInfo {
    uint32_t rate;
    uint32_t loop_frames;
    uint32_t tail_frames;
    uint32_t flags;
    float duration;
    double step;
};

static bool parse_file(const unsigned char* data, size_t size, struct FileInfo* info) {
    if (size < HEADER_BYTES || memcmp(data, "TUNE", 4) != 0 ||
        read_u16(data + 4) != 6) {
        set_error("not a tune v5 file");
        return false;
    }
    info->rate = read_u32(data + 8);
    info->loop_frames = read_u32(data + 12);
    info->tail_frames = read_u32(data + 16);
    info->flags = read_u16(data + 22);
    if (info->rate < 8000 || info->rate > 192000) {
        set_error("file sample rate is outside 8-192 kHz");
        return false;
    }
    if (info->loop_frames == 0) {
        set_error("file has no loop frames");
        return false;
    }
    info->duration =
        (float)((double)info->loop_frames +
                ((info->flags & 1) ? 0.0 : (double)info->tail_frames)) /
        (double)info->rate;
    info->step = (double)info->rate / (double)g_device_rate;
    return true;
}

static void restore_file_state(uint32_t rate, uint32_t loop, uint32_t tail,
                               uint32_t flags, float duration, double step) {
    g_file_rate = rate;
    g_loop_frames = loop;
    g_tail_frames = tail;
    g_flags = flags;
    g_duration = duration;
    g_step = step;
}

static bool apply_bank(Tune* tune) {
    if (!g_bank || g_bank_size == 0) return true;
    if (tune_set_bank(tune, g_bank, g_bank_size) != 0) {
        set_error(tune_last_error(tune));
        return false;
    }
    return true;
}

static bool build_engine_locked(void) {
    Tune* tune;
    if (!g_blob || g_blob_size == 0 || g_file_rate == 0) {
        set_error("no song loaded");
        return false;
    }
    tune = tune_create((int32_t)g_file_rate);
    if (!tune) {
        set_error("cannot create the tune engine");
        return false;
    }
    if (!apply_bank(tune)) {
        tune_destroy(tune);
        return false;
    }
    if (tune_load_music(tune, g_blob, g_blob_size) != 0) {
        set_error(tune_last_error(tune));
        tune_destroy(tune);
        return false;
    }
    tune_set_intensity(tune, g_intensity);
    tune_set_filter(tune, g_lowpass, g_highpass);
    tune_destroy(g_tune);
    g_tune = tune;
    reset_source();
    reset_meters();
    return true;
}

static void render_resampled(float* out, int frames) {
    int need = (int)ceil(g_source_pos + (double)frames * g_step) + 2;
    int i;
    int drop;
    if (need > SOURCE_FRAMES) {
        memset(out, 0, (size_t)frames * 2 * sizeof(float));
        return;
    }
    while (g_source_count < need) {
        int n = need - g_source_count;
        if (n > 512) n = 512;
        tune_render(g_tune, g_source + (size_t)g_source_count * 2, (uint32_t)n);
        g_source_count += n;
    }
    for (i = 0; i < frames; i++) {
        int j = (int)g_source_pos;
        float frac = (float)(g_source_pos - (double)j);
        if (j + 1 >= g_source_count) {
            out[i * 2] = 0.0f;
            out[i * 2 + 1] = 0.0f;
        } else {
            out[i * 2] = g_source[j * 2] * (1.0f - frac) +
                         g_source[(j + 1) * 2] * frac;
            out[i * 2 + 1] = g_source[j * 2 + 1] * (1.0f - frac) +
                             g_source[(j + 1) * 2 + 1] * frac;
        }
        g_source_pos += g_step;
    }
    drop = (int)g_source_pos;
    if (drop > g_source_count - 2) drop = g_source_count - 2;
    if (drop > 0) {
        memmove(g_source, g_source + (size_t)drop * 2,
                (size_t)(g_source_count - drop) * 2 * sizeof(float));
        g_source_count -= drop;
        g_source_pos -= (double)drop;
    }
}

static void render_block(float* out, int frames) {
    float volume;
    float peak = 0.0f;
    double sumsq = 0.0;
    int i;

    if (!atomic_load_explicit(&g_loaded, memory_order_acquire) || !g_tune ||
        !atomic_load_explicit(&g_playing, memory_order_acquire) ||
        atomic_load_explicit(&g_paused, memory_order_acquire)) {
        memset(out, 0, (size_t)frames * 2 * sizeof(float));
        reset_meters();
        return;
    }

    if (g_step == 1.0) {
        tune_render(g_tune, out, (uint32_t)frames);
    } else {
        render_resampled(out, frames);
    }

    volume = bits_float(atomic_load_explicit(&g_volume_bits, memory_order_relaxed));
    for (i = 0; i < frames * 2; i++) {
        float s = out[i] * volume;
        float a = fabsf(s);
        out[i] = s;
        if (a > peak) peak = a;
        sumsq += (double)s * (double)s;
    }
    atomic_store_explicit(&g_peak_bits, float_bits(peak), memory_order_relaxed);
    atomic_store_explicit(&g_rms_bits,
                          float_bits((float)sqrt(sumsq / (double)(frames * 2))),
                          memory_order_relaxed);

    if (tune_is_finished(g_tune)) {
        atomic_store_explicit(&g_playing, 0, memory_order_release);
    }
}

static void audio_callback(float* buffer, int num_frames, int num_channels) {
    if (num_channels != 2) {
        memset(buffer, 0, (size_t)num_frames * (size_t)num_channels * sizeof(float));
        return;
    }
    lock_state();
    render_block(buffer, num_frames);
    unlock_state();
}

static void audio_log(const char* tag, uint32_t level, uint32_t item,
                      const char* message, uint32_t line,
                      const char* file, void* user_data) {
    (void)item;
    (void)line;
    (void)file;
    (void)user_data;
    if (level <= 2) {
        fprintf(stderr, "%s: %s\n", tag, message ? message : "audio backend error");
    }
}

bool tune_goose_host_init(void) {
    saudio_desc desc;
    if (g_audio_up) return true;
    atomic_store_explicit(&g_volume_bits, float_bits(1.0f), memory_order_relaxed);
    memset(&desc, 0, sizeof(desc));
    desc.sample_rate = DEVICE_RATE;
    desc.num_channels = 2;
    desc.buffer_frames = 2048;
    desc.packet_frames = 128;
    desc.num_packets = 32;
    desc.stream_cb = audio_callback;
    desc.logger.func = audio_log;
    saudio_setup(&desc);
    if (!saudio_isvalid()) {
        set_error("cannot open the audio device");
        saudio_shutdown();
        return false;
    }
    if (saudio_channels() != 2) {
        set_error("the audio device is not stereo");
        saudio_shutdown();
        return false;
    }
    g_device_rate = saudio_sample_rate();
    if (g_device_rate <= 0) {
        set_error("the audio device has an invalid sample rate");
        saudio_shutdown();
        return false;
    }
    g_audio_up = 1;
    set_error("");
    return true;
}

void tune_goose_host_shutdown(void) {
    if (g_audio_up) {
        saudio_shutdown();
        g_audio_up = 0;
    }
    lock_state();
    tune_destroy(g_tune);
    g_tune = NULL;
    free(g_blob);
    g_blob = NULL;
    g_blob_size = 0;
    free(g_bank);
    g_bank = NULL;
    g_bank_size = 0;
    restore_file_state(0, 0, 0, 0, 0.0f, 1.0);
    reset_source();
    reset_meters();
    atomic_store_explicit(&g_loaded, 0, memory_order_release);
    atomic_store_explicit(&g_playing, 0, memory_order_release);
    atomic_store_explicit(&g_paused, 0, memory_order_release);
    unlock_state();
}

bool tune_goose_host_load(goose_u8_slice blob) {
    unsigned char* copy;
    Tune* tune;
    struct FileInfo info;
    if (!g_audio_up) {
        set_error("audio is not open");
        return false;
    }
    if (!blob.data || blob.len <= 0 || (unsigned long)blob.len > MAX_FILE_BYTES) {
        set_error("cannot read the song bytes");
        return false;
    }
    if (!parse_file(blob.data, (size_t)blob.len, &info)) return false;
    copy = (unsigned char*)malloc((size_t)blob.len);
    if (!copy) {
        set_error("out of memory for the song");
        return false;
    }
    memcpy(copy, blob.data, (size_t)blob.len);
    tune = tune_create((int32_t)info.rate);
    if (!tune) {
        set_error("cannot create the tune engine");
        free(copy);
        return false;
    }
    if (!apply_bank(tune)) {
        tune_destroy(tune);
        free(copy);
        return false;
    }
    if (tune_load_music(tune, copy, (size_t)blob.len) != 0) {
        set_error(tune_last_error(tune));
        tune_destroy(tune);
        free(copy);
        return false;
    }
    lock_state();
    tune_set_intensity(tune, g_intensity);
    tune_set_filter(tune, g_lowpass, g_highpass);
    tune_destroy(g_tune);
    free(g_blob);
    g_blob = copy;
    g_blob_size = (size_t)blob.len;
    g_file_rate = info.rate;
    g_loop_frames = info.loop_frames;
    g_tail_frames = info.tail_frames;
    g_flags = info.flags;
    g_duration = info.duration;
    g_step = info.step;
    g_tune = tune;
    reset_source();
    reset_meters();
    atomic_store_explicit(&g_playing, 0, memory_order_release);
    atomic_store_explicit(&g_paused, 0, memory_order_release);
    atomic_store_explicit(&g_loaded, 1, memory_order_release);
    unlock_state();
    set_error("");
    return true;
}

/* Copies a .tunebank file for the songs loaded after this. The live engine is
 * left alone: a song already playing keeps the bytes it was loaded with, and
 * the next load or restart applies this bank before it. */
bool tune_goose_host_set_bank(goose_u8_slice blob) {
    unsigned char* copy;
    if (!blob.data || blob.len <= 0 || (unsigned long)blob.len > MAX_BANK_BYTES) {
        set_error("cannot read the sample bank bytes");
        return false;
    }
    copy = (unsigned char*)malloc((size_t)blob.len);
    if (!copy) {
        set_error("out of memory for the sample bank");
        return false;
    }
    memcpy(copy, blob.data, (size_t)blob.len);
    lock_state();
    free(g_bank);
    g_bank = copy;
    g_bank_size = (size_t)blob.len;
    unlock_state();
    return true;
}

void tune_goose_host_clear_bank(void) {
    lock_state();
    free(g_bank);
    g_bank = NULL;
    g_bank_size = 0;
    unlock_state();
}

bool tune_goose_host_restart(bool play) {
    bool ok;
    lock_state();
    if (!atomic_load_explicit(&g_loaded, memory_order_acquire)) {
        unlock_state();
        return false;
    }
    ok = build_engine_locked();
    if (ok) {
        atomic_store_explicit(&g_paused, 0, memory_order_release);
        atomic_store_explicit(&g_playing, play ? 1 : 0, memory_order_release);
    }
    unlock_state();
    if (ok) set_error("");
    return ok;
}

void tune_goose_host_play(void) {
    lock_state();
    if (!atomic_load_explicit(&g_loaded, memory_order_acquire) || !g_tune) {
        unlock_state();
        return;
    }
    if (tune_is_finished(g_tune)) {
        if (!build_engine_locked()) {
            unlock_state();
            return;
        }
    }
    atomic_store_explicit(&g_paused, 0, memory_order_release);
    atomic_store_explicit(&g_playing, 1, memory_order_release);
    unlock_state();
}

void tune_goose_host_pause(void) {
    lock_state();
    if (atomic_load_explicit(&g_playing, memory_order_acquire)) {
        atomic_store_explicit(&g_paused, 1, memory_order_release);
    }
    unlock_state();
}

void tune_goose_host_stop(void) {
    tune_goose_host_restart(false);
}

void tune_goose_host_set_intensity(float value) {
    if (!finite_value(value)) return;
    if (value < 0.0f) value = 0.0f;
    if (value > 1.0f) value = 1.0f;
    lock_state();
    g_intensity = value;
    if (g_tune) tune_set_intensity(g_tune, value);
    unlock_state();
}

void tune_goose_host_set_filter(float lowpass_hz, float highpass_hz) {
    if (!finite_value(lowpass_hz) || !finite_value(highpass_hz)) return;
    lock_state();
    g_lowpass = lowpass_hz;
    g_highpass = highpass_hz;
    if (g_tune) tune_set_filter(g_tune, lowpass_hz, highpass_hz);
    unlock_state();
}

void tune_goose_host_set_volume(float value) {
    if (!finite_value(value)) return;
    if (value < 0.0f) value = 0.0f;
    if (value > 2.0f) value = 2.0f;
    lock_state();
    atomic_store_explicit(&g_volume_bits, float_bits(value), memory_order_relaxed);
    unlock_state();
}

bool tune_goose_host_loaded(void) {
    bool loaded;
    lock_state();
    loaded = atomic_load_explicit(&g_loaded, memory_order_acquire) != 0;
    unlock_state();
    return loaded;
}

bool tune_goose_host_playing(void) {
    bool playing;
    lock_state();
    playing = atomic_load_explicit(&g_playing, memory_order_acquire) != 0 &&
              atomic_load_explicit(&g_paused, memory_order_acquire) == 0;
    unlock_state();
    return playing;
}

bool tune_goose_host_paused(void) {
    bool paused;
    lock_state();
    paused = atomic_load_explicit(&g_paused, memory_order_acquire) != 0;
    unlock_state();
    return paused;
}

bool tune_goose_host_finished(void) {
    bool finished = false;
    lock_state();
    if (g_tune) finished = tune_is_finished(g_tune) != 0;
    unlock_state();
    return finished;
}

bool tune_goose_host_looping(void) {
    bool looping;
    lock_state();
    looping = (g_flags & 1) != 0;
    unlock_state();
    return looping;
}

int64_t tune_goose_host_file_rate(void) {
    int64_t rate;
    lock_state();
    rate = (int64_t)g_file_rate;
    unlock_state();
    return rate;
}

int64_t tune_goose_host_device_rate(void) {
    int64_t rate;
    lock_state();
    rate = (int64_t)g_device_rate;
    unlock_state();
    return rate;
}

int64_t tune_goose_host_active_voices(void) {
    int64_t voices = 0;
    lock_state();
    if (g_tune) voices = (int64_t)tune_active_voices(g_tune);
    unlock_state();
    return voices;
}

float tune_goose_host_duration(void) {
    float duration;
    lock_state();
    duration = g_duration;
    unlock_state();
    return duration;
}

float tune_goose_host_peak(void) {
    float peak;
    lock_state();
    peak = bits_float(atomic_load_explicit(&g_peak_bits, memory_order_relaxed));
    unlock_state();
    return peak;
}

float tune_goose_host_rms(void) {
    float rms;
    lock_state();
    rms = bits_float(atomic_load_explicit(&g_rms_bits, memory_order_relaxed));
    unlock_state();
    return rms;
}

int64_t tune_goose_host_error_copy(goose_u8_slice out) {
    size_t n = strlen(g_error);
    if (out.data && out.len > 0) {
        size_t copy = n < (size_t)out.len ? n : (size_t)out.len;
        memcpy(out.data, g_error, copy);
    }
    return (int64_t)n;
}
