#include "tune.h"
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char** argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: host <song.tune>\n");
        return 2;
    }
    FILE* f = fopen(argv[1], "rb");
    if (!f) return 3;
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char* data = (unsigned char*)malloc((size_t)size);
    if (!data || fread(data, 1, (size_t)size, f) != (size_t)size) return 4;
    fclose(f);

    Tune* tune = tune_create(48000);
    if (!tune) return 5;
    if (tune_load_music(tune, data, (size_t)size) != 0) {
        fprintf(stderr, "load: %s\n", tune_last_error(tune));
        return 6;
    }
    tune_set_intensity(tune, 0.7f);
    float block[512];
    float peak = 0;
    double sum = 0;
    for (int i = 0; i < 100; i++) {
        tune_render(tune, block, 256);
        for (int j = 0; j < 512; j++) {
            float a = block[j] < 0 ? -block[j] : block[j];
            if (a > peak) peak = a;
            sum += (double)block[j] * block[j];
        }
    }
    printf("peak %.4f rms %.4f voices %u\n", peak,
           (float)__builtin_sqrt(sum / (100.0 * 512.0)),
           tune_active_voices(tune));

    float add[512];
    for (int i = 0; i < 512; i++) add[i] = 0.0f;
    tune_render_add(tune, add, 256);
    float add_peak = 0;
    for (int i = 0; i < 512; i++) {
        float a = add[i] < 0 ? -add[i] : add[i];
        if (a > add_peak) add_peak = a;
    }
    printf("add peak %.4f\n", add_peak);
    tune_destroy(tune);
    free(data);
    return 0;
}
