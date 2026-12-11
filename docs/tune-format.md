# `.tune` format, version 6

A `.tune` file is one little-endian binary blob. It contains the score tables,
the bus and master settings, and (by default) all PCM. The runtime holds the
blob for the life of the engine; this slice does not copy it.

A song may instead store no PCM and read its samples from a shared sample bank
(`.tunebank`, "Sample banks" below). Then 100 songs that use the same samples
store those samples once, and each song is a few kilobytes.

The packer writes it; the engine only reads it. All offsets are from the start
of the file. Counts and offsets are checked before the engine touches the PCM.

## Why binary

- No JSON parser in the runtime.
- No allocation or string lookup in `tune_render`.
- Fixed event size: the scheduler reads one 212-byte record.
- One versioned contract instead of Walzer's full control surface.
- The packer rejects unsupported sources and controls. A song cannot lose a
  feature at play time.

Strings are a build-time concern. The file has no title, track name or asset
name. Those appear in the packer output, which is where a human reads them.
The engine's error strings are fixed C strings, not file data.

## Header, 128 bytes

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | magic `TUNE` |
| 4 | 2 | version, `6` |
| 6 | 2 | header size, `128` |
| 8 | 4 | sample rate |
| 12 | 4 | loop length in frames |
| 16 | 4 | tail length in frames |
| 20 | 2 | track count |
| 22 | 2 | flags: bit 0 loop, bit 1 soft limiter, bit 2 compressor, bit 3 samples are in a bank |
| 24 | 4 | event count |
| 28 | 2 | asset count |
| 30 | 2 | maximum voices |
| 32 | 4 | PCM offset |
| 36 | 4 | PCM bytes |
| 40 | 4 | track table offset |
| 44 | 4 | event table offset |
| 48 | 4 | asset table offset |
| 52 | 4 | total file size |
| 56 | 4 | master gain, f32 |
| 60 | 4 | master DC high-pass, Hz, f32 |
| 64 | 4 | master ceiling, dB, f32 |
| 68 | 4 | compressor threshold, dB, f32 |
| 72 | 4 | compressor ratio, f32 |
| 76 | 4 | compressor knee, dB, f32 |
| 80 | 4 | compressor attack, seconds, f32 |
| 84 | 4 | compressor release, seconds, f32 |
| 88 | 4 | compressor makeup, dB, f32 |
| 92 | 4 | bus delay time, seconds, f32 |
| 96 | 4 | bus delay feedback, f32 |
| 100 | 4 | bus room size, RT60 seconds, f32 |
| 104 | 4 | bus room low-pass, Hz, f32 |
| 108 | 4 | bus room damping, Hz, f32 |
| 112 | 4 | bus room pre-delay, seconds, f32 |
| 116 | 4 | bus room fade, seconds, f32; 0 is off |
| 120 | 8 | reserved, `0` |

Limits in this slice: 32 tracks, 256 assets, 100,000 events, 64 voices, 8–192
kHz. The engine must use the same sample rate as the file. A mismatch fails at
load. A one-shot file has `loop = 0` and a non-zero tail length. The tail is
rendered after the last event, and `tune_render` writes silence after it.

## Track table, 8 bytes each

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | intensity threshold, f32, 0 means always on |
| 4 | 4 | track gain, f32 |

The intensity rule is walzer's:

```text
x = clamp((intensity - threshold + 0.12) / 0.24, 0, 1)
gain = track_gain * (threshold == 0 ? 1 : x*x*(3 - 2*x))
```

The runtime smooths this gain over about 20 ms.

## Event table, 212 bytes each

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | start frame in the loop |
| 4 | 4 | gate length in frames |
| 8 | 2 | track index |
| 10 | 1 | source kind |
| 11 | 1 | flags: bit 0 gated |
| 12 | 4 | note, f32, MIDI; `-1` means no pitch |
| 16 | 4 | gain, f32 |
| 20 | 4 | pan, f32, `-1` left, `0` center, `1` right |
| 24 | 4 | attack, seconds |
| 28 | 4 | decay, seconds |
| 32 | 4 | sustain, 0–1 |
| 36 | 4 | release, seconds |
| 40 | 4 | low-pass cutoff, Hz; not set means off, and a set `0` is rejected |
| 44 | 4 | high-pass cutoff, Hz; `0` off |
| 48 | 4 | low-pass envelope depth, octaves, 0–8 |
| 52 | 4 | low-pass attack, seconds |
| 56 | 4 | low-pass decay, seconds |
| 60 | 4 | low-pass sustain, 0–1 |
| 64 | 4 | low-pass release, seconds |
| 68 | 4 | FM amount, f32 |
| 72 | 4 | FM ratio, f32 |
| 76 | 4 | FM attack, seconds |
| 80 | 4 | FM decay, seconds |
| 84 | 4 | FM sustain, 0–1 |
| 88 | 4 | FM release, seconds |
| 92 | 4 | pitch envelope depth, semitones |
| 96 | 4 | pitch attack, seconds |
| 100 | 4 | pitch decay, seconds |
| 104 | 4 | pitch sustain, 0–1 |
| 108 | 4 | pitch release, seconds |
| 112 | 4 | shape, 0–1 |
| 116 | 4 | chorus send, 0–1 |
| 120 | 4 | room send, 0–1 |
| 124 | 4 | delay send, 0–1 |
| 128 | 2 | asset index for samples, `0xffff` otherwise |
| 130 | 1 | unison voices, 1–8 |
| 131 | 1 | reserved, `0` |
| 132 | 4 | detune, 0–2 |
| 136 | 4 | stereo spread, 0–1 |
| 140 | 4 | sample root note, f32 |
| 144 | 4 | pitch envelope anchor, 0–1 |
| 148 | 4 | sample playback speed, 1 is as recorded; 0.05–32 |
| 152 | 4 | vibrato speed, Hz; `0` off |
| 156 | 4 | vibrato depth, semitones |
| 160 | 4 | triode saturation amount, 0–10; `0` off |
| 164 | 4 | sample begin, fraction of the asset, 0–1 |
| 168 | 4 | sample end, fraction of the asset, 0–1 |
| 172 | 4 | sample loop start, seconds from the asset start; 0 off |
| 176 | 4 | sample loop end, seconds |
| 180 | 4 | phaser center, Hz (default 1000); the rate switches it on |
| 184 | 4 | phaser rate, Hz; 0 off |
| 188 | 4 | phaser depth, 0–1 |
| 192 | 4 | phaser sweep, Hz |
| 196 | 4 | tremolo rate, Hz; 0 off |
| 200 | 4 | tremolo depth, 0–2 |
| 204 | 1 | filter type: 0 = 12 dB state-variable, 1 = ladder |
| 205 | 3 | reserved, `0` |
| 208 | 4 | pitch envelope curve: 0 = straight, 1 = bent |

The pitch multiplier is `2^((pitch_env * (env - anchor)) / 12)`, where
`pitch_env` is the event's depth in semitones and `env` is the pitch ADSR.
With `pcurve` on, each segment of that envelope bends as `1 - e^(-5x)`, as in
walzer. Walzer's pitch defaults apply: a lone `penv` scoops in over 0.2 s, and
an event that sets another pitch field takes a zero attack and decay. A zero
length is valid.
Vibrato adds `depth * sin(2*pi*phase)` semitones to that, with the phase
advancing at its speed. Sample speed is a plain multiplier on the read step.
Triode is walzer's tube curve:
`y = tanh(g*x)` above zero and `g*x / (1 + g*|x|/2)` below, over `sqrt(g)`,
with `g = 1 + 4*amount`.

A sample plays the region `begin` to `end`, resampled with four-point Hermite
interpolation. A loop start and end in seconds wrap inside the region, and a
negative speed plays the region backward with no loop. The phaser is the
four-stage all-pass of walzer with a sine LFO, and the tremolo is a sine gain
shape from 1 down to `1 - depth`.

Source kinds:

```text
0 sine, 1 triangle, 2 sawtooth, 3 square, 4 supersaw, 5 sample, 6 pink noise
```

Oscillators peak at 0.3 before gain, as in walzer; sawtooth and square are
scaled by `0.3/1.17898` for the Gibbs overshoot of a band-limited wave, and
pink noise is 0.468 of white. Samples play at their recorded level.

Voice low-pass and high-pass are two-pole state-variable filters, one per
channel, as in walzer. The Q is 1 dB of resonance (`10^(1/20)`). A voice can
switch its low-pass to a four-pole ladder instead; the high-pass stays
state-variable. The ladder uses walzer's default 1 dB of resonance. The filter envelope
multiplies the cutoff by `2^(lp_env * env)`, and the coefficients update every
16 frames. The low-pass runs before the high-pass. Walzer's 24 dB cascade is
not in this slice; the packer rejects it.

## Asset table, 32 bytes each

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | sample rate |
| 4 | 4 | frames |
| 8 | 2 | channels, 1 or 2 |
| 10 | 1 | flags: bit 0 PCM is in the sample bank |
| 11 | 1 | reserved, `0` |
| 12 | 4 | PCM offset: in the file's PCM block, or in the bank's |
| 16 | 4 | PCM bytes |
| 20 | 4 | content id: FNV-1a (32-bit) of the PCM bytes |
| 24 | 8 | reserved, `0` |

PCM is interleaved signed 16-bit. Mono is one value per frame; stereo is left
then right. The sample is converted to the engine rate with four-point Hermite
interpolation. Pitch is `2^((note - root) / 12)`. Wavetables are not in this
slice.

## Sample banks

A `.tunebank` file holds the PCM of many songs once. The packer writes it:

```sh
node tools/tunepack.mjs song.score.json song.tune --bank shared.tunebank
```

Each song packed this way sets header flag bit 3, has `pcm_bytes = 0`, and
points every asset at the bank with flag bit 0. The packer adds a sample only
if the bank does not hold those bytes yet, and appends, so songs packed
earlier keep their offsets. The content id lets the engine reject a song
packed against a different bank instead of playing noise.

Load the bank once, before the songs:

```c
tune_set_bank(tune, bank_bytes, bank_size);
tune_load_music(tune, song_bytes, song_size);
```

The bank bytes must stay alive while a song that uses them plays. The bank is
kept across `tune_reset` and `tune_load_music`. Setting or clearing the bank
unloads the loaded song, so no voice can point into bytes that moved or are
gone. A song with header flag bit 3 must have no PCM of its own; one that has
both fails with `banked song carries PCM of its own`.

### Bank header, 32 bytes

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | magic `TUNB` |
| 4 | 2 | version, `1` |
| 6 | 2 | header size, `32` |
| 8 | 4 | sample count |
| 12 | 4 | asset table offset |
| 16 | 4 | PCM offset |
| 20 | 4 | PCM bytes |
| 24 | 4 | total file size |
| 28 | 4 | reserved, `0` |

### Bank asset record, 32 bytes each

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | sample rate |
| 4 | 4 | frames |
| 8 | 2 | channels, 1 or 2 |
| 10 | 2 | reserved, `0` |
| 12 | 4 | PCM offset, relative to the bank's PCM block |
| 16 | 4 | PCM bytes |
| 20 | 4 | content id, as in the song |
| 24 | 8 | reserved, `0` |

A song asset that reads the bank must match one bank record in sample rate,
frames, channels, offset, size and content id. Otherwise the load fails with
`sample bank does not match the song`. A song that needs a bank and has none
fails with `song needs a sample bank: set one before loading`.

## Effects

There is one music bus. Each voice has independent room and delay sends. The
bus delay is a feedback delay line. The room is a four-comb Freeverb-style tank
with two allpasses, pre-delay, damping and a low-pass; the comb feedback gives
it a 5–7 s tail at 48 kHz, the file rate. It is not walzer's generated
convolution impulse. `roomdim` is a damping frequency; the tank uses a cutoff
four times higher to match the darker reference impulse. A bus that omits its
room fields packs walzer's defaults: 1.8 s, 15 kHz, 1 kHz damping and a 0.1 s
fade. The bus `roomfade` shapes each voice's room send with a cosine rise, like
the fade-in of walzer's generated impulse. The per-voice chorus is a short modulated delay.

The master stage applies gain, a DC high-pass, an optional compressor and an
optional soft limiter. The soft limiter is transparent below half the ceiling.

## Validation

`tools/tunepack.mjs` fails on:

- a version other than 6;
- wavetables or unknown waves;
- a sample speed between -0.05 and 0.05;
- an explicit `lpf` of 0, which would be silent in walzer;
- a negative low-pass envelope depth;
- a sample loop that is not `[start, end]` in seconds, or ends before it starts;
- a phaser depth or tremolo depth outside its range;
- any control outside the supported set, including the `24db` filter type;
- more than one bus, ducking, or an unknown bus field;
- a sample with wave-only controls, or ADSR on an ungated sample;
- a track or asset index outside its table;
- unsorted events, bad times, start frames at the loop end, or bad gates.

The error names the event and the control. Nothing is dropped.

## Versioning

The version is in the header. The packer and runtime share version `6`. A
change to a field, size or meaning needs a new version and a load error, not a
silent reinterpretation.
