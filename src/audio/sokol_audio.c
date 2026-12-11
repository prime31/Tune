/* The implementation unit for vendor/sokol_audio.h. On iOS the build compiles
 * this file as Objective-C, which sokol needs for AVAudioSession. */
#define SOKOL_IMPL
#include "sokol_audio.h"

/* device.zig declares saudio_desc itself and checks it against this. */
size_t tune_saudio_desc_size(void) { return sizeof(saudio_desc); }
