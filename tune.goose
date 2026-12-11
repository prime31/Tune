// The Goose API for the tune engine. Import the package from a Goose app:
//
//   import tune from "../audio_engine";
//
// The C side is built by the package's CMake target, so Goose links the Zig
// engine without a separate build step. The engine is device-free; render into
// a device callback, or use tune.host for a ready-made sokol_audio host.
//
// Handles are opaque u64 tokens. A nil (0) handle is rejected: setters and
// destroy do nothing, queries return false or 0, and error reports "no engine".
namespace tune;

// Engine lifecycle.
extern fn tune_goose_create(sample_rate: i64) -> u64;
extern fn tune_goose_destroy(handle: u64);
extern fn tune_goose_load(handle: u64, blob: const u8[:]) -> bool;
extern fn tune_goose_load_copy(handle: u64, blob: const u8[:]) -> bool;
extern fn tune_goose_reset(handle: u64) -> bool;
extern fn tune_goose_set_bank(handle: u64, blob: const u8[:]) -> bool;
extern fn tune_goose_clear_bank(handle: u64);

// Live controls. The targets are atomic and smooth over about 20 ms.
extern fn tune_goose_set_intensity(handle: u64, value: f32);
extern fn tune_goose_set_filter(handle: u64, lowpass_hz: f32, highpass_hz: f32);

// Audio-thread rendering. `out` is interleaved stereo f32.
extern fn tune_goose_render(handle: u64, out: f32[:]) -> bool;
extern fn tune_goose_render_add(handle: u64, out: f32[:]) -> bool;

// Status and metadata.
extern fn tune_goose_active_voices(handle: u64) -> i64;
extern fn tune_goose_is_finished(handle: u64) -> bool;
extern fn tune_goose_sample_rate(handle: u64) -> i64;
extern fn tune_goose_loop_frames(handle: u64) -> i64;
extern fn tune_goose_tail_frames(handle: u64) -> i64;
extern fn tune_goose_is_looping(handle: u64) -> bool;
extern fn tune_goose_error_copy(handle: u64, out: u8[:]) -> i64;

fn create(sample_rate: i64) -> u64 {
    return tune_goose_create(sample_rate);
}

fn destroy(handle: u64) {
    tune_goose_destroy(handle);
}

// Copies the bytes, so the caller may free or reuse them. This is the safe
// default for a normal Goose app that reads a song into a local buffer.
fn load(handle: u64, blob: const u8[:]) -> bool {
    return tune_goose_load_copy(handle, blob);
}

// Zero-copy: the bytes must stay alive until the next load or destroy. Use
// this only when the caller already owns a long-lived mapping or allocation.
fn load_zero_copy(handle: u64, blob: const u8[:]) -> bool {
    return tune_goose_load(handle, blob);
}

fn reset(handle: u64) -> bool {
    return tune_goose_reset(handle);
}

// Loads a shared sample bank (a .tunebank file) once. Songs packed with
// `--bank` carry no PCM and read it from here, so 100 songs that use the same
// samples store them once. Call it before load, and keep the bank loaded
// while such a song plays. The bytes are copied, so the caller may reuse them.
fn set_bank(handle: u64, blob: const u8[:]) -> bool {
    return tune_goose_set_bank(handle, blob);
}

fn clear_bank(handle: u64) {
    tune_goose_clear_bank(handle);
}

fn set_intensity(handle: u64, value: f32) {
    tune_goose_set_intensity(handle, value);
}

fn set_filter(handle: u64, lowpass_hz: f32, highpass_hz: f32) {
    tune_goose_set_filter(handle, lowpass_hz, highpass_hz);
}

fn render(handle: u64, out: f32[:]) -> bool {
    return tune_goose_render(handle, out);
}

fn render_add(handle: u64, out: f32[:]) -> bool {
    return tune_goose_render_add(handle, out);
}

fn active_voices(handle: u64) -> i64 {
    return tune_goose_active_voices(handle);
}

fn is_finished(handle: u64) -> bool {
    return tune_goose_is_finished(handle);
}

fn sample_rate(handle: u64) -> i64 {
    return tune_goose_sample_rate(handle);
}

fn loop_frames(handle: u64) -> i64 {
    return tune_goose_loop_frames(handle);
}

fn tail_frames(handle: u64) -> i64 {
    return tune_goose_tail_frames(handle);
}

fn is_looping(handle: u64) -> bool {
    return tune_goose_is_looping(handle);
}

// Seconds of one pass, plus the tail for a one-shot.
fn duration(handle: u64) -> f64 {
    let rate = sample_rate(handle);
    if rate <= 0 { return 0.0; }
    var frames = loop_frames(handle);
    if !is_looping(handle) { frames += tail_frames(handle); }
    return (frames as f64) / rate;
}

fn error_into(handle: u64, out: u8[:]) -> i64 {
    return tune_goose_error_copy(handle, out);
}

fn error(handle: u64) -> u8[>..] {
    var buffer: u8[..512] = [];
    buffer.resize(512, 0);
    let n = error_into(handle, buffer);
    var out: u8[>..] = [];
    if n > 0 && n <= 512 { out.append(buffer[..n]); }
    buffer.resize(0);
    return out;
}
