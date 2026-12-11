# Audio engine evaluation: `tune`

Status: evaluation, measured size spike, and first playback slice.
Date: 10 December 2026.
Workspace: `audio_engine`, with the walzer, pxl and sokol references.

This document answers four questions:

1. What should we build?
2. Which language should we use?
3. Should we use `sokol_audio` or another backend?
4. Should we use FMOD and stop?

It also records a measured size spike. The size target is **"as small as possible"**, not a fixed number. The spike shows where the bytes actually go.

---

## 1. Decision

Build a new audio engine called **`tune`**:

- **Language: Zig.** Export a plain C interface (`tune.h`). One static library per target. No runtime, no garbage collector.
- **The core owns no audio device.** It renders interleaved stereo into a buffer that the host supplies.
- **`sokol_audio` is the optional adapter** for the standalone and Goose host. The package's `tune.host` module owns a 48 kHz device and renders the engine; a game that already owns a device imports `tune` and calls `tune_render` or `tune_render_add` from its callback.
- **Do not link the Rust walzer engine.** It is 915 KB of native code by itself and is not a fallback.
- **Do not use FMOD.** Its license does not allow distribution inside a game engine, it is megabytes, and it does not solve the main feature.
- **Keep walzer for authoring.** Compile songs to Score v2 JSON with the walzer compiler, pack the JSON to a small binary at build time, and play that binary with the Zig engine.
- **Reject unsupported songs at build time.** The packer is the contract. A song must never change silently at play time.

The measured code cost for the tested feature set is small: **8,291 bytes of wasm code**, **17,217 bytes as a final wasm module**, and **7,740 bytes of native `__text`** on macOS arm64. The hard budget is not code. It is **RAM and sample assets**. The first spike layout used 41 MB of static state. A budgeted layout uses 9.8 MB. That is the number to watch.

---

## 2. Requirements

| Requirement | What it means for the design |
|---|---|
| Walzer-like music with runtime intensity | A score player with tracks, intensity thresholds, seamless loops, effect tails, and sample-accurate starts. The intensity rule is small; the instrument variety is the expensive part. |
| Sound effects in groups | A voice pool, numeric sound handles, and game buses with gain, pan, mute, voice caps and stealing. |
| Effects on groups and the whole mix | Insert chains on game buses and the master. Lowpass, highpass, bandpass, peaking EQ, delay, algorithmic reverb, chorus, limiter. |
| Tiny engine | Measure code, RAM and assets separately. Spend bytes on features that help the music. Do not spend them on a general-purpose synth. |
| Used from Goose and Zig | A stable C ABI. No Zig types in the public header. No device ownership in the core. |
| Cross-platform | macOS, Windows, Linux, Android and wasm. Zig cross-compiles the core; sokol covers the device. |

---

## 3. Reference facts

All sizes below were measured on this machine (macOS arm64, Zig 0.17.1, Rust 1.100.1). The walzer values come from the checked-in build artifacts in `references/walzer/target` and `references/walzer/public/engine`.

| Item | Measured |
|---|---:|
| Walzer native engine, macOS dylib | 1,442,352 bytes |
| Walzer native engine, `__text` section | 915,368 bytes |
| Walzer wasm engine, raw | 724,227 bytes |
| Walzer wasm engine, gzip | 272,663 bytes |
| Walzer native engine source | 8,009 lines of Rust |
| Per-voice controls in Score v2 | 180 |
| Voice source types | 22 |
| Bundled walzer audio folder | 19 MB, 183 entries (174 FLAC) |
| `pxl` mixer source (`src/audio.zig`) | 47,527 bytes |
| `sokol_audio.h` | 2,621 lines, one header |

### 3.1 What walzer actually is

Walzer has two valuable parts:

1. **The authoring language.** A song is a short JavaScript module. The notation is easy to write and easy for an agent to write. This is the part to keep.
2. **The Score v2 compiler.** It expands notation, resolves instruments and samples, and writes a flat JSON score. The native engine never evaluates JavaScript.

The Rust engine is a full music renderer: 22 source types, 180 per-voice controls, per-voice filters and effects, FFT convolution rooms, bus delays, ducking, track trims, live score replacement, and a tested C ABI. It is real-time safe and well tested. It is also far more than a game needs, and its size reflects that.

The walzer documentation says native builds are tested on Linux only. The macOS dylib in this workspace exists, but macOS and Windows are not covered by their CI. That is a risk if we link it.

### 3.2 What pxl actually is

`pxl` has a 47 KB Zig mixer:

- Loads Ogg files, either decoded or streamed.
- Plays independent `Playback` instances.
- Routes them through buses.
- Has effect chains: lowpass, highpass, delay, reverb, phaser, tremolo.
- Pumps `sokol_audio` from the frame loop with `expect`/`push`.
- Has a soft limiter and 5 ms fades.

It is a good design reference. It is **not** a music engine: no score, no tracks, no intensity, no seamless loop scheduling. It also owns the sokol device, which conflicts with a host that already has one.

The snapshot in `references/pxl` has **no LICENSE file**. Do not copy its code. Write the mixer fresh. The code is not ours to ship.

### 3.3 What Goose actually is

Goose compiles to C and calls C directly through `extern fn`. That makes a C ABI the correct boundary.

Goose's audio module is an SDL3 sound-effects mixer:

- 256 sounds, 64 voices.
- Fractional source position, volume, stereo balance, pitch, loop.
- No buses, no effects, no music, no voice stealing.
- It owns one SDL3 stream and fills it in blocks of at most 256 frames.
- It has an offline render mode.

So Goose cannot be the music engine. It also cannot apply one filter to the whole game mix. `tune` fills both gaps.

### 3.4 What this means

- Keep the walzer composer and compiler. Replace the renderer.
- Do not port 180 controls and 22 sources. Support the subset that real songs use, and reject the rest at build time.
- Do not reuse pxl code. Use it as a reference for the bus/effect shape.
- Do not make the core own a device. Goose already has one.

---

## 4. Options

| Option | Code size | Effort | Fidelity | Verdict |
|---|---:|---|---|---|
| **Zig runtime + packed walzer scores** | **8 KB object / 17 KB module, tested; 25–80 KB estimated full** | **7–9 weeks** | **Close, not identical** | **Chosen** |
| Link Rust walzer + thin Zig mixer | ~1.0–1.3 MB | 2–3 weeks | Exact | Rejected: too large, and the project does not want it |
| FMOD + walzer stream | Several MB + walzer | 2 weeks | Exact music, FMOD mixer | Rejected: license, size, wrong feature |
| Baked stems + tiny loop mixer | ~40–80 KB | ~1 week | Fixed layers | Prototype only |

### 4.1 Why not link the Rust walzer engine

- 915 KB of native code, 1.44 MB as a dylib, 724 KB as wasm.
- 8,009 lines and 180 controls. LTO cannot remove the runtime dispatch on source types and controls.
- It brings `serde_json`, `fundsp`, `fft-convolver` and `std` into the binary.
- The Rust `wasm32-unknown-unknown` target is not installed on this machine. Cross-compiling it for web, Android and consoles is extra work.
- The project owner rejected it: it is large and not the direction.

If we ever need **sample-exact** walzer renders, this changes. That is not the goal. The goal is "walzer-like": same songs, same structure, same intensity behavior, close sound.

### 4.2 Why not FMOD

Three concrete reasons, in order of importance:

1. **The license blocks the product.** FMOD's EULA says the engine must not be "distributed as part of a game engine or tool set". `tune` is an engine. A per-game FMOD license does not grant engine redistribution. The free indie tier also requires under $200k revenue per year and the FMOD logo. This is a legal blocker, not a size preference.
2. **Size.** FMOD ships as multi-megabyte C++ SDK binaries per platform (order of magnitude; not measured here). It fails "as small as possible" by an order of magnitude.
3. **It does not solve the main feature.** FMOD does not know walzer tracks, thresholds or intensity. We would still ship a walzer renderer. Then we would pay two sizes and run two content pipelines. FMOD Studio's parameter music is a different authoring tool; the songs would leave the JS editor and the agent-friendly workflow.

FMOD wins when you need 3D positioning, occlusion, consoles and audio-designer workflows. None of those are on the list today. Revisit only if 3D becomes a requirement and the size goal is dropped.

### 4.3 Why not baked stems

Render each track once, crossfade the stems by intensity at runtime. This is simple and gives walzer's exact sound.

It fails the long-term requirement:

- Asset size multiplies by the number of tracks. A 60 s stereo PCM16 stem is about 11 MB. Eight tracks is about 90 MB.
- No per-note changes, no live score replacement, no bus automation.
- The music stops being interactive at the note level.

Use it for a one-week vertical slice if needed. Do not make it the architecture.

### 4.4 Why not use pxl's mixer as the base

- No music scheduler, no intensity, no score format.
- It owns the sokol device. Goose has its own device.
- It has no C ABI designed for an external engine.
- No license file.

The bus/effect shape is a good reference. The code is not.

---

## 5. Architecture

```
song.music.js
  -> walzer compiler (Node, build time)
  -> score.json (Score v2)
  -> tunepack (build time)
       resolve defaults, map controls, extract PCM, validate, write .tune
  -> runtime: tune_load_music

game thread                          audio thread or host loop
  tune_set_intensity --[atomic]-------> tune_render
  tune_is_finished   <--[atomic]-------/
                                         |
                                         +--> [music player] -> [bus] -> [master] -> stereo out
```

### 5.1 Core and threading

- `tune_render` and `tune_render_add` are the only audio-thread entry points.
- It renders in fixed blocks of 128 frames. Larger requests are split.
- It allocates nothing, locks nothing, opens no files and calls no user code.
- Current slice: `tune_set_intensity` and `tune_set_filter` publish atomic targets. `tune_render` reads them once per 128-frame block and smooths the change. `tune_is_finished` reads an atomic flag. There is no command ring or bank swap yet; load and destroy happen before or after rendering.
- Future game controls (`tune_play`, `tune_bus_gain`, `tune_bus_effect`) should use a single-producer/single-consumer ring drained at the start of a block. Loading must build an immutable bank and publish it atomically, then retire the old bank after the audio thread moves on. Never load, lock or free inside `tune_render`.
- All control changes smooth over about 20 ms. No zipper noise.

### 5.2 Two bus levels

There are two different bus systems. Keep them separate.

**Game buses (the public mixer):**

- 4 to 8 buses, created at init. IDs are stable integers.
- Gain, pan, mute, voice cap, and 2 to 4 insert effect slots.
- Typical layout: `music`, `sfx`, `ui`, `ambience`.
- All game buses sum into the master chain.
- Underwater: put a lowpass and a small reverb on the `world` bus, or on the master. The whole mix changes.

**Score buses (inside the music player):**

- The walzer score has its own buses with delay and room settings.
- The player implements these internally. Start with 4 score buses; the packer rejects a score that needs more.
- They sum into the game's `music` bus.
- Do not expose 16 score buses as game buses. That confuses two different concepts.

### 5.3 Effects

Per game bus and on the master, in a fixed order:

| Slot kind | Use |
|---|---|
| Lowpass, highpass, bandpass | Sweeps, underwater, radio, muffled walls |
| Peaking EQ | Tone shaping |
| Delay | Echo, cave, slapback |
| Reverb | Room, hall, cave |
| Chorus | Width, underwater movement |
| Limiter (master only) | Safety, not a sound design tool |

The reverb is algorithmic (Freeverb-style: 4 combs, 2 allpasses). A comb read at the wrong slot made the tail one frame long before; it now rings for 5–7 s. It is still not convolution: the impulse is sparse where walzer's is dense, so sustained low notes build up more and short bright hits get less early energy. A walzer song's convolution room will not match. That is accepted. Convolution needs FFT code and seconds of RAM.

The master always ends with a soft clip. A real lookahead limiter is a later upgrade if the mix needs it.

### 5.4 Music pipeline

Keep the walzer compiler. It is the valuable part.

1. **Author** in `song.music.js`, with the walzer editor or CLI.
2. **Compile** with the walzer compiler to Score v2 JSON. This is a build step, not a runtime step.
3. **Pack** with `tunepack`:
   - Resolve every event's 180 possible controls into the runtime's ~30 fields.
   - Extract inline sample arrays into separate PCM.
   - Map sources to the supported set.
   - **Validate.** Any unsupported source, control or bus setting is a build error that names the song, track, event time and control. The Score v2 JSON has no JS source map, so the packer cannot give a line number. The walzer compiler can, if the check runs inside it. No silent drops.
   - Write a flat little-endian `.tune` file plus PCM.
4. **Load** at runtime with `tune_load_music`. No JSON, no JavaScript, no allocation in the audio path.

The `.tune` format is versioned. The packer and runtime share one version constant. A mismatch fails at load with a clear message.

### 5.5 Intensity, loops and tails

Intensity is small and central. Copy walzer's rule exactly:

```
x = clamp((intensity - track.threshold + 0.12) / 0.24, 0, 1)
target = track.gain * (threshold == 0 ? 1 : x * x * (3 - 2 * x))
```

- Each track has a threshold. Tracks below the threshold fade out; tracks above fade in.
- The fade window is 0.24 wide. The gain smooths over about 20 ms.
- `intensity` is 0 to 1. Default 0.7.
- Track trims (mixer faders) can be exposed later; the score already has per-track gain.

Loops:

- The timeline is in frames, not seconds.
- Event onsets are sorted. The cursor walks them. At the loop end, it wraps to the next pass.
- Sounding voices and effect tails are **not** cut at the loop point. They ring out.
- Pass starts are rounded from `pass * loop_seconds * sample_rate` so long playback does not drift.
- A one-shot score has a tail and then ends.

### 5.6 Instruments: the supported subset

Start with these, because they cover the music people actually write:

- Sample playback: mono/stereo, pitch by note, root note, loop points, gate/release.
- Drums: kick, snare, hat, clap models (small and useful).
- Oscillators: sine, triangle, sawtooth, square, pulse, white/pink noise.
- ZzFX-style procedural sounds (the pxl `sfxr` and walzer `zzfx` are references).
- Per-voice lowpass/highpass with an envelope. This is needed for the walzer sound.

Defer:

- Supersaw, wavetable, bytebeat, vowel.
- Per-voice chorus, leslie, squiz, wretch, comb, phaser.
- Convolution and impulse rooms.
- 3D, HRTF, occlusion.

The validator makes the boundary visible. If a song uses a deferred feature, the build fails and says so. Add the feature only when a real song needs it. Each one is measured.

### 5.7 Backends and device ownership

The core is device-free. This is not a detail; it is the main integration decision.

- **Standalone / Zig / pxl:** `src/play.c` calls `saudio_setup` with the push model, then calls `tune_render` on the main thread and `saudio_push` to the device. `tune-play` is the reference host. If a callback host is preferred, call `tune_render` inside a `stream_cb` instead; the engine is safe on one thread. In this sokol version, the stream starts at setup; there is no `saudio_start`.
- **Goose:** the root package exposes `tune` and the optional `tune.host`. Use `tune.host` when the app wants the package's sokol device; use the core when the game already owns a device. In the game's get callback, call `tune_render_add` after its mixer has filled the buffer, or replace the mixer and call `tune_render` (which writes). `tune_set_intensity` is atomic and safe to publish from the game thread. Do not call `tune_render` over another mixer's output; it overwrites. Never open a second device in the final integration.
- **Offline:** call `tune_render` in a loop and write a WAV. Use this for A/B tests against walzer renders and for CI.
- **Consoles:** the host provides a callback. The core needs no platform code.

The package host is for prototypes and manual tests. A game with an audio graph should use the core render path and keep one device.

### 5.8 Why sokol_audio

- One header, no runtime, no C++.
- WASAPI, CoreAudio, PulseAudio/ALSA, AAudio, Emscripten.
- pxl already uses it with Zig.
- CoreAudio was built and run here. The native `tune-play` binary is 87,544 bytes and links AudioToolbox; the ReleaseSmall `tune` archive is 42,064 bytes.
- The player uses the push model, so the engine stays on the main thread. A callback host can call `tune_render` instead.
- MiniAudio is the main alternative. It has more features such as decoding and device change handling, but it is larger and not needed for this playback path.

Alternatives:

- **SDL3 audio:** correct where SDL3 already exists (Goose). Do not force it on a standalone tiny library.
- **miniaudio:** more than a device layer. It brings decoders and a node graph. We would duplicate our mixer.
- **SoLoud:** C++, larger than this design, and still no walzer score player.
- **Raw CoreAudio/WASAPI/ALSA/AAudio:** four backends to maintain, no benefit.
- **PortAudio/RtAudio/libsoundio:** device-only, older, no practical advantage.

Linux note: sokol's PulseAudio backend needs the PulseAudio development headers. They are not installed here, so the Linux sokol object did not build in this spike. Add `libpulse-dev` (or use ALSA/SDL3 on Linux) in CI.

---

## 6. C API sketch

```c
#ifndef TUNE_H
#define TUNE_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct Tune Tune;

typedef struct TuneConfig {
    int32_t sample_rate;        /* 44100 or 48000 */
    int32_t max_voices;         /* 64 is a good default */
    int32_t max_buses;          /* 4 to 8 */
    int32_t max_tracks;         /* 8 to 16 */
    int32_t max_effects_per_bus;/* 2 to 4 */
    int32_t max_score_events;   /* 20000 is a good default */
    int32_t max_pcm_bytes;      /* 4 MB is a good default */
} TuneConfig;

typedef struct TunePlay {
    uint32_t sound;             /* handle from tune_find_sound */
    float note;                 /* MIDI note, 60 = C4 */
    float gain;                 /* 0..4, 1 = as recorded */
    float pan;                  /* -1 left, 0 center, +1 right */
    uint32_t loop;              /* 0 or 1 */
    uint32_t bus;               /* game bus id */
    float gate_seconds;         /* 0 = one-shot, >0 = note length */
} TunePlay;

/* Main thread. Allocates. Returns NULL on failure. */
Tune* tune_create(const TuneConfig* config);
void tune_destroy(Tune* tune);

/* Main thread. Load-time only. Returns 0 on success. */
int32_t tune_load_bank(Tune* tune, const void* data, size_t size);
int32_t tune_load_music(Tune* tune, const void* data, size_t size);
uint32_t tune_find_sound(const Tune* tune, const char* name);

/* Any thread. Lock-free command pushes. */
uint32_t tune_play(Tune* tune, const TunePlay* play); /* voice handle, 0 on failure */
void tune_stop(Tune* tune, uint32_t voice);
void tune_bus_stop_all(Tune* tune, uint32_t bus);
void tune_bus_gain(Tune* tune, uint32_t bus, float gain);
void tune_bus_pan(Tune* tune, uint32_t bus, float pan);
void tune_bus_mute(Tune* tune, uint32_t bus, uint32_t mute);
void tune_bus_voice_cap(Tune* tune, uint32_t bus, uint32_t max_voices);
void tune_bus_effect(Tune* tune, uint32_t bus, uint32_t slot,
                     uint32_t kind, float a, float b, float c);
void tune_master_gain(Tune* tune, float gain);
void tune_set_intensity(Tune* tune, float intensity); /* 0..1 */
void tune_set_filter(Tune* tune, float lowpass_hz, float highpass_hz);

/* Audio thread. Interleaved stereo f32. No allocation, no locks. */
void tune_render(Tune* tune, float* stereo, uint32_t frames);     /* writes the buffer */
void tune_render_add(Tune* tune, float* stereo, uint32_t frames); /* sums into the buffer */
uint32_t tune_active_voices(const Tune* tune); /* audio thread only, or publish an atomic count */
const char* tune_last_error(const Tune* tune);

#ifdef __cplusplus
}
#endif
#endif
```

Effect kinds:

```
0 none, 1 lowpass, 2 highpass, 3 bandpass, 4 peaking,
5 delay, 6 reverb, 7 chorus
```

Rules:

- No `bool` in the ABI. Use `uint32_t` flags. C and Zig both agree.
- Handles are `uint32_t`, with 0 reserved for invalid.
- `tune_play` returns a voice handle. The handle is an index plus a generation; 0 is invalid. `tune_stop` fades that voice and frees it.
- `tune_bus_stop_all` stops every voice on one bus. `tune_stop` stops one voice.
- `tune_bus_voice_cap` limits voices on a bus. The engine steals the oldest voice when the cap is reached.
- `tune_render` writes the buffer. `tune_render_add` sums into it. Use the additive form when another mixer already wrote the buffer.
- `tune_active_voices` is audio-thread-only. If the game needs the count, publish an atomic copy once per block.
- `tune_find_sound` is main-thread and load-time only. Never pass strings to the audio thread.
- `tune_last_error` returns a pointer that stays valid until the next load on that engine.
- The header is the contract. Zig types stay private.

---

## 7. Size spike

### 7.1 Method

I built a throwaway engine in Zig 0.17.1, on macOS arm64, with this ladder:

| Step | Added |
|---|---|
| L0 | empty static library |
| L1 | C ABI, create/render, zero output |
| L2 | 32-voice mixer: sample playback, pitch, pan, loop, gate/release, voice stealing |
| L3 | 16 game buses, 4 effect slots each, biquad EQ, delay, Freeverb-style reverb, chorus, master soft clip |
| L4 | WAV loader (PCM16 and float32) with a bump arena |
| L5 | packed score reader, event scheduler, intensity, track gains |

Flags: `-O ReleaseSmall -fstrip -static`. Native targets: `aarch64-macos`, `x86_64-linux-gnu`, `x86_64-windows`. Web: `wasm32-freestanding` object and a final link with `-fno-entry -rdynamic`.

The spike source is not in this repo. It was built in a temp folder with these modules: `common.zig`, `mixer.zig`, `fx.zig`, `wav.zig`, `score.zig`, `tune.zig`. The commands are in the appendix.

### 7.2 Ladder results

macOS arm64 static archive and Mach-O sections:

| Step | `.a` bytes | `__text` | wasm object code | wasm object data |
|---|---:|---:|---:|---:|
| L0 | 736 | 8 | 6 | 0 |
| L1 | 2,696 | 148 | 140 | 41,362,113 |
| L2 | 5,520 | 2,164 | 2,034 | 41,362,241 |
| L3 | 12,568 | 6,300 | 6,161 | 41,362,281 |
| L4 | 14,008 | 7,116 | 6,839 | 41,362,333 |
| L5 | 44,632 | 37,320 | 8,181 | 41,391,183 |
| L5b | 15,896 | 7,740 | 8,291 | 41,362,333 |

L5's native `__text` was inflated by 29,040 bytes of `__const`. The cause was `player = .{}`, which zero-initialized the 1,024-event buffer from a constant. Changing it to `player.init()` writes no constant. L5b is the corrected build. The wasm object code is the better feature metric because it has no unwind tables or symbol tables.

The object data column is mostly zero-filled state. It appears from L1 because the `Engine` struct holds the worst-case effect buffers. In the final wasm module this state becomes the memory minimum, not download bytes. See 7.3.

Feature deltas, using the wasm object code section:

| Feature | Bytes | Delta |
|---|---:|---:|
| C ABI and zero render (L1) | 140 | +140 |
| 32-voice mixer (L2) | 2,034 | +1,894 |
| Buses and four effects (L3) | 6,161 | +4,127 |
| WAV loader (L4) | 6,839 | +678 |
| Score reader and scheduler (L5b) | 8,291 | +1,452 |

The whole tested feature set is **8,291 bytes of wasm code**. The four-effect bus chain costs about 4.1 KB. The score reader and scheduler cost about 1.5 KB. These are cheap features. Cutting the effect chain does buy a few KB, but the bigger trade is RAM. Keep the features.

### 7.3 Final module and memory

The final wasm module (all exports, `-fno-entry -rdynamic`):

| Item | Bytes |
|---|---:|
| Module | 17,217 |
| Code section | 13,698 |
| Data section | 3,018 |
| Memory minimum | 42,467,328 (40.5 MB) |

The module is small. The **memory minimum** is not. The spike used static worst-case buffers for every effect slot and an 8 MB sample arena.

Budgeted variant: 4 game buses, 2 effect slots, 4 MB PCM arena.

| Item | Full spike | Budgeted |
|---|---:|---:|
| Native BSS | 41,367,200 | 9,221,792 |
| Wasm memory minimum | 42,467,328 | 10,289,152 |
| Final wasm module | 17,217 | 17,206 |
| Wasm code section | 13,698 | 13,687 |

**Same code size, 4.1× less RAM.** This is the most important result in the document. The code is not the budget. The state is.

### 7.4 Cross-target sizes

| Target | L5b archive |
|---|---:|
| macOS arm64 | 15,896 |
| Linux x86_64 | 23,138 |
| Windows x86_64 | 15,612 |
| wasm32 final module | 17,217 |

The Linux archive is likely larger because of ELF symbol and relocation data. The Windows archive is smaller. The code itself is similar.

### 7.5 sokol_audio cost

| Component | macOS arm64 | Windows x64 |
|---|---:|---:|
| `sokol_audio` implementation object (`-O2 -g0`) | 8,176 | 10,147 |
| `sokol_audio` `__text` | 2,492 | not measured |
| Adapter object (`-g0`) | 1,464 | not built |
| Adapter `__text` | 96 | not measured |

Linux did not build: `pulse/simple.h` is missing. Add the PulseAudio development headers in CI, or compile the ALSA/SDL3 path.

The sokol cost is small: about 2.5 KB of code and 8 KB of BSS on macOS. The `-g0` object still has unwind and section metadata; a final link is smaller.

### 7.6 What the numbers mean

- **Code is cheap.** A mixer, four effects, WAV loading, a score scheduler and intensity cost 8.3 KB of wasm code and 7.7 KB of native text. The final wasm module is 17.2 KB.
- **The full engine will be bigger.** Add per-voice filters, six oscillators, drum models, ZzFX, a command ring, error handling, and more score fields. Estimate 25–80 KB. Even a 10× spike is 80 KB. There is a lot of headroom under the original 200 KB wish.
- **RAM is the real budget.** The naive static layout is 41 MB. A 4-bus, 2-slot, 4 MB PCM layout is 9.8 MB. That is a reasonable default for a small game. Do not let effect buffers multiply by slot count.
- **Assets dwarf both.** Walzer ships 19 MB of samples. A small drum kit and two sampled instruments can be several MB. The engine is not the size problem.
- **Do not cut features for code bytes.** The four-effect chain costs 4 KB. Per-voice filters and a few oscillators will cost a few KB. Keep them. Cut RAM and assets instead.

---

## 8. Size policy

"As small as possible" is a direction, not a number. Use these rules:

1. **Report three budgets separately:** code, RAM, assets. A feature can be small in code and huge in RAM (reverb) or assets (piano). Never compare only code.
2. **Every feature must show its delta.** Measure the feature on the ladder before adding it. If it costs 2 KB of code and 1 MB of RAM, decide with both numbers.
3. **Default budgets:** code ≤ 100 KB (wasm module), RAM ≤ 12 MB with a 4 MB PCM arena, assets per game. These are targets, not hard limits.
4. **Spend on the music.** Per-voice filter and envelope, sample loop points, six oscillators, drum models, ZzFX, 4 score buses, 2 effect slots, 64 voices. These are the value.
5. **Do not spend on:** convolution, 3D/HRTF, a node graph, an editor, a new notation language, all 180 controls, all 22 sources, per-voice chorus/leslie/squiz/wretch.

---

## 9. Asset budget

At 48 kHz mono PCM16, one second is 96 KB. Stereo is 192 KB.

| Content | Approximate size |
|---|---:|
| 6 drum hits, 0.5 s each, mono | 288 KB |
| 1 sampled key, 8 notes, 1.5 s, mono | 1.15 MB |
| 3 sampled instruments, 8 notes, 1.5 s, mono | 3.5 MB |
| 60 s music loop, stereo PCM16 | 11 MB |
| Walzer bundled pack | 19 MB |

Consequences:

- Keep the instrument set small. Use a few multisampled notes and pitch them, or use synths.
- Prefer PCM16 for short SFX. Decode FLAC/Ogg at build time.
- If assets exceed a few MB, consider a simple ADPCM (about 4:1; estimate a few hundred bytes of decoder) instead of pulling in a full codec. Estimate Ogg Vorbis via `stb_vorbis` at about 60 KB of code. That may be worth it for music stems, but not for short hits. Neither figure was measured here.
- Track licenses. The uzu drumkit is public domain. Other walzer packs are not all the same. Keep a notice file next to the assets.

---

## 10. Risks and mitigations

| Risk | Mitigation |
|---|---|
| Walzer's format is 0.1 and may change | Pin the walzer compiler version. Version the `.tune` format. Keep a fixture song and a golden render. |
| Zig is pre-1.0 (0.17.1 here; pxl wants 0.16.0) | Pin the engine's Zig version. Keep the C ABI stable. Do not share pxl's build until versions match. CI builds every target. |
| "Close" becomes "not good enough" | Set the acceptance test now: same structure, same intensity, same loop, close timbre. No null test. Document the reverb and source gaps. |
| Unsupported features change a song silently | The packer fails on anything the runtime cannot play. Add an explicit `--allow-approximate` only if a project asks for it. |
| Sample licensing | Keep `THIRD_PARTY_NOTICES` with the assets. Check every pack. Do not ship the 19 MB walzer set by default. |
| pxl has no license file | Do not copy pxl code. Write the mixer fresh. Use it as a design reference only. |
| Linux sokol needs PulseAudio headers | Add `libpulse-dev` to CI, or use ALSA/SDL3 on Linux. |
| Static state is 41 MB | Allocate effect state at load from a fixed budget. Default to 4 buses × 2 slots and a 4 MB PCM arena. Measure BSS and wasm memory in CI. |
| Two audio devices | Keep the core device-free. In Goose, render inside the game's audio callback; `tune.host` is the package's own sokol_audio host. |
| CPU is unmeasured | Add a benchmark: 64 voices, 4 buses, 2 effects each, 48 kHz. Target under 10% of one core on the slowest target. |
| Threading bugs | One SPSC ring, fixed-size commands, no allocation in render. Add a stress test that pushes commands every block. |

---

## 11. Milestones

| Milestone | Work | Estimate |
|---|---|---:|
| 0. Size spike | Done: 8.3 KB code, 17.2 KB wasm module, 9.8 MB budgeted RAM | done |
| 1. Core | C API, voice pool, game buses, FX, WAV loader, offline render, unit tests | 2 weeks |
| 2. Music packer and scheduler | `.tune` format, Node packer, intensity, loops/tails, sample voices, drums | 2–3 weeks |
| 3. Instruments and validator | Oscillators, ZzFX, per-voice filter/envelope, unsupported detection, A/B WAVs | 2 weeks |
| 4. Integrations | sokol adapter, Goose SDL3 sample, Zig/pxl demo, macOS/Windows/Linux builds | 1–2 weeks |
| 5. Hardening | CPU/RAM/size report, packer fuzz, licenses, docs | 1 week |

Total: about 7–9 weeks for one experienced engineer. The music player is the long pole, not the mixer.

---

## 12. Acceptance tests

1. **Song playback.** A real walzer example (for example `melange-fable`) plays with at least 4 tracks and 2 intensity layers. Raising intensity fades the correct tracks in, with no clicks.
2. **Loop.** Render three passes. The loop point is sample-continuous. Notes and reverb tails cross the wrap.
3. **SFX load.** 64 one-shots at once across 4 buses. Voice stealing works. No dropouts. CPU is measured.
4. **Effects.** A master lowpass at 400 Hz plus a small reverb makes the whole mix sound underwater. A sweep has no zipper noise.
5. **A/B.** The same song rendered by walzer and by `tune` has the same structure, onsets and intensity behavior. The spectral difference is documented. No unexpected missing notes.
6. **Validator.** A song using a supersaw or a convolution room fails at pack time with a clear message. No silent change.
7. **C ABI.** A Goose sample and a Zig sample both link and play. The header compiles as C99 and C++.
8. **Size.** Final wasm module under 100 KB, native delta under 150 KB, default RAM under 12 MB. Measured in CI.
9. **Threading.** A stress test pushes commands during render. No crashes, no allocations in render, no data races (run under a thread sanitizer where available).
10. **Licenses.** The shipped asset folder has a complete notice file. No unlicensed sample.

---

## 13. What was not measured

- The spike host played one sine sample through the voice pool. The effects, WAV loader, score reader and intensity path were compiled and sized, but not audibly tested. The C API in section 6 is a sketch, not an implementation.
- CPU cost per voice, per effect, and at 64 voices.
- A final link inside Goose, and a real Goose audio callback.
- Windows runtime behavior and the final sokol link.
- Linux sokol (the PulseAudio headers are missing here).
- Real song A/B against walzer renders.
- FLAC/Ogg decode cost and asset pipeline behavior.
- Android and web sokol adapters (Emscripten is not installed).

These are the next measurements. None of them is expected to change the decision. The code is small enough that the remaining work is integration and music quality, not byte counting.

---

## 14. First playback slice

The first slice is implemented. It plays two real walzer scores through a
binary score, not JSON:

```text
fixtures/smoke.music.js
  -> walzer compiler -> fixtures/smoke.score.json
  -> tools/tunepack.mjs -> fixtures/smoke.tune
  -> tune-render -> WAV

references/walzer/artifacts/servus-astra.json
  -> tools/tunepack.mjs -> fixtures/servus.tune
  -> tune-render -> WAV

fixtures/smoke.score.json + servus-astra.json
  -> tools/tunepack.mjs --bank -> fixtures/bank/smoke.tunebank + song
  -> tune_set_bank + tune_load_music -> WAV (byte-identical to inline)
```

Measured on this machine:

| Item | Result |
|---|---:|
| Smoke song | 6 tracks, 100 events, 2 intensity layers |
| Assets | 3 inline sample assets |
| Smoke loop | 418,909 frames at 48 kHz (8.727 s) |
| Smoke `.tune` | 189,006 bytes, 167,534 bytes PCM |
| Smoke `.tune`, samples in a bank | 21,472 bytes, 0 PCM |
| Bank for the smoke song | 167,662 bytes, 3 shared samples |
| `servus-astra` `.tune` | 2,827,772 bytes, 2,822,400 bytes PCM, one-shot |
| `dahoam-astra` `.tune` | 78,152 bytes, 0 PCM, 35.6 s one-shot |
| `dahoam-fable` `.tune` | 144,580 bytes, 0 PCM, 35.6 s one-shot |
| `servus-fable` `.tune` | 19,780 bytes, 0 PCM, 30 s one-shot |
| `servus-neon` `.tune` | 31,728 bytes, 0 PCM, 24 s one-shot |
| Example shared bank | 18,963,556 bytes, 37 samples for four songs |
| Core macOS arm64 `__text` | 21,888 bytes (ReleaseSmall) |
| Static archive | 69,232 bytes (ReleaseSmall) |
| Native `tune-play` | 121,016 bytes, CoreAudio backend |
| C ABI host, smoke | peak 0.8508, RMS 0.1786, 6 active voices |
| C ABI host, servus | peak 0.0693, 3 active voices at 0.53 s |
| Loop check | 20 s passes RMS 0.18208 and 0.18214; boundary step at most 1 LSB |
| Smoke intensity | RMS 0.17674 at 0.0, 0.17996 at 0.3, 0.18207 at 0.6 |
| Servus intensity | RMS 0.10407 at 0.3, 0.11594 at 0.7, 0.11594 at 0.9 |
| Servus full render | peak 0.7442, RMS 0.1159 at 0.7; no clipped samples |
| Walzer reference | peak 0.732, RMS 0.1294; 10 ms envelope correlation 0.843 |
| Dahoam render | astra peak 0.7742, RMS 0.1452; fable peak 0.8585, RMS 0.1361 |
| Walzer dahoam | astra peak 0.777, RMS 0.1426; fable peak 0.854, RMS 0.1373 |
| Dahoam envelopes | 10 ms correlation 0.984 and 0.981; RMS ratio 1.017 and 0.990 |
| Servus-fable render | peak 0.8905, RMS 0.1393 at 0.7 |
| Walzer servus-fable | RMS 0.1398; 10 ms envelope correlation 0.896; RMS ratio 0.996 |
| Servus-neon render | peak 0.8211, RMS 0.1380 at 0.7 |
| Walzer servus-neon | RMS 0.1468; 10 ms envelope correlation 0.899; RMS ratio 0.940 |
| Validator check | `servus-astra.json` packs with no errors |

The runtime has no JSON parser and no string table. The packer reads JSON at
build time. This is the answer to "binary or strings": binary for the score,
strings only in the build log. The format is in
[`docs/tune-format.md`](tune-format.md); usage is in [`README.md`](../README.md).

The slice supports sine, triangle, sawtooth, square, supersaw, pink noise,
inline mono and stereo samples, gain, pan, ADSR, low-pass and high-pass with
envelopes, a switchable ladder low-pass, a bent pitch envelope (`pcurve`), pitch
and FM envelopes, shape, chorus, one delay/room bus with a room fade, track
intensity, looping, a master compressor and soft limiter, velocity, sample
playback speed (including reverse), sample begin/end regions and loop points,
Hermite resampling, vibrato, triode saturation, phaser and tremolo. Samples can
live in the song or in one shared sample bank, so many songs store the same PCM
once. It does not yet support a 24 dB filter cascade, multiple buses or ducking,
convolution reverb, SFX banks, wavetables, distortion, bitcrush, white/brown
noise or voice handles. The packer rejects those features; it does not drop them.

The official `servus-astra.json` example now plays. It uses 25 events, 3 stereo
assets, one bus with delay and room, a master compressor, filter envelopes and
FM. Its 10 ms envelope follows the walzer reference with correlation 0.843. The
remaining gap is the room's density: this slice uses a four-comb algorithmic
room, not walzer's generated convolution impulse. Sustained low notes build up
more and short bright hits get less early energy. That is a known approximation,
not a silent drop.

The `servus-neon` example adds its ladder filter, bent pitch curve and room
fade. Its 24 s render is 0.940 of the reference RMS with a 0.899 envelope
correlation. Per track, bass is 1.02, pad 0.98, swell 0.88, bells 0.86 and
chimes 0.80. The bells stem matches its dry reference at 1.00; the pad's dry
stem is 1.19 and its 0.72 correlation likely comes from its unison-7 supersaw:
walzer starts those oscillators at random phases, this engine at zero. The short room
sends are the remaining gap.

A native `tune-play` host now feeds the engine to sokol_audio. It uses the push
model, so `tune_render` stays on the main thread and the audio backend only
consumes the ring buffer. On this Mac it opened CoreAudio at 48 kHz, pushed 2.90 s of audio in a
3 s run, stopped on `SIGINT`, stopped a short one-shot by itself and stopped a
loop on `SIGINT`. A forced 44.1 kHz device path resampled a 48 kHz file.
`zig build test` runs twenty-one checks. Sokol is the right fit here: one small header, the
platform backends already exist, and the engine stays device-free. MiniAudio is
the main alternative; it has more features such as decoding and device change
handling, but it is larger and not needed for this playback path.

## 15. Appendix: reproduce the spike

The spike source is a throwaway and is not in this repo. These are the commands that produced the numbers.

```sh
# Core static library, size build
zig build-lib -O ReleaseSmall -fstrip -static tune.zig
zig build-lib -O ReleaseSmall -fstrip -static -target x86_64-linux-gnu tune.zig
zig build-lib -O ReleaseSmall -fstrip -static -target x86_64-windows tune.zig

# Final wasm module with all exports
zig build-exe tune.zig -O ReleaseSmall -fstrip \
  -target wasm32-freestanding -fno-entry -rdynamic

# sokol_audio implementation and adapter
zig cc -O2 -g0 -c sokol_impl.c -o sokol.o
zig cc -O2 -g0 -c sokol_adapter.c -o sokol_adapter.o

# Inspect a Mach-O archive
size -m libtune.a
```

`tune.zig` imports `common.zig`, `mixer.zig`, `fx.zig`, `wav.zig` and `score.zig`. A `level.zig` constant switches the ladder steps so the compiler drops unused code at each level.

The sokol adapter:

```c
#include "sokol_audio.h"
extern void tune_render(float* out, unsigned int frames);

static void tune_stream_cb(float* buffer, int num_frames, int num_channels) {
    (void)num_channels;
    tune_render(buffer, (unsigned int)num_frames);
}

int tune_start_device(void) {
    saudio_setup(&(saudio_desc){
        .sample_rate = 48000,
        .num_channels = 2,
        .buffer_frames = 512,
        .packet_frames = 128,
        .num_packets = 8,
        .stream_cb = tune_stream_cb,
    });
    return saudio_isvalid() ? 1 : 0;
}

void tune_stop_device(void) {
    saudio_shutdown();
}
```

The spike used `sokol_audio.h` from `references/sokol_audio.h` (zlib license). The engine core used no allocator and no Zig runtime. The native static library leaves libc/libm calls (`sincosf`, `expf`, `fmod`, `memcpy`, `bzero`) for the host to link; the final wasm module is self-contained. The arena was a fixed 8 MB buffer (4 MB in the budgeted variant).
