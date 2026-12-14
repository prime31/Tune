# tune

Game audio in Zig with a C API for use from other languages. Includes a Goose wrapper as an example.
It plays [Walzer](https://dominikscholz.github.io/walzer/) songs, Ogg files and sfxr effects through
buses with effects, and adds cues for game events. Device output uses sokol_audio. It runs on desktop
and iOS. This code took an old Zig audio lib and used AI to update it to the latest zig and add Walzer
support. Instead of using Walzer files directly this lib includes a build step that converts them
into a custom binary format to avoid JSON parsing at runtime.

## Layout

| Path | What |
|---|---|
| `src/song/` | Song core: plays packed Walzer songs (`.tune`). It owns no device and does no runtime parsing. |
| `src/audio/` | Audio engine: sounds, voices, buses, effects, cues, device |
| `src/goose/` | The C ABI that the Goose files bind, and the few bindings that are not public API (`tune_c::`, `walzer_c::`) |
| `src/cli/` | `tune-render` (song to WAV) and `tune-play` (play on the device) |
| `build.zig`, `build.zig.zon` | The Zig package: the module `tune` that another project imports, and the build steps |
| `tune.goose`, `walzer.goose` | Goose package, all in namespace `tune`: the audio engine, and the device-free Walzer song core |
| `include/tune.h` | C header for the song core |
| `assets/song_src/` | Our own Walzer songs (`*.js`), packed with the examples |
| `assets/songs/` | Every song packed, with their shared `music.tunebank`. Generated, not committed. |
| `assets/sounds/` | Ogg files for tests and the UI |
| `examples/` | `tune_ui/` (Goose manual-test app) and `host.c` (C ABI) |
| `tests/` | Goose smoke tests and test fixtures. The Zig tests live next to their code. |
| `tools/` | Score packer, song packing and checks, UI build. `package.json` at the root holds their one npm dependency. |
| `vendor/` | `stb_vorbis.c`, `sokol_audio.h`, and the `walzer` submodule (used only by the tools) |


![Demo Application](docs/goose-ui.png)

## Quick start

```sh
git submodule update --init && (cd vendor/walzer && npm ci)
npm ci                           # the packer's Vorbis encoder
node tools/pack-songs.mjs        # generate assets/songs/ (about 10 s the first time)
zig build                        # libtune.a, tune-render, tune-play
zig build test                   # all Zig tests
./zig-out/bin/tune-play assets/songs/kanal-neon.tune --bank assets/songs/music.tunebank
./zig-out/bin/tune-play assets/sounds/drum_loop.ogg --loop
./tools/build-ui.sh && ./zig-out/bin/tune-ui
```

Run commands from the repo root. Zig 0.17 is required. The UI also needs the
Goose compiler (set `GOOSE=/path/to/goose`).

## Use as a Zig dependency

The repo is a Zig package that exports one module, `tune`. It gives `tune.tune` (the song core) and `tune.audio`
(the engine), with libc, the vendored C and the system libraries already set up.

```zig
// build.zig.zon
.dependencies = .{ .tune = .{ .path = "../Tune" } },   // or .url and .hash

// build.zig
const dep = b.dependency("tune", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("tune", dep.module("tune"));
```

```zig
const audio = @import("tune").audio;
```

Pass `.device = false` to `b.dependency` for a build without sokol_audio. The package keeps `tune.goose`,
`walzer.goose` and `CMakeLists.txt`, so the Goose and CMake users build from the same source.

## Future work

- Pool the chorus delay lines by how many chorus voices actually overlap.
  Each of the 64 voice slots now gets its own, up to 512 KB per song that
  uses chorus.

## Docs

- [docs/audio-graph.png](docs/audio-graph.png): diagram of how the parts fit together
- [docs/goose.md](docs/goose.md): use it from a Goose game
- [docs/zig-and-c.md](docs/zig-and-c.md): use it from Zig or C, and how the engine works
- [docs/songs.md](docs/songs.md): make, pack and check Walzer songs
- [docs/tune-format.md](docs/tune-format.md): the `.tune` binary format
