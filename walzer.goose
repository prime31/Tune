// The Walzer song core on its own: plays packed .tune songs with no device.
// Render into your own audio callback, or use the full engine in tune.goose,
// which plays songs too. Import it from a Goose app:
//
//   import tune from "../audio_engine";
//   import tune.walzer;
//
// Its calls are `tune::walzer_*`, beside the engine's in namespace `tune`.
//
// Handles are opaque u64 tokens. A nil (0) handle is rejected: setters and
// destroy do nothing, queries return false or 0, and error reports "no engine".
//
// Everything declared here is the public API, most of it bound directly to
// the song core's C ABI (src/goose/tune_api.zig). The few bindings that are
// not API are in src/goose/walzer_c.goose, as `walzer_c::`.
namespace tune;

import std;
import os;
import src.goose.walzer_c;

// --- engines -----------------------------------------------------------

extern fn walzer_create(sample_rate: i64) -> u64 = "tune_goose_create";
extern fn walzer_destroy(handle: u64) = "tune_goose_destroy";

// Copies the bytes, so the caller may free or reuse them. This is the safe
// default for a normal Goose app that reads a song into a local buffer.
extern fn walzer_load(handle: u64, blob: const u8[:]) -> bool = "tune_goose_load_copy";

// Reads and loads a .tune file. When it cannot read it, walzer_error says
// `cannot read <path>`.
fn walzer_load_file(handle: u64, path: const u8[:]) -> bool {
    var bytes: u8[>..] = [];
    if !read_file(path, bytes) {
        walzer_c::set_error(handle, str("cannot read ", path));
        return false;
    }
    return walzer_load(handle, bytes);
}

// Zero-copy: the bytes must stay alive until the next load or destroy. Use
// this only when the caller already owns a long-lived mapping or allocation.
extern fn walzer_load_zero_copy(handle: u64, blob: const u8[:]) -> bool = "tune_goose_load";

extern fn walzer_reset(handle: u64) -> bool = "tune_goose_reset";

// Why the engine's last load failed.
fn walzer_error(handle: u64) -> u8[>..] {
    var text: u8[>..] = [];
    text.resize(512, 0);
    let n = walzer_c::error_copy(handle, text);
    text.resize(max(min(n, 512), 0));
    return text;
}

// --- shared sample banks -----------------------------------------------

// Loads a shared sample bank (a .tunebank file). Songs packed with `--bank`
// carry no PCM and read it from a bank, so 100 songs that use the same
// samples store them once. The samples are decoded now and the bytes are not
// kept. Returns 0 on failure; walzer_bank_error() says why.
extern fn walzer_bank_create(blob: const u8[:]) -> u64 = "tune_goose_bank_create";

// Reads and loads a .tunebank file. When it cannot read it,
// walzer_bank_error says `cannot read <path>`.
fn walzer_bank_create_file(path: const u8[:]) -> u64 {
    var bytes: u8[>..] = [];
    if !read_file(path, bytes) {
        walzer_c::bank_set_error(str("cannot read ", path));
        return 0;
    }
    return walzer_bank_create(bytes);
}

// Destroy a bank only after every engine that uses it has cleared it or is
// destroyed.
extern fn walzer_bank_destroy(bank: u64) = "tune_goose_bank_destroy";

// Why the last bank create failed.
fn walzer_bank_error() -> u8[>..] {
    var text: u8[>..] = [];
    text.resize(512, 0);
    let n = walzer_c::bank_error_copy(text);
    text.resize(max(min(n, 512), 0));
    return text;
}

// Sets the bank an engine reads from, or clears it with 0. Call it before
// load. Setting it unloads the loaded song. Many engines can share one bank.
extern fn walzer_set_bank(handle: u64, bank: u64) = "tune_goose_set_bank";

// --- live controls -----------------------------------------------------
//
// The targets are atomic and smooth over about 20 ms.

extern fn walzer_set_intensity(handle: u64, value: f32) = "tune_goose_set_intensity";
extern fn walzer_set_filter(handle: u64, lowpass_hz: f32,
    highpass_hz: f32) = "tune_goose_set_filter";

// --- rendering ---------------------------------------------------------
//
// For the audio thread. `out` is interleaved stereo f32.

extern fn walzer_render(handle: u64, out: f32[:]) -> bool = "tune_goose_render";
extern fn walzer_render_add(handle: u64, out: f32[:]) -> bool = "tune_goose_render_add";

// --- status and metadata -----------------------------------------------

extern fn walzer_active_voices(handle: u64) -> i64 = "tune_goose_active_voices";
extern fn walzer_is_finished(handle: u64) -> bool = "tune_goose_is_finished";
extern fn walzer_sample_rate(handle: u64) -> i64 = "tune_goose_sample_rate";
extern fn walzer_loop_frames(handle: u64) -> i64 = "tune_goose_loop_frames";
extern fn walzer_tail_frames(handle: u64) -> i64 = "tune_goose_tail_frames";
extern fn walzer_is_looping(handle: u64) -> bool = "tune_goose_is_looping";

// Seconds of one pass, plus the tail for a one-shot.
fn walzer_duration(handle: u64) -> f64 {
    let rate = walzer_sample_rate(handle);
    if rate <= 0 { return 0.0; }
    var frames = walzer_loop_frames(handle);
    if !walzer_is_looping(handle) { frames += walzer_tail_frames(handle); }
    return (frames as f64) / rate;
}
