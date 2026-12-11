// What tune.goose needs from the engine's C ABI (audio_api.zig) that is not
// itself public API. Goose has no privacy, so these are in a namespace of
// their own to keep `tune::` to the API. Do not call them from a game.
namespace tune_c;

import std;
import os;

extern fn error_copy(out: u8[:]) -> i64 = "tune_audio_error_copy";
extern fn set_error(text: const u8[:]) = "tune_audio_set_error";

// Points cross the C ABI as three f32s; tune.goose takes `float3`s.
extern fn set_listener(x: f32, y: f32, z: f32, fx: f32, fy: f32, fz: f32,
    ux: f32, uy: f32, uz: f32) = "tune_audio_set_listener";
extern fn play_at(sound: tune::Sound, x: f32, y: f32, z: f32,
    o: tune::PlayOptions) -> tune::Voice = "tune_audio_play_at";
extern fn play_sfxr_at(preset: i64, x: f32, y: f32, z: f32,
    o: tune::PlayOptions) -> tune::Voice = "tune_audio_play_sfxr_at";
extern fn set_position(voice: tune::Voice, x: f32, y: f32, z: f32) = "tune_audio_set_position";
extern fn cue_play_at(cue: tune::Cue, x: f32, y: f32, z: f32) -> tune::Voice = "tune_audio_cue_play_at";

// Reads a file for one of the `_file` loaders. When it cannot, the engine's
// error says so, like any other failed load.
fn read(path: const u8[:], out: u8[>..]&) -> bool {
    if read_file(path, out) { return true; }
    set_error(str("cannot read ", path));
    return false;
}
