// A ready-made device host for tune, built on sokol_audio. Import it with:
//
//   import tune from "../audio_engine";
//   import tune.host;
//
// It owns one audio device and renders the engine on the audio thread. For a
// game that already owns an audio device, use tune.render in its callback
// instead. The host opens at 48 kHz and linearly resamples files of other rates.
namespace tune;

extern fn tune_goose_host_init() -> bool;
extern fn tune_goose_host_shutdown();
extern fn tune_goose_host_load(blob: const u8[:]) -> bool;
extern fn tune_goose_host_set_bank(blob: const u8[:]) -> bool;
extern fn tune_goose_host_clear_bank();
extern fn tune_goose_host_restart(play: bool) -> bool;
extern fn tune_goose_host_play();
extern fn tune_goose_host_pause();
extern fn tune_goose_host_stop();
extern fn tune_goose_host_set_intensity(value: f32);
extern fn tune_goose_host_set_filter(lowpass_hz: f32, highpass_hz: f32);
extern fn tune_goose_host_set_volume(value: f32);
extern fn tune_goose_host_loaded() -> bool;
extern fn tune_goose_host_playing() -> bool;
extern fn tune_goose_host_paused() -> bool;
extern fn tune_goose_host_finished() -> bool;
extern fn tune_goose_host_looping() -> bool;
extern fn tune_goose_host_file_rate() -> i64;
extern fn tune_goose_host_device_rate() -> i64;
extern fn tune_goose_host_active_voices() -> i64;
extern fn tune_goose_host_duration() -> f32;
extern fn tune_goose_host_peak() -> f32;
extern fn tune_goose_host_rms() -> f32;
extern fn tune_goose_host_error_copy(out: u8[:]) -> i64;

fn host_init() -> bool {
    return tune_goose_host_init();
}

fn host_shutdown() {
    tune_goose_host_shutdown();
}

fn host_load(blob: const u8[:]) -> bool {
    return tune_goose_host_load(blob);
}

// Loads a shared sample bank once, so songs packed with --bank carry only
// references. Call it before host_load; it stays set across loads.
fn host_set_bank(blob: const u8[:]) -> bool {
    return tune_goose_host_set_bank(blob);
}

fn host_clear_bank() {
    tune_goose_host_clear_bank();
}

fn host_restart(play: bool) -> bool {
    return tune_goose_host_restart(play);
}

fn host_play() {
    tune_goose_host_play();
}

fn host_pause() {
    tune_goose_host_pause();
}

fn host_stop() {
    tune_goose_host_stop();
}

fn host_set_intensity(value: f32) {
    tune_goose_host_set_intensity(value);
}

fn host_set_filter(lowpass_hz: f32, highpass_hz: f32) {
    tune_goose_host_set_filter(lowpass_hz, highpass_hz);
}

fn host_set_volume(value: f32) {
    tune_goose_host_set_volume(value);
}

fn host_loaded() -> bool {
    return tune_goose_host_loaded();
}

fn host_playing() -> bool {
    return tune_goose_host_playing();
}

fn host_paused() -> bool {
    return tune_goose_host_paused();
}

fn host_finished() -> bool {
    return tune_goose_host_finished();
}

fn host_looping() -> bool {
    return tune_goose_host_looping();
}

fn host_file_rate() -> i64 {
    return tune_goose_host_file_rate();
}

fn host_device_rate() -> i64 {
    return tune_goose_host_device_rate();
}

fn host_active_voices() -> i64 {
    return tune_goose_host_active_voices();
}

fn host_duration() -> f32 {
    return tune_goose_host_duration();
}

fn host_peak() -> f32 {
    return tune_goose_host_peak();
}

fn host_rms() -> f32 {
    return tune_goose_host_rms();
}

fn host_error_into(out: u8[:]) -> i64 {
    return tune_goose_host_error_copy(out);
}

fn host_error() -> u8[>..] {
    var buffer: u8[..512] = [];
    buffer.resize(512, 0);
    let n = host_error_into(buffer);
    var out: u8[>..] = [];
    if n > 0 && n <= 512 { out.append(buffer[..n]); }
    buffer.resize(0);
    return out;
}
