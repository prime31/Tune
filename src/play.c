#define _POSIX_C_SOURCE 200809L
#define SOKOL_IMPL
#include "sokol_audio.h"

#include "tune.h"

#include <math.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <windows.h>
static void sleep_ms(int ms) { Sleep((DWORD)ms); }
#else
#include <time.h>
static void sleep_ms(int ms) {
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    nanosleep(&ts, NULL);
}
#endif

#define MAX_PUSH_FRAMES 2048
#define RESAMPLE_FRAMES 65536
#define MAX_FILE_BYTES (256u * 1024u * 1024u)
#define TUNE_HEADER_BYTES 128u

static volatile sig_atomic_t g_stop = 0;

static void on_signal(int sig) {
    (void)sig;
    g_stop = 1;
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

static uint16_t read_u16(const unsigned char* p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t read_u32(const unsigned char* p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static unsigned char* read_file(const char* path, size_t* out_size) {
    FILE* f = fopen(path, "rb");
    long size;
    unsigned char* data;
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) {
        fclose(f);
        return NULL;
    }
    size = ftell(f);
    if (size <= 0 || (unsigned long)size > MAX_FILE_BYTES) {
        fclose(f);
        return NULL;
    }
    rewind(f);
    data = (unsigned char*)malloc((size_t)size);
    if (!data) {
        fclose(f);
        return NULL;
    }
    if (fread(data, 1, (size_t)size, f) != (size_t)size) {
        free(data);
        fclose(f);
        return NULL;
    }
    fclose(f);
    *out_size = (size_t)size;
    return data;
}

static int fill_source(Tune* tune, float* source, int* count, int need) {
    if (need > RESAMPLE_FRAMES) return 0;
    while (*count < need) {
        int n = need - *count;
        tune_render(tune, source + (size_t)*count * 2, (uint32_t)n);
        *count += n;
    }
    return 1;
}

/* Linear resampling is only used when the device refuses the file rate. It
 * keeps pitch and duration correct; the common same-rate path is untouched. */
static int resample_to(Tune* tune, float* source, int* count, double* pos,
                       double step, float* out, int frames) {
    int need = (int)ceil(*pos + (double)frames * step) + 2;
    int i;
    int drop;
    if (!fill_source(tune, source, count, need)) return 0;
    for (i = 0; i < frames; i++) {
        int j = (int)*pos;
        float frac = (float)(*pos - (double)j);
        if (j + 1 >= *count) return 0;
        out[i * 2] = source[j * 2] * (1.0f - frac) + source[(j + 1) * 2] * frac;
        out[i * 2 + 1] = source[j * 2 + 1] * (1.0f - frac) +
                         source[(j + 1) * 2 + 1] * frac;
        *pos += step;
    }
    drop = (int)*pos;
    if (drop > *count - 2) drop = *count - 2;
    if (drop > 0) {
        memmove(source, source + (size_t)drop * 2,
                (size_t)(*count - drop) * 2 * sizeof(float));
        *count -= drop;
        *pos -= (double)drop;
    }
    return 1;
}

static void usage(const char* name) {
    fprintf(stderr,
            "usage: %s <song.tune> [intensity] [--bank <bank.tunebank>]\n"
            "  intensity is 0.0 to 1.0; the default is 0.7\n"
            "  --bank is needed for songs packed with --bank\n"
            "  Ctrl+C stops playback\n",
            name);
}

int main(int argc, char** argv) {
    unsigned char* data;
    unsigned char* bank_data = NULL;
    size_t bank_size = 0;
    const char* song_path = NULL;
    const char* bank_path = NULL;
    size_t size = 0;
    uint32_t file_rate;
    uint32_t loop_frames;
    uint32_t tail_frames;
    uint16_t flags;
    float intensity = 0.7f;
    Tune* tune;
    saudio_desc desc;
    int rate;
    int channels;
    double step;
    double pos = 0.0;
    float* source = NULL;
    int source_count = 0;
    float block[MAX_PUSH_FRAMES * 2];
    uint64_t pushed = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--bank") == 0) {
            if (i + 1 >= argc) {
                usage(argv[0]);
                return 2;
            }
            bank_path = argv[++i];
        } else if (!song_path) {
            song_path = argv[i];
        } else {
            char* end = NULL;
            intensity = strtof(argv[i], &end);
            if (!end || *end != '\0' || !isfinite((double)intensity) ||
                intensity < 0.0f || intensity > 1.0f) {
                fprintf(stderr, "intensity must be a number from 0.0 to 1.0\n");
                return 2;
            }
        }
    }
    if (!song_path) {
        usage(argv[0]);
        return 2;
    }

    data = read_file(song_path, &size);
    if (!data) {
        fprintf(stderr, "cannot read %s\n", song_path);
        return 3;
    }
    if (size < TUNE_HEADER_BYTES || memcmp(data, "TUNE", 4) != 0 ||
        read_u16(data + 4) != 6) {
        fprintf(stderr, "%s is not a tune v6 file\n", song_path);
        free(data);
        return 4;
    }
    if (bank_path) {
        bank_data = read_file(bank_path, &bank_size);
        if (!bank_data) {
            fprintf(stderr, "cannot read %s\n", bank_path);
            free(data);
            return 3;
        }
    }
    file_rate = read_u32(data + 8);
    loop_frames = read_u32(data + 12);
    tail_frames = read_u32(data + 16);
    flags = read_u16(data + 22);
    if (file_rate < 8000 || file_rate > 192000) {
        fprintf(stderr, "file sample rate is outside 8-192 kHz\n");
        free(data);
        return 4;
    }

    memset(&desc, 0, sizeof(desc));
    desc.sample_rate = (int)file_rate;
    desc.num_channels = 2;
    desc.buffer_frames = 2048;
    desc.packet_frames = 128;
    desc.num_packets = 32;
    desc.logger.func = audio_log;
    saudio_setup(&desc);
    if (!saudio_isvalid()) {
        fprintf(stderr, "cannot open the audio device\n");
        free(data);
        free(bank_data);
        return 5;
    }
    rate = saudio_sample_rate();
    channels = saudio_channels();
    if (channels != 2) {
        fprintf(stderr, "audio device gave %d channels; tune needs stereo\n", channels);
        saudio_shutdown();
        free(data);
        free(bank_data);
        return 5;
    }
    if (rate <= 0) {
        fprintf(stderr, "audio device returned an invalid sample rate\n");
        saudio_shutdown();
        free(data);
        free(bank_data);
        return 5;
    }
    step = (double)file_rate / (double)rate;

    tune = tune_create((int)file_rate);
    if (!tune) {
        fprintf(stderr, "cannot create the tune engine\n");
        saudio_shutdown();
        free(data);
        return 6;
    }
    if (bank_data && tune_set_bank(tune, bank_data, bank_size) != 0) {
        fprintf(stderr, "cannot load %s: %s\n", bank_path, tune_last_error(tune));
        tune_destroy(tune);
        saudio_shutdown();
        free(data);
        free(bank_data);
        return 6;
    }
    if (tune_load_music(tune, data, size) != 0) {
        fprintf(stderr, "cannot load %s: %s\n", song_path, tune_last_error(tune));
        tune_destroy(tune);
        saudio_shutdown();
        free(data);
        free(bank_data);
        return 6;
    }
    tune_set_intensity(tune, intensity);
    signal(SIGINT, on_signal);
    source = (float*)malloc((size_t)RESAMPLE_FRAMES * 2 * sizeof(float));
    if (!source) {
        fprintf(stderr, "cannot allocate the audio staging buffer\n");
        tune_destroy(tune);
        saudio_shutdown();
        free(data);
        return 6;
    }

    printf("playing %s: file %u Hz, device %d Hz%s, %s, %.2f s, intensity %.2f\n",
           song_path, file_rate, rate, step == 1.0 ? "" : " (linear resample)",
           (flags & 1) ? "loop" : "one-shot",
           (double)(loop_frames + ((flags & 1) ? 0 : tail_frames)) / (double)file_rate,
           (double)intensity);
    printf("Ctrl+C stops playback\n");

    while (!g_stop) {
        int room = saudio_expect();
        int frames;
        int accepted;
        if (room <= 0) {
            sleep_ms(2);
            continue;
        }
        frames = room < MAX_PUSH_FRAMES ? room : MAX_PUSH_FRAMES;
        if (!resample_to(tune, source, &source_count, &pos, step, block, frames)) {
            fprintf(stderr, "audio resampler ran out of staging space\n");
            break;
        }
        accepted = saudio_push(block, frames);
        if (accepted != frames) {
            fprintf(stderr, "audio queue accepted %d of %d frames\n", accepted, frames);
            break;
        }
        pushed += (uint64_t)frames;
        if (!(flags & 1) && tune_is_finished(tune) && source_count <= 3) {
            sleep_ms(300);
            break;
        }
    }

    saudio_shutdown();
    tune_destroy(tune);
    free(source);
    free(data);
    free(bank_data);
    printf("pushed %.2f s of audio\n", (double)pushed / (double)rate);
    return 0;
}
