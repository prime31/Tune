# Walzer songs

Walzer scores are compiled and packed into `.tune` files at build time. At
runtime the engine reads fixed binary records and PCM, so it does no
parsing and stores no strings.

```
song.music.js --compile-walzer.mts--> score.json --tunepack.mjs--> song.tune (+ shared .tunebank)
```

## Setup (once)

```sh
git submodule update --init vendor/walzer
(cd vendor/walzer && npm ci)
npm ci                              # the packer's Vorbis encoder
```

## One song

```sh
T=vendor/walzer/node_modules/.bin/tsx
$T tools/compile-walzer.mts my.music.js my.score.json
node tools/tunepack.mjs my.score.json my.tune                          # samples inline
node tools/tunepack.mjs my.score.json my.tune --bank music.tunebank    # samples in a shared bank
./zig-out/bin/tune-render my.tune out.wav 30 0.7 --bank music.tunebank
```

- A bank holds each sample once, as Ogg Vorbis, and many songs can read
  from it. Packing adds only the samples the bank doesn't have yet. Load the
  bank before its songs (`tune::load_song_bank`, `tune_bank_create`). It is
  decoded to PCM once, when it loads.
- Samples inside a `.tune` (no `--bank`) stay PCM16.
- The packer is the contract. It rejects any field the engine can't play, and
  names the event and the field. It never drops anything silently.

## Packing all songs

`assets/songs/` holds the 18 examples from `vendor/walzer/examples` and our
own songs from `assets/song_src/*.js`, all sharing `music.tunebank` (about
4 MB of Vorbis; 42 MB of PCM once loaded). They are generated, not committed:

```sh
node tools/pack-songs.mjs            # compiles and packs what changed; --force redoes all
```

`tools/build-ui.sh` runs it first, so a new `.js` in `assets/song_src/` shows
up in the UI on the next build. A song's name is its file name without `.js`,
and must not clash with an example.

## Checking the examples

To compare with walzer's own renderer, build it once with cargo, then run
the check:

```sh
(cd vendor/walzer && bash scripts/cargo.sh build --release --bin music-render)
zig build -Doptimize=ReleaseFast
node tools/verify-examples.mjs
```

`verify-examples` renders each song, ours included, with `tune-render` and
with walzer's `music-render`. Name songs to check only those. It compares
RMS (0.97 to 1.04) and the 10 ms envelope correlation (at least 0.99). Use
`--stems` for per-track results and `--dry` to leave out room and delay.

Every song passes: all 20 are within 0.999 to 1.022 in RMS with an envelope
correlation of 0.999 or higher, with room and delay or without. So is every
track on its own (0.993 to 1.018).

## Supported

- **Sources:** sine, triangle, sawtooth, square, pulse (`pw`, `pwrate`,
  `pwsweep`), supersaw, pink and white noise, and PCM samples (region, loop,
  speed, reverse).
- **Voice:** ADSR (linear or curved), pitch envelope, vibrato, FM, unison
  (`detune`, `spread`), `noise` mix, low-pass (SVF or ladder, `lpq`, `drive`,
  envelope, `lpdepth`/`lprate`), high-pass, `shape`, `triode`, `distort`
  (9 curves), `krush`, `transient`, chorus, phaser, tremolo, pan, `cut`
  choke groups.
- **Buses:** up to 16, each with its own delay and room (walzer's generated
  convolution room, with `roomseed`), ducking from trigger events, and timed
  changes.
- **Song:** 32 tracks with intensity thresholds, a seamless loop or a one-shot
  tail, up to 256 voices (`polyphony`; memory is allocated for what the song
  asks for).
- **Master:** gain, DC filter, compressor and soft limiter, plus live
  low-pass and high-pass.

## Known limits

- Only walzer's generated room is supported. The packer rejects the
  algorithmic room (`roomtype`) and a room from a recorded impulse response
  (`ir`).
- A room takes memory by its size: 16 bytes per frame of its impulse
  response (1.25 times `roomsize`) once per song, and again for each bus
  that uses it in each playing instance. The default 1.8 s room is 1.7 MB
  each; `krampus-fable`, with six rooms of 1.2 to 4 s on its buses, takes
  18 MB per instance.
- When all of a song's voices are busy, a stolen voice stops abruptly
  (walzer fades it over 5 ms).
- The 24 dB filter is not supported. No example uses it, and the packer
  rejects it.
- The sample licenses (MIT, Unlicense, CC0) are listed in
  `vendor/walzer/public/THIRD_PARTY_NOTICES.txt`. Ship that notice with the
  bank.
