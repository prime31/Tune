#include "tune.h"
#include <stdio.h>
#include <stdlib.h>

/* Reads a whole file. NULL when it cannot. */
static unsigned char* read_file(const char* path, size_t* size) {
    FILE* f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long length = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char* data = (unsigned char*)malloc(length > 0 ? (size_t)length : 1);
    if (data && fread(data, 1, (size_t)length, f) != (size_t)length) {
        free(data);
        data = NULL;
    }
    fclose(f);
    *size = (size_t)length;
    return data;
}

int main(int argc, char** argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: host <song.tune> [bank.tunebank]\n");
        return 2;
    }
    size_t size = 0;
    unsigned char* data = read_file(argv[1], &size);
    if (!data) return 3;

    Tune* tune = tune_create(48000);
    if (!tune) return 5;

    /* A song packed with --bank reads its samples from a bank. The bank is
     * decoded once; its file bytes are not needed afterwards. */
    TuneBank* bank = NULL;
    if (argc > 2) {
        size_t bank_size = 0;
        unsigned char* bank_data = read_file(argv[2], &bank_size);
        if (!bank_data) return 4;
        const char* error = NULL;
        bank = tune_bank_create(bank_data, bank_size, &error);
        free(bank_data);
        if (!bank) {
            fprintf(stderr, "bank: %s\n", error);
            return 7;
        }
        tune_set_bank(tune, bank);
    }

    if (tune_load_music(tune, data, size) != 0) {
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
    tune_bank_destroy(bank);
    free(data);
    return 0;
}
