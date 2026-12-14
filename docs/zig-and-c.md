# Using tune from Zig or C

## Zig

`build.zig.zon` makes the repo a Zig package, and `build.zig` exports the module `tune`, rooted at
`src/lib.zig`. The module brings libc, the vendored C and the system libraries, so the dependency needs no
setup of its own. It exposes `tune` (the song core) and `audio` (the engine).

```zig
// build.zig.zon: .dependencies = .{ .tune = .{ .path = "../Tune" } },
// build.zig:
const dep = b.dependency("tune", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("tune", dep.module("tune"));
```

```zig
const audio = @import("tune").audio;

const rate = try audio.device.open(.{});              // sokol_audio
const engine = try audio.Engine.create(allocator, .{ .sample_rate = rate });
defer engine.destroy();
audio.device.attach(engine);
defer audio.device.close();

const shot = try engine.loadOgg(bytes, .{});
_ = engine.play(shot, .{ .bus = .sfx, .pan = -0.3 });
// every frame:
engine.update();
```

- The `Engine` methods mirror the Goose API. See `src/audio/engine.zig` for
  sounds, voices, buses, effects and songs, and `audio.Cues` in
  `src/audio/cues.zig` for cues.
- Positions (3D, right-handed, listener facing -Z with +Y up by default):
  `engine.setListener(.{ .position = p, .forward = f, .up = u })`, then play
  with `.position = .{ x, y, z }` (and `.near`, `.far`) and move a voice with
  `engine.setPosition(voice, .{ x, y, z })`. `engine.setDistances(near, far)`
  sets the defaults.
- Music: `var music = audio.Music.init(engine);` then `music.play(song, .{})`
  crossfades from whatever was playing (`src/audio/music.zig`).
- Without a device, call `engine.render(stereo_f32)` yourself. The tests do
  this (`src/audio/tests.zig`).
- `src/cli/play.zig` is a complete small player.

## C

`include/tune.h` is the song core's C API. It has no device: create a
`Tune`, load a song, and call `tune_render` or `tune_render_add` from your
audio callback. `examples/host.c` is a complete example.

A song packed with `--bank` needs its sample bank first. Creating the bank
decodes it, so the file bytes may be freed at once. One bank serves any
number of `Tune`s and must outlive them:

```c
const char* error = NULL;
TuneBank* bank = tune_bank_create(bytes, size, &error);   // NULL on failure, error says why
tune_set_bank(tune, bank);                                // NULL clears it
tune_load_music(tune, song, song_size);
...
tune_destroy(tune);
tune_bank_destroy(bank);
```

```sh
zig build lib
cc -Iinclude examples/host.c zig-out/lib/libtune.a -framework AudioToolbox -lm
```

The audio engine's C ABI is the `tune_audio_*` symbols in
`src/goose/audio_api.zig`. They are meant for Goose and have no header:
options structs cross by value in Goose's packed layout.

## How the engine works

- **Threads.** The device callback mixes on the audio thread. The game thread
  sends commands through a lock-free ring and receives "voice ended" events
  back. The audio thread never allocates, locks or frees. Memory that a voice
  used is freed on the game thread in `update()`.
- **Sources.** Decoded PCM is read at a fractional position. Streams, sfxr
  and songs generate frames into a small feed. Every source goes through one
  resampler, with rate = file rate × voice pitch × bus pitch × master pitch.
- **Mixing.** Gains ramp over 256-frame blocks, and fades run per frame. The
  master ends in a soft limiter that leaves the signal untouched below 0.8.
- **Positions.** Each block, a positional voice's distance and side from the
  listener are folded into its target gains (`src/audio/spatial.zig`), so
  motion ramps like any other gain change. The gain is 1 within `near`, then
  `(1 - t)^2` with `t = (d - near) / (far - near)`, and 0 from `far`. The
  pan is the offset along the listener's right (`forward × up`) over
  `max(d, near)`, added to the voice's own. Listener and position changes
  travel through the command ring.
- **Songs.** A song voice is its own song-core instance with its own Walzer
  buses (delay, room, ducking, timed changes). Its memory is allocated when
  it starts, sized to what the song uses (2 to 18 MB per example song, nearly
  all of it the rooms).
- **Rooms.** A room is a convolution with walzer's generated impulse
  response. `loadSong` prepares the responses of a song's rooms on the game
  thread (2 to 13 ms and 1.5 to 8 MB per example song), and every voice of
  the song reads them. A sounding room costs about 0.4% of a core; a silent
  one nothing.
- **Sample banks.** A bank's samples are Ogg Vorbis in the file. They are
  decoded to PCM once, when the bank loads on the game thread, and every
  song voice reads that one copy. The audio thread never decodes them.

## Building

| Command | Result |
|---|---|
| `zig build` | `libtune.a`, `tune-render`, `tune-play` |
| `zig build lib` | the library only (what CMake and Goose run) |
| `zig build test` | every Zig test |
| `zig build lib -Dtarget=aarch64-ios` | iOS device (`aarch64-ios-simulator` for the simulator). The SDK comes from `xcrun`, or set `-Dios-sdk=PATH`. |
| `-Ddevice=false` | a library with no sokol_audio, for other targets |

Link with AudioToolbox on macOS, and AudioToolbox, AVFoundation and
Foundation on iOS. The CMake target (`tune`) adds these itself.
