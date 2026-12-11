// The game audio engine: Ogg sounds (decoded or streamed), sfxr effects and
// Walzer songs, mixed through buses with effects, plus cues for game events.
// Import it from a Goose app:
//
//   import tune from "../audio_engine";
//
// Everything is in namespace `tune`. The device-free Walzer song core is in
// walzer.goose (`import tune.walzer;`), in the same namespace.
//
// There is one engine per process. `init` opens the sokol_audio device and
// mixes on its thread; `init_offline` has no device and the caller pulls
// samples with `render`. Call `update` once a frame: it frees the resources
// of voices that have ended.
//
// Handles are small structs around a u64; 0 is null, and a stale handle is
// harmless (setters do nothing, queries return false or 0). Calls that fail
// return a null handle, false or -1 and leave a message in `error`.
//
// Everything declared here is the public API. Most of it binds the engine's
// C ABI directly (src/goose/audio_api.zig). The few bindings that are not
// API are in src/goose/tune_c.goose, as `tune_c::`.
namespace tune;

import std;
import vec;
import src.goose.tune_c;

// Buses. 0 is the master; every voice plays on one of the four defaults or
// on a bus made with `bus_create`. Each bus has volume, pan, pitch, mute,
// pause and an effect chain, and feeds the master.
let MASTER: i64 = 0;
let SFX: i64 = 1;
let UI: i64 = 2;
let AMBIENCE: i64 = 3;
let MUSIC: i64 = 4;

// The sfxr generator's presets, in the engine's order.
let PICKUP_COIN: i64 = 0;
let LASER_SHOOT: i64 = 1;
let EXPLOSION: i64 = 2;
let POWER_UP: i64 = 3;
let HIT_HURT: i64 = 4;
let JUMP: i64 = 5;
let BLIP_SELECT: i64 = 6;
let SYNTH: i64 = 7;
let TONE: i64 = 8;
let CLICK: i64 = 9;
let RANDOM: i64 = 10;
let PRESET_COUNT: i64 = 11;

// Effect kinds, in the engine's order. Build an Effect with the functions
// below rather than by hand.
let LOWPASS: i64 = 0;
let HIGHPASS: i64 = 1;
let DELAY: i64 = 2;
let REVERB: i64 = 3;
let PHASER: i64 = 4;
let TREMOLO: i64 = 5;

// A chain holds this many effects per bus or voice.
let MAX_EFFECTS: i64 = 4;

struct Sound { id: u64 }
struct Voice { id: u64 }
struct Song { id: u64 }
struct SongBank { id: u64 }
struct CueSet { id: u64 }
struct Cue { id: u64 }

// The options structs below cross to the engine by value, so each has a
// mirror with the same fields in the same order in src/goose/audio_api.zig.
// Change the two together.

// How a voice starts. Leave out the fields you do not need:
//   tune::play(shot, tune::PlayOptions { pan: -0.5 })
struct PlayOptions {
    bus: i64 = SFX,
    volume: f32 = 1.0,
    pan: f32 = 0.0,      // -1 left .. 1 right
    pitch: f32 = 1.0,    // playback rate, 1/64 .. 8 with the bus and master
    looping: bool = false,
    paused: bool = false,
    fade_in: f32 = 0.0,  // seconds
    // For a positional voice: full level within `near` of the listener,
    // silent from `far`. 0 takes the engine's, see `set_distances`.
    near: f32 = 0.0,
    far: f32 = 0.0,
}

struct SongOptions {
    bus: i64 = MUSIC,
    volume: f32 = 1.0,
    fade_in: f32 = 0.0,
    intensity: f32 = 0.7,  // 0 .. 1; track thresholds fade layers in
    paused: bool = false,
}

// How the music slot changes songs.
struct MusicOptions {
    crossfade: f32 = 1.0,  // seconds the old music fades out and the new in
    intensity: f32 = 0.7,
    volume: f32 = 1.0,
    bus: i64 = MUSIC,
}

// How a cue plays. Volume, pitch and pan are rolled between min and max on
// each trigger; min == max is fixed.
struct CueOptions {
    bus: i64 = SFX,
    volume_min: f32 = 1.0,
    volume_max: f32 = 1.0,
    pitch_min: f32 = 1.0,
    pitch_max: f32 = 1.0,
    pan_min: f32 = 0.0,
    pan_max: f32 = 0.0,
    // Triggers sooner than this many seconds after the last are rejected.
    cooldown: f32 = 0.0,
    // At most this many live voices; 0 is no cap. At the cap the oldest
    // fades out for the new one, or with `steal_oldest` false the trigger is
    // rejected.
    max_voices: i64 = 0,
    steal_oldest: bool = true,
    looping: bool = false,
    // For `cue_play_at`, as in PlayOptions.
    near: f32 = 0.0,
    far: f32 = 0.0,
}

// One effect with its parameters, as the engine takes them. Values out of
// range are clamped, and NaN takes the default.
struct Effect { kind: i64, a: f32 = 0.0, b: f32 = 0.0, c: f32 = 0.0 }

fn lowpass(cutoff_hz: f32 = 1000.0) -> Effect { Effect { kind: LOWPASS, a: cutoff_hz } }
fn highpass(cutoff_hz: f32 = 100.0) -> Effect { Effect { kind: HIGHPASS, a: cutoff_hz } }
// time 0.001 .. 2 s, feedback 0 .. 0.95, wet 0 .. 1.
fn delay(time: f32 = 0.3, feedback: f32 = 0.3, wet: f32 = 0.3) -> Effect {
    Effect { kind: DELAY, a: time, b: feedback, c: wet }
}
// time 0.05 .. 30 s of decay, damping 0 .. 1, wet 0 .. 1.
fn reverb(time: f32 = 1.0, damping: f32 = 0.4, wet: f32 = 0.3) -> Effect {
    Effect { kind: REVERB, a: time, b: damping, c: wet }
}
// rate 0 .. 20 Hz, depth 0 .. 0.95, feedback 0 .. 0.95.
fn phaser(rate: f32 = 0.5, depth: f32 = 0.8, feedback: f32 = 0.3) -> Effect {
    Effect { kind: PHASER, a: rate, b: depth, c: feedback }
}
// rate 0 .. 20 Hz, depth 0 .. 1.
fn tremolo(rate: f32 = 4.0, depth: f32 = 0.5) -> Effect {
    Effect { kind: TREMOLO, a: rate, b: depth }
}

// --- engine ------------------------------------------------------------

// Opens the device and starts mixing. The device may pick another rate;
// `sample_rate` says which. Calling it again while open does nothing.
extern fn init(sample_rate: i64 = 48000, voices: i64 = 64) -> bool = "tune_audio_init";

// No device: `render` advances the mix. For tests and offline bounces.
extern fn init_offline(sample_rate: i64 = 48000,
    voices: i64 = 64) -> bool = "tune_audio_init_offline";

// Stops the device and frees every sound, song, cue and bus.
extern fn shutdown() = "tune_audio_shutdown";

// Offline only: fills interleaved stereo f32 and advances the mix.
extern fn render(out: f32[:]) -> bool = "tune_audio_render";

// Once a frame: frees what ended voices held.
extern fn update() = "tune_audio_update";

extern fn sample_rate() -> i64 = "tune_audio_sample_rate";
// Seconds of audio mixed so far; cue cooldowns run on this clock.
extern fn time() -> f64 = "tune_audio_time";
extern fn active_voices() -> i64 = "tune_audio_active_voices";
extern fn master_rms() -> f32 = "tune_audio_master_rms";

// The last failure's message. Successes do not clear it.
fn error() -> u8[>..] {
    var text: u8[>..] = [];
    text.resize(512, 0);
    let n = tune_c::error_copy(text);
    text.resize(max(min(n, 512), 0));
    return text;
}

// --- sounds ------------------------------------------------------------
//
// Every load copies or decodes what it needs, so the bytes may be freed when
// it returns. The `_file` loaders read the file for you; when they cannot,
// they return a null handle and `error` says `cannot read <path>`.

// Decodes the whole file now, or with `streamed` keeps the compressed bytes
// and decodes while playing (music, long ambience).
extern fn load_ogg(bytes: const u8[:], streamed: bool = false) -> Sound = "tune_audio_load_ogg";

fn load_ogg_file(path: const u8[:], streamed: bool = false) -> Sound {
    var bytes: u8[>..] = [];
    if !tune_c::read(path, bytes) { return Sound { 0 }; }
    return load_ogg(bytes, streamed);
}

// Mono or interleaved stereo f32 PCM.
extern fn load_pcm(samples: const f32[:], channels: i64, rate: i64) -> Sound = "tune_audio_load_pcm";

// Voices playing the sound stop; it is freed once they have.
extern fn unload(sound: Sound) = "tune_audio_unload";
extern fn sound_duration(sound: Sound) -> f64 = "tune_audio_sound_duration";

// --- voices ------------------------------------------------------------

extern fn play(sound: Sound, o: PlayOptions = default<PlayOptions>()) -> Voice = "tune_audio_play";

// A fresh sfxr sound from a preset, generated as it plays. Loop, pause and
// fade-in do not apply.
extern fn play_sfxr(preset: i64,
    o: PlayOptions = default<PlayOptions>()) -> Voice = "tune_audio_play_sfxr";

// Fades are in seconds; 0 uses the engine's 5 ms click guard.
extern fn stop(voice: Voice, fade: f32 = 0.0) = "tune_audio_stop";
extern fn stop_all(fade: f32 = 0.0) = "tune_audio_stop_all";
extern fn stop_bus(bus: i64, fade: f32 = 0.0) = "tune_audio_stop_bus";

extern fn pause(voice: Voice) = "tune_audio_pause";
extern fn resume(voice: Voice) = "tune_audio_resume";
extern fn set_volume(voice: Voice, value: f32) = "tune_audio_set_volume";
extern fn set_pan(voice: Voice, value: f32) = "tune_audio_set_pan";
extern fn set_pitch(voice: Voice, value: f32) = "tune_audio_set_pitch";
// Decoded and streamed Ogg only.
extern fn seek(voice: Voice, seconds: f64) = "tune_audio_seek";

// Playing: alive and not paused. Alive: not yet ended, paused or not.
extern fn playing(voice: Voice) -> bool = "tune_audio_playing";
extern fn alive(voice: Voice) -> bool = "tune_audio_alive";
extern fn paused(voice: Voice) -> bool = "tune_audio_paused";
// Seconds into the source, and the source's length (0 when unknown).
extern fn position(voice: Voice) -> f64 = "tune_audio_position";
extern fn duration(voice: Voice) -> f64 = "tune_audio_duration";

// --- positions ---------------------------------------------------------
//
// A positional voice has a place in the 3D world. It is at full level within
// `near` of the listener, fades to silence at `far`, and pans to the side of
// the listener it is on; its own volume and pan still apply. Past `far` it
// keeps running silently, so a looping ambience is still there when the
// listener returns. Units are whatever the game uses. Axes are right-handed,
// as in goose_gfx: the listener starts at the origin facing -Z with +Y up.

// Where the listener is and which way it faces. Call it each frame with the
// camera's position and its forward and up vectors.
fn set_listener(position: float3, forward: float3 = float3 { 0.0, 0.0, -1.0 },
    up: float3 = float3 { 0.0, 1.0, 0.0 }) {
    tune_c::set_listener(position.x, position.y, position.z,
        forward.x, forward.y, forward.z, up.x, up.y, up.z);
}
// The distances of voices that set none. They start at 1 and 50.
extern fn set_distances(near: f32, far: f32) = "tune_audio_set_distances";

fn play_at(sound: Sound, position: float3, o: PlayOptions = default<PlayOptions>()) -> Voice {
    return tune_c::play_at(sound, position.x, position.y, position.z, o);
}
fn play_sfxr_at(preset: i64, position: float3, o: PlayOptions = default<PlayOptions>()) -> Voice {
    return tune_c::play_sfxr_at(preset, position.x, position.y, position.z, o);
}
// Moves a voice. Any voice, a song's too, becomes positional when moved.
fn set_position(voice: Voice, position: float3) {
    tune_c::set_position(voice, position.x, position.y, position.z);
}

// --- buses -------------------------------------------------------------

// A new bus feeding the master, or -1. Up to 16 buses in all.
extern fn bus_create() -> i64 = "tune_audio_bus_create";
extern fn bus_set_volume(bus: i64, value: f32) = "tune_audio_bus_set_volume";
extern fn bus_set_pan(bus: i64, value: f32) = "tune_audio_bus_set_pan";
extern fn bus_set_pitch(bus: i64, value: f32) = "tune_audio_bus_set_pitch";
// Muted buses are silent but their voices keep time. Paused buses fade out
// and hold every voice; pausing the master holds everything.
extern fn bus_set_muted(bus: i64, muted: bool) = "tune_audio_bus_set_muted";
extern fn bus_set_paused(bus: i64, paused: bool) = "tune_audio_bus_set_paused";
extern fn bus_peak(bus: i64) -> f32 = "tune_audio_bus_peak";

// --- effects -----------------------------------------------------------

// Appends to the chain; returns the slot, or -1 when the chain is full.
extern fn bus_add_effect(bus: i64, e: Effect) -> i64 = "tune_audio_bus_add_effect";
// Changes a slot's parameters in place, without a click. The kind must
// match the slot's; replace a kind with remove and add.
extern fn bus_set_effect(bus: i64, slot: i64, e: Effect) -> bool = "tune_audio_bus_set_effect";
extern fn bus_remove_effect(bus: i64, slot: i64) = "tune_audio_bus_remove_effect";

extern fn voice_add_effect(voice: Voice, e: Effect) -> i64 = "tune_audio_voice_add_effect";
extern fn voice_set_effect(voice: Voice, slot: i64,
    e: Effect) -> bool = "tune_audio_voice_set_effect";
extern fn voice_remove_effect(voice: Voice, slot: i64) = "tune_audio_voice_remove_effect";

// --- Walzer songs ------------------------------------------------------

// A shared sample bank (.tunebank) for songs packed with `--bank`. Loading
// decodes its samples once and keeps no reference to the bytes. Load it
// before its songs; it is freed once no song uses it.
extern fn load_song_bank(bytes: const u8[:]) -> SongBank = "tune_audio_load_song_bank";

fn load_song_bank_file(path: const u8[:]) -> SongBank {
    var bytes: u8[>..] = [];
    if !tune_c::read(path, bytes) { return SongBank { 0 }; }
    return load_song_bank(bytes);
}

extern fn unload_song_bank(bank: SongBank) = "tune_audio_unload_song_bank";

// Pass the bank a banked song reads its samples from.
extern fn load_song(bytes: const u8[:],
    bank: SongBank = SongBank { 0 }) -> Song = "tune_audio_load_song";

fn load_song_file(path: const u8[:], bank: SongBank = SongBank { 0 }) -> Song {
    var bytes: u8[>..] = [];
    if !tune_c::read(path, bytes) { return Song { 0 }; }
    return load_song(bytes, bank);
}

extern fn unload_song(song: Song) = "tune_audio_unload_song";
extern fn song_duration(song: Song) -> f64 = "tune_audio_song_duration";
extern fn song_looping(song: Song) -> bool = "tune_audio_song_looping";
extern fn song_rate(song: Song) -> i64 = "tune_audio_song_rate";

// Each play is its own instance of the song; stop, pause, volume and
// pitch work on it like on any voice.
extern fn play_song(song: Song,
    o: SongOptions = default<SongOptions>()) -> Voice = "tune_audio_play_song";
// Song voices only. Both smooth over about 20 ms.
extern fn set_intensity(voice: Voice, value: f32) = "tune_audio_set_intensity";
// 20000 Hz low-pass and 0 Hz high-pass are open.
extern fn set_song_filter(voice: Voice, lowpass_hz: f32,
    highpass_hz: f32) = "tune_audio_set_song_filter";
extern fn song_voices(voice: Voice) -> i64 = "tune_audio_song_voices";

// --- music -------------------------------------------------------------
//
// The music slot holds one song at a time and crossfades when it changes.
// Use it instead of `play_song` for a game's background music.

// Makes `song` the music. If it already is, it keeps playing where it is and
// only takes the intensity and volume. Otherwise the current music fades
// out over `crossfade` while `song` fades in. Returns the music's voice; a
// null one when `song` cannot start, and the current music then plays on.
extern fn music_play(song: Song,
    o: MusicOptions = default<MusicOptions>()) -> Voice = "tune_audio_music_play";
// Fades the music out and empties the slot.
extern fn music_stop(fade: f32 = 1.0) = "tune_audio_music_stop";
extern fn music_set_intensity(value: f32) = "tune_audio_music_set_intensity";
// The music's voice, for pause, volume, filters or a position. Null when the
// slot is empty: nothing played, stopped, ended, or its song unloaded.
extern fn music_voice() -> Voice = "tune_audio_music_voice";

// --- cues --------------------------------------------------------------
//
// A cue is a game event's sound: variants (sounds or sfxr presets, never the
// same one twice running) played as its CueOptions say. A cue set is a
// scene's bank: destroying it stops its cues and unloads its sounds.

extern fn cue_set_create() -> CueSet = "tune_audio_cue_set_create";
extern fn cue_set_destroy(set: CueSet) = "tune_audio_cue_set_destroy";
// A sound the set owns, for `cue_add_sound` on one or more of its cues.
extern fn cue_set_load_ogg(set: CueSet, bytes: const u8[:],
    streamed: bool = false) -> Sound = "tune_audio_cue_set_load_ogg";

extern fn cue_create(set: CueSet,
    o: CueOptions = default<CueOptions>()) -> Cue = "tune_audio_cue_create";
extern fn cue_destroy(cue: Cue) = "tune_audio_cue_destroy";
// The cue's options as they are now, and a way to change them while it is in
// use. To change one field: read, set it, configure.
extern fn cue_options(cue: Cue) -> CueOptions = "tune_audio_cue_options";
extern fn cue_configure(cue: Cue, o: CueOptions) -> bool = "tune_audio_cue_configure";

// Variants. `cue_add_ogg` loads the file into the cue's own set.
extern fn cue_add_ogg(cue: Cue, bytes: const u8[:],
    streamed: bool = false) -> Sound = "tune_audio_cue_add_ogg";

fn cue_add_ogg_file(cue: Cue, path: const u8[:], streamed: bool = false) -> Sound {
    var bytes: u8[>..] = [];
    if !tune_c::read(path, bytes) { return Sound { 0 }; }
    return cue_add_ogg(cue, bytes, streamed);
}

extern fn cue_add_sound(cue: Cue, sound: Sound) -> bool = "tune_audio_cue_add_sound";
extern fn cue_add_sfxr(cue: Cue, preset: i64) -> bool = "tune_audio_cue_add_sfxr";

// A null voice when cooling down, capped, without variants or out of voices.
extern fn cue_play(cue: Cue) -> Voice = "tune_audio_cue_play";
// The same as a positional voice, with the cue's `near` and `far`.
fn cue_play_at(cue: Cue, position: float3) -> Voice {
    return tune_c::cue_play_at(cue, position.x, position.y, position.z);
}
extern fn cue_stop(cue: Cue, fade: f32 = 0.0) = "tune_audio_cue_stop";
extern fn cue_live_voices(cue: Cue) -> i64 = "tune_audio_cue_live_voices";
