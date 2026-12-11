# tune

A small, device-free music player for walzer songs.

**Status: the first playback slice.** It plays the official `servus-astra`
score, not only the smoke fixture, through a packed binary. It has no JSON
parser and no string table at runtime. A real-time `tune-play` host uses
sokol_audio to send the engine to the speakers. The project root is also a
Goose package: `tune.goose` exposes the core and `host.goose` exposes a
ready-made sokol_audio device host. `tune-ui` is a Goose window for manual
testing of playback, intensity and master filters.

## Decision: binary at build time, no strings at runtime

Walzer's Score v2 JSON is a build artifact. `tools/tunepack.mjs` reads it and
writes a versioned `.tune` binary. The runtime reads fixed-width little-endian
fields and PCM. Song titles, track names and asset IDs appear in the packer
output, where a human reads them.

That is the right split:

- The audio thread never allocates, parses or looks up a name.
- The packer validates once. The runtime cannot see an unsupported control.
- A version number fails a mismatch at load instead of changing the song.
- The binary is smaller than the JSON for the same PCM. The smoke score is
  189,006 bytes; 167,534 of that is PCM.
- Many songs can share one copy of the samples, so 100 songs do not hold 100
  copies of the same PCM.

The full layout is in [docs/tune-format.md](docs/tune-format.md).

## Pipeline

The walzer compiler is a build dependency. Install it once:

```sh
(cd references/walzer && npm ci)
```

Compile a song to Score v2 JSON, pack it, build, and render a WAV:

```sh
references/walzer/node_modules/.bin/tsx tools/compile-walzer.mts \
  fixtures/smoke.music.js fixtures/smoke.score.json
node tools/tunepack.mjs fixtures/smoke.score.json fixtures/smoke.tune
zig build -Doptimize=ReleaseSmall
./zig-out/bin/tune-render fixtures/smoke.tune /tmp/smoke.wav 10 0.7
```

For an existing Score v2 JSON, skip the compiler:

```sh
node tools/tunepack.mjs references/walzer/artifacts/servus-astra.json \
  fixtures/servus.tune
./zig-out/bin/tune-render fixtures/servus.tune /tmp/servus.wav 27 0.7
```

`tune-render <song.tune> <out.wav> [seconds] [intensity] [--bank <bank>]`
writes 48 kHz stereo PCM16. The default length is two loop passes, or the song
plus its tail for a one-shot. The optional seconds argument overrides it. This
is the offline export and test path.

### Many songs, one copy of the samples

Songs that use the same samples can leave the PCM out and share one bank:

```sh
node tools/tunepack.mjs fixtures/smoke.score.json fixtures/bank/smoke.tune \
  --bank fixtures/bank/smoke.tunebank
./zig-out/bin/tune-render fixtures/bank/smoke.tune /tmp/smoke.wav 10 0.7 \
  --bank fixtures/bank/smoke.tunebank
```

The bank is written once and grows only with samples it does not hold yet. A
song packed this way is a few kilobytes: the smoke song is 21,472 bytes instead
of 189,006. Load the bank before the song with `tune_set_bank` in C,
`tune::set_bank` in Goose, or `tune::host_set_bank` for the device host. A
banked song fails with a clear error if its bank is missing or does not match.

For a whole song set, pack each score into the same bank:

```sh
for score in scores/*.score.json; do
  node tools/tunepack.mjs "$score" "${score%.score.json}.tune" --bank music.tunebank
done
```

The four example songs that use samples share one 19.0 MB bank; `servus.tune`
stays inline at 2,827,972 bytes. Setting or clearing a bank unloads the current
song, so nothing keeps reading bytes that went away.

Play the song through the audio device:

```sh
./zig-out/bin/tune-play fixtures/servus.tune 0.7
```

`Ctrl+C` stops a loop. A one-shot song exits after its tail. The player asks
sokol_audio for the file's sample rate; if the device gives a different rate,
it uses a small linear resampler so pitch and duration stay correct. It builds
on the host OS; cross-builds build the device-free library and skip the host
player.

## Use in another Goose app

The repository root is the package. A Goose app next to this folder can import
it directly; no copy of the Zig source and no separate `zig build` is needed:

```goose
import tune from "../audio_engine";
import tune.host;  // optional ready-made sokol_audio device host

fn main() {
    let engine = tune::create(48000);
    guard engine != 0 else { return; }
    defer tune::destroy(engine);
    // load a packed .tune blob, then render from an audio callback:
    // tune::load(engine, data);
    // tune::render(engine, stereo_frames);
}
```

`tune.goose` exposes create/destroy, load/reset, sample bank, intensity, master filters,
`render` and `render_add`, active voices, finished state, sample rate, loop and
tail frames, looping state, duration, and error text. `load` copies the song
bytes, so a local `read_file` buffer can be freed after it returns;
`load_zero_copy` keeps the C ABI's lifetime contract. Handles are opaque `u64`
tokens; `0` means creation failed. `render` and `render_add` take interleaved
stereo `f32` slices and allocate nothing.

`host.goose` owns one 48 kHz sokol_audio device, resamples files from other
rates, and adds play/pause/stop/restart, volume, level meters, `host_set_bank`
and an error copy. Use it for a quick app; use the core render path when your game already
owns an audio device.

The package sidecar `tune.build` names the CMake target. CMake is needed because
the core is Zig; a plain `c_sources` list cannot compile it or link its archive
portably. `CMakeLists.txt` invokes `zig build-lib` for `src/tune.zig`, compiles
the C Goose wrappers, and exposes the `tune` INTERFACE target. Goose builds this
native part the first time an app imports the package, and links the target's
full closure. The `ui/tune_ui.build` sidecar also sets the UI executable's
output path, so the UI build needs no separate copy step.

## Manual test UI

`tune-ui` is a Goose app that imports the `tune` package and its `tune.host`
module. It uses Goose's built-in `ui` module (Nuklear; this Goose tree does not
have an ImGui module), lists the `.tune` files in `fixtures/` and
`fixtures/examples/`, loads a path, and changes values while the song plays. It sizes the ui from the screen's pixels at
open, so on a Retina display the text and controls keep the physical size they
would have on a normal display instead of drawing at half of it.

```sh
./tools/build-ui.sh
./zig-out/bin/tune-ui
```

The build script uses the project root's package. It looks for `goose` on
`PATH`, then at `/Users/mikedesaro/goose/build/goose`; set `GOOSE=/path/to/goose`
to choose a compiler. The UI has play, pause, stop, restart, intensity, master volume,
master low-pass and high-pass controls, plus state, active voices, peak/RMS and
sample-rate readouts. The low-pass at 20 kHz and the high-pass at 0 Hz are open.
Filters are live, so a host can change them without reloading the song. A song
with a `.tunebank` of its own name, or a `music.tunebank` in its folder, loads
its samples from that bank first.

For a smoke run without clicking, `--frames 120 --play` plays for about two
seconds, saves `/tmp/tune_ui.png` and prints the final state. `--song PATH`
loads another song first. A `.tunebank` with the same name beside the song is
loaded with it, so `--song fixtures/bank/smoke.tune` plays a banked song.

Build and try the C ABI:

```sh
cc -std=c99 -Iinclude tests/host.c zig-out/lib/libtune.a -lm -o /tmp/tune-host
/tmp/tune-host fixtures/smoke.tune
```

A ReleaseSmall build of the core is 21,888 bytes of macOS arm64 `__text` and a
69,232-byte static archive. The native `tune-play` binary is 121,016 bytes and
contains the CoreAudio backend. It links libc/libm for `sin`, `exp` and `pow`.
Cross-builds of the library work for Linux aarch64, Windows x86_64 and wasm32;
the hosted WAV CLI is skipped for wasm.

## Supported subset

The packer is the contract. It fails with the event, track and control name
when a song asks for something this slice cannot play.

| Area | Supported |
|---|---|
| Sources | `sine`, `triangle`, `sawtooth`, `square`, `supersaw`, pink noise, mono/stereo PCM samples, inline or from a shared bank |
| Waves | gain, velocity, pan, ADSR, 12 dB state-variable (1 dB resonance) or ladder low-pass, two-pole high-pass, filter envelope, unison, detune, spread, shape, triode, chorus, phaser, tremolo |
| Pitch/FM | pitch ADSR with anchor and `pcurve`, vibrato; sine FM with its own ADSR |
| Samples | root note, gated playback, playback speed (negative plays backward), begin/end region, loop points, Hermite interpolation, gain, velocity, pan (stereo gain-compensated), filters, room/delay sends |
| Music | 32 tracks, intensity and gain, seamless loop, one-shot tail, 64 voices |
| Bus | exactly one: delay, a small Freeverb-style room and a room fade |
| Master | gain, DC high-pass, compressor, soft limiter, live one-pole low-pass and high-pass |
| Host | `tune-play` and the Goose `tune.host` module use sokol_audio; `tune-ui` uses Goose's `ui`. CoreAudio was built and run here. |
| Not yet | a 24 dB filter, multiple buses and ducking, convolution reverb, wavetables, white/brown noise, SFX banks, voice handles |

The packer rejects unsupported fields instead of dropping them. It also
rejects a second bus, unknown waves, the `24db` filter type and controls
outside this table.

## Checks

- `servus-astra` packs with no errors: 25 events, 3 stereo assets, one bus.
- Its 19.2 s one-shot render at intensity 0.7 has peak 0.7442, RMS 0.1160 and
  no clipped samples. Walzer's own render has peak 0.732, RMS 0.1294. The
  10 ms RMS envelopes correlate at 0.843, and the level is 0.896 of the
  reference. The dry stems match at 1.01, so the gap is the room: walzer's
  generated impulse is dense, the comb tank is not.
- The smoke 20 s loop has RMS 0.18208 in the first pass and 0.18214 in the
  second; no sample step at the loop boundary is above 1 LSB.
- Smoke intensity gives RMS 0.17674 at 0.0, 0.17996 at 0.3 and 0.18207 at 0.6.
  Servus gives 0.10407 at 0.3 and 0.11594 at 0.7; its highest layer is fully in
  above 0.6, so 0.9 is the same as 0.7.
- The C ABI host reports peak 0.8508, RMS 0.1786 and 6 active voices on smoke.
- `dahoam-astra` and `dahoam-fable` pack with velocity, playback speed,
  vibrato and triode. A 36 s render of each is peak 0.7742 and 0.8585. Against
  walzer's native renderer the 10 ms envelopes correlate 0.984 and 0.981, and
  the RMS is 1.017 and 0.990 of the reference; both play in the UI with 5 and
  6 voices.
- `servus-fable` packs with phaser, tremolo, sample loops, reverse playback,
  pink noise and shape on samples: 5 tracks, 91 events, 10 assets and
  1,440,000 frames one-shot. The file is 19,780 bytes with its samples in the
  shared bank. Its 30 s render at 0.7 is peak 0.8905, RMS 0.1393. Against
  walzer it is 0.996 of the reference RMS and the 10 ms envelopes correlate
  0.896. Per track: swell 0.90, pad 0.87, boom 1.18, glass 0.83, bells 0.80.
  The boom is a sustained low sine plus gong, so the comb room builds up more
  than walzer's dense impulse; the short bell hits get less early energy.
- `servus-neon` packs with a ladder filter, a bent pitch envelope, a room fade
  and unison on a sine: 5 tracks, 146 events, 19 assets, 24 s one-shot. The
  file is 31,728 bytes with its samples in the shared bank. Its 24 s render at
  0.7 is peak 0.8211, RMS 0.1380. Against walzer the 10 ms envelopes correlate
  0.899 and the RMS is 0.940 of the reference. Per track: bass 1.02, pad 0.98,
  swell 0.88, bells 0.86, chimes 0.80. The bells stem matches its dry reference
  at 1.00, so the short room sends are the gap. The pad's 0.72 correlation is
  likely its unison-7 supersaw: walzer starts those oscillators at random
  phases, this engine at zero.
- The UI lists `fixtures/` and `fixtures/examples/`: six songs in total. The
  four sample-based examples share one 19.0 MB bank and are 78,152, 144,580,
  19,780 and 31,728 bytes; `servus.tune` is inline.
- `tune-play` opened CoreAudio at 48 kHz and played `servus-astra`; a 3 s run
  pushed 2.90 s of audio and stopped on `SIGINT`. A short one-shot stopped by
  itself at 1.54 s, and a loop stopped on `SIGINT` after 1.96 s. A forced
  44.1 kHz device path resampled a 48 kHz file and pushed 1.53 s of audio for a
  1.50 s file.
- `goose build ui/tune_ui.goose` builds the UI through the package CMake
  target. A `--frames 120 --play` run rendered 120 frames, reported `playing`,
  3 active voices and peak 0.133, and saved its screenshot.
- `goose build tests/tune_goose_smoke.goose` and a run of it exercise the Goose
  core API: load (including reuse of the caller's bytes), intensity, filters,
  render, metadata, reset and render_add. It reported rate 48000, 8 voices and
  a non-zero peak.
- `goose build tests/tune_goose_host_smoke.goose` and a run of it exercise the
  host load, play, pause, resume, restart and stop controls. It reported 48000
  Hz for the file and device on this machine.
- A filtered 27 s render of `servus-astra` changes the output: open RMS
  0.0994, low-pass 800 Hz 0.0850, high-pass 300 Hz 0.0704.
- `zig build test` runs twenty-one checks: ADSR timing, soft-limiter
  transparency, the initial finished state, the finish transition, header
  rejection, sample playback speed, a looped sample that outlives its end, a
  room that rings after its voice ends, the triode curve, whether triode
  changes a voice, the two-pole high-pass response, and six sample bank checks
  (shared PCM, missing bank, stale bank, reset, clear-bank unload, and banked
  PCM rejection).
- The C99 and C++ headers compile, and `include/tune.h` exports seventeen
  public functions, including `tune_set_bank` and `tune_clear_bank`. `include/goose_tune.h` and `include/goose_host.h` add the Goose
  wrappers.
- A banked smoke song is 21,472 bytes. It renders byte-identical audio to the
  189,006-byte inline song. Without its bank the load fails with `song needs a
  sample bank`.
- `goose build tests/tune_goose_bank_smoke.goose` and a run of it load a
  167,662-byte bank and a 21,472-byte song, render a non-zero peak, and load the
  same song through the host.
- The loader rejects a non-`.tune` blob with `not a tune v6 file`.

The room is a four-comb Freeverb tank, not walzer's generated convolution
impulse. Its tail length and level are in the right range, but the density is
not. Sustained low notes build up more (the `servus-fable` boom is 1.18) and
short bright hits get less early energy (bells 0.80, glass 0.83). A convolution
room would close this, but it needs FFT code and seconds of RAM.

## Files

- `src/tune.zig`: engine, scheduler, voices, effects, C ABI.
- `src/main.zig`: offline WAV renderer.
- `src/play.c`: real-time player and sokol_audio host.
- `tune.goose`: the Goose package API (import `tune from "../audio_engine"`).
- `host.goose`: optional sokol_audio device host for Goose apps.
- `tune.build`, `CMakeLists.txt`: package native build; the target is `tune`.
- `include/goose_tune.h`, `src/goose_tune.c`: `u64` handle wrappers for the core.
- `include/goose_host.h`, `src/goose_host.c`: sokol_audio host wrappers.
- `tests/tune_goose_smoke.goose`: Goose-side core API smoke test.
- `tests/tune_goose_host_smoke.goose`: Goose-side host control smoke test.
- `tests/tune_goose_bank_smoke.goose`: Goose-side shared sample bank test.
- `fixtures/bank/`: one bank and the smoke song packed to use it.
- `fixtures/examples/`: `dahoam-astra`, `dahoam-fable`, `servus-fable` and their shared bank.
- `ui/tune_ui.goose`: manual-test window on Goose's `ui` and `tune.host`.
- `ui/tune_ui.build`: puts the UI executable in `zig-out/bin`.
- `tools/build-ui.sh`: builds `zig-out/bin/tune-ui` through `goose build`.
- `tools/compile-walzer.mts`: walzer compiler wrapper, build time only.
- `tools/tunepack.mjs`: Score v2 JSON to `.tune`, build time only.
- `include/tune.h`: public C header.
- `references/sokol_audio.h`: the zlib/libpng single-header audio backend.
- `fixtures/`: the smoke song, its compiled score and packed binary.
- `docs/audio-engine-evaluation.md`: the design and measured size work.
- `docs/tune-format.md`: the binary contract.
