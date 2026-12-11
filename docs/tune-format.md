# `.tune` format, version 9

A `.tune` file is one little-endian binary blob. It contains the score tables,
the bus and master settings, and (by default) all PCM. The runtime holds the
blob for the life of the engine; this slice does not copy it.

A song may instead store no PCM and read its samples from a shared sample bank
(`.tunebank`, "Sample banks" below). Then 100 songs that use the same samples
store those samples once, compressed, and each song is a few kilobytes.

The packer writes it; the engine only reads it. All offsets are from the start
of the file. Counts and offsets are checked before the engine touches the PCM.

## Why binary

- No JSON parser in the runtime.
- No allocation or string lookup in `tune_render`.
- Fixed event size: the scheduler reads one 284-byte record.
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
| 4 | 2 | version, `9` |
| 6 | 2 | header size, `128` |
| 8 | 4 | sample rate |
| 12 | 4 | loop length in frames |
| 16 | 4 | tail length in frames |
| 20 | 2 | track count |
| 22 | 2 | flags: bit 0 loop, bit 1 soft limiter, bit 2 compressor, bit 3 samples are in a bank |
| 24 | 4 | event count |
| 28 | 2 | asset count |
| 30 | 2 | voices, 1 to 256 (slots are allocated at load) |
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
| 92 | 2 | bus count, 1–16 |
| 94 | 2 | reserved, `0` |
| 96 | 4 | bus table offset |
| 100 | 4 | bus change count, all buses together |
| 104 | 4 | bus change table offset |
| 108 | 4 | duck count, all events together |
| 112 | 4 | duck table offset |
| 116 | 4 | score seed, u32; seeds each voice's random stream |
| 120 | 8 | reserved, `0` |

The tables follow the header in this order: tracks, buses, bus changes, ducks,
events, assets, PCM. The loader rejects tables that overlap or are out of
order.

Limits in this slice: 32 tracks, 16 buses, 1,024 changes per bus, 16 duck
targets per event, 256 assets, 100,000 events, 256 voices, 8–192 kHz. The engine must use the same sample rate as the file. A mismatch fails at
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

## Bus table, 40 bytes each

One record per bus, in the order of the score's `buses`. An event names its
bus by index. The eight state fields are the bus at the start of the loop.

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | delay time, seconds, f32, 0.001–4 |
| 4 | 4 | delay feedback, f32, 0–0.98 |
| 8 | 4 | room size, RT60 seconds, f32, 0.1–10 |
| 12 | 4 | room low-pass, Hz, f32, 30–20000 |
| 16 | 4 | room damping, Hz, f32, 30–20000 |
| 20 | 4 | room pre-delay, seconds, f32, 0–1 |
| 24 | 4 | room fade, seconds, f32, 0–5; 0 is off |
| 28 | 4 | room seed, u32: the noise of the room's impulse response |
| 32 | 4 | index of the bus's first record in the bus change table |
| 36 | 2 | number of change records, 0–1024 |
| 38 | 2 | reserved, `0` |

A bus that omits a field packs walzer's default: a 0.25 s delay with 0.5
feedback, and a room of 1.8 s, 15 kHz, 1 kHz damping, no pre-delay, a 0.1 s
fade and the score's seed (`roomseed` sets another).

## Bus change table, 36 bytes each

The changes of one bus are one run of records, in time order.

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | frame in the loop from which the state holds |
| 4 | 32 | the eight state fields of a bus record, in the same order |

A record holds the whole state of the bus, not only the fields that change:
the packer applies each of the score's `changes` to the state before it. The
engine reads no field masks. A change that rounds to the loop end is stored on
the last frame.

A new delay time or feedback glides over 50 ms. A new room setting crossfades
the room sends to a second room over 100 ms while the old room rings out; a
bus has one room per distinct room setting among its states. When
the loop wraps, the bus glides back to its bus record and its changes start
over. A one-shot song applies no changes in its tail.

## Duck table, 16 bytes each

The duck targets of one event are one run of records.

| Offset | Size | Field |
|---:|---:|---|
| 0 | 2 | target bus index |
| 2 | 2 | reserved, `0` |
| 4 | 4 | depth, f32, 0–1 |
| 8 | 4 | recovery time (`duckattack`), seconds, f32, 0–10 |
| 12 | 4 | onset time, seconds, f32, 0–10 |

When the event starts, each target bus moves from its current gain to
`min(1 - depth, current gain)` over the onset, then back to 1 over the recovery
time, both in straight lines and at least one frame long. A later trigger
restarts from the gain the bus has then. The gain multiplies the bus's whole
sum (dry voices, echo and room) once; no voice is ducked on its own.
An event whose gain times postgain is 0 triggers its ducks and starts no
voice, as in walzer.

In the score, `duckbus` is one bus index or an array of them. `duckdepth`,
`duckattack` and `duckonset` are each one value for all targets or an array
with one value per target; a short array repeats its last value. Missing values
are walzer's: depth 1, recovery 0.1 s, onset 0.003 s.

## Event table, 284 bytes each

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | start frame in the loop |
| 4 | 4 | gate length in frames |
| 8 | 2 | track index |
| 10 | 1 | source kind |
| 11 | 1 | flags: bit 0 gated |
| 12 | 4 | note, f32, MIDI; `-1` means no pitch |
| 16 | 4 | gain, f32: the score's `gain` times its `velocity` |
| 20 | 4 | pan, f32, `-1` left, `0` center, `1` right |
| 24 | 4 | attack, seconds; 0 is valid for every envelope time |
| 28 | 4 | decay, seconds |
| 32 | 4 | sustain, 0–1 |
| 36 | 4 | release, seconds |
| 40 | 4 | low-pass cutoff, Hz; not set means off, and a set `0` is rejected |
| 44 | 4 | high-pass cutoff, Hz; `0` off |
| 48 | 4 | low-pass envelope depth, octaves, -16–16 |
| 52 | 4 | low-pass attack, seconds |
| 56 | 4 | low-pass decay, seconds |
| 60 | 4 | low-pass sustain, 0–1 |
| 64 | 4 | low-pass release, seconds |
| 68 | 4 | FM amount, f32, 0–100; `0` off |
| 72 | 4 | FM ratio, f32, 0.001–100 |
| 76 | 4 | FM attack, seconds |
| 80 | 4 | FM decay, seconds |
| 84 | 4 | FM sustain, 0–1 |
| 88 | 4 | FM release, seconds |
| 92 | 4 | pitch envelope depth, semitones, -96–96 |
| 96 | 4 | pitch attack, seconds |
| 100 | 4 | pitch decay, seconds |
| 104 | 4 | pitch sustain, 0–1 |
| 108 | 4 | pitch release, seconds |
| 112 | 4 | shape, 0–1 |
| 116 | 4 | chorus amount, 0–1 |
| 120 | 4 | room send, 0–1 |
| 124 | 4 | delay send, 0–1 |
| 128 | 2 | asset index for samples, `0xffff` otherwise |
| 130 | 1 | unison voices, 1–8 |
| 131 | 1 | reserved, `0` |
| 132 | 4 | detune, semitones, 0–24 |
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
| 212 | 2 | bus index |
| 214 | 2 | number of duck targets, 0–16 |
| 216 | 4 | index of the event's first record in the duck table |
| 220 | 4 | postgain, f32, 0–4: gain after the shapers |
| 224 | 4 | pulse width (`pw`), 0–1: 0 a square, 0.5 a 25% pulse, 1 silent |
| 228 | 4 | pulse width LFO rate (`pwrate`), Hz |
| 232 | 4 | pulse width LFO depth (`pwsweep`), 0–1; `0` off |
| 236 | 4 | noise share of an oscillator, 0–1 |
| 240 | 4 | ladder drive, 0–10; `0` off |
| 244 | 4 | low-pass resonance (`lpq`), dB, 0–50 |
| 248 | 4 | low-pass LFO rate (`lprate`), Hz; `0` off |
| 252 | 4 | low-pass LFO depth (`lpdepth`), octaves, -8–8 |
| 256 | 4 | distort amount, 0–50; `0` off |
| 260 | 4 | distort output gain (`distortvol`), 0–10 |
| 264 | 4 | krush amount, 0–1; `0` off |
| 268 | 4 | krush low-pass (`kcutoff`), Hz, 20–20000 |
| 272 | 4 | transient attack, -1–1 |
| 276 | 4 | transient sustain, -1–1 |
| 280 | 2 | cut group; `0` none |
| 282 | 1 | distort curve, 0–8 |
| 283 | 1 | reserved, `0` |

The record has no spare room for new controls. A control that needs a new
field grows the record and takes a new format version: most controls have a
default that is not zero, so a zero-filled reserve could not mean "not set",
and every file would need repacking in any case.

Source kinds:

```text
0 sine, 1 triangle, 2 sawtooth, 3 square, 4 supersaw, 5 sample, 6 pink noise,
7 pulse, 8 white noise
```

A voice runs walzer's chain in walzer's order. Each step is off unless its
field says otherwise.

1. **Pitch.** The note's frequency is multiplied by
   `2^((pitch_env * (env - anchor) + vibrato) / 12)`. `env` is the pitch ADSR;
   with `pcurve` on, each of its segments bends as `1 - e^(-5x)`. Walzer's
   pitch defaults apply: a lone `penv` scoops in over 0.2 s, and an event that
   sets another pitch field takes a zero attack and decay. Vibrato is a sine
   of `depth` semitones. FM then multiplies the frequency by
   `1 + amount * ratio * fm_env * cos(2*pi*ratio*f*t)`: a sine modulator at
   `ratio` times the note, with a bent envelope, on any oscillator or sample.
2. **Source.** Oscillators start at phase 0 and peak at 0.3 before gain;
   sawtooth, square and pulse are band-limited and scaled by `0.3/1.17898`
   for their Gibbs overshoot. Unison stacks 1–8 oscillators at positions from
   -1 to 1: `detune` semitones out and `spread` of the way to the sides, over
   `sqrt(unison)`. The stack of a supersaw starts at random phases from the
   voice's random stream, which is seeded as in walzer from the score seed
   and the event's index, so every pass and every engine gives the same
   phases. The pulse's duty cycle is `(1 - pw) / 2`, swept by
   `pwsweep / 2 * sin` at `pwrate`. `noise` replaces that share of an
   oscillator with pink noise. White noise is at 0.3 and pink at 0.468 of
   that. A sample plays the region `begin` to `end` at its recorded level,
   resampled with four-point Hermite interpolation; a loop start and end in
   seconds wrap inside the region; a negative speed plays the region backward
   with no loop; a sample that reaches its end fades out over its release.
3. **Envelope.** Gain times the ADSR. The release starts from the level the
   envelope had when the gate ended. A sample that is not gated has no gate:
   it plays to its end. A voice ends when its release is over or its sample
   has played out.
4. **Filters.** The low-pass, then the high-pass: two-pole state-variable
   filters, one per channel, with a resonance in dB (`Q = 10^(dB/20)`; 1 dB
   for the high-pass). The low-pass may be walzer's four-pole ladder instead,
   which takes the same resonance control and saturates its input with
   `drive`. The low-pass cutoff is multiplied by `2^(lp_env * env)` (a
   negative depth runs the envelope upside down) and by
   `2^(lpdepth / 2 * sin)` at `lprate`. Modulated coefficients update every
   16 frames. Walzer's 24 dB cascade is not in this slice.
5. **Shapers.** `shape`, then `distort` (walzer's nine curves: scurve, soft,
   hard, cubic, diode, asym, fold, sinefold, chebyshev) times its output
   gain, then the triode curve (`tanh(g*x)` above zero and
   `g*x / (1 + g*|x|/2)` below, over `sqrt(g)`, with `g = 1 + 4*amount`), then
   `krush`: a hard S-curve through a low-pass at `kcutoff`, mixed in by its
   amount.
6. **Chorus.** Three taps of the voice's own signal, 7–21 ms back, each
   swept by a slow sine, replace half of `chorus` of the signal.
7. **Transient shaper.** A 200 Hz and an 8 Hz envelope follower mark the
   attacks; the gain is `1 + 2*attack*edge + sustain*(1 - edge)`.
8. **Tremolo and phaser.** The tremolo is a sine gain from 1 down to
   `1 - depth`. The phaser is walzer's four-stage all-pass with a sine LFO.
9. **Pan and postgain.** A mono source is panned at equal power; a stereo
   sample or a spread stack takes a `sqrt(2)` pan clamped to 1.

An event with a cut group closes the gate of every sounding voice of the same
group, on any track and bus, before its own voice starts; those voices run
their release from there. The packer renumbers the score's `cut` values from
1.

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

A `.tunebank` file (version 2) holds the samples of many songs once, each as
an Ogg Vorbis stream. The packer writes it:

```sh
node tools/tunepack.mjs song.score.json song.tune --bank shared.tunebank
```

Each song packed this way sets header flag bit 3, has `pcm_bytes = 0`, and
points every asset at the bank with flag bit 0. The packer adds a sample only
if the bank has none with the same content id, rate, frames and channels, and
appends, so songs packed earlier keep their offsets. The content id lets the
engine reject a song packed against a different bank instead of playing
noise.

Loading a bank decodes every sample once, into one block of PCM16: the PCM
image. Songs address that image exactly as they address their own PCM, so a
voice reads bank samples and inline samples the same way and nothing is
decoded while a song plays. The file bytes are not needed after the load.

Load the bank once, before the songs:

```c
TuneBank* bank = tune_bank_create(bank_bytes, bank_size, &error);
tune_set_bank(tune, bank);
tune_load_music(tune, song_bytes, song_size);
```

The bank must stay alive while a `Tune` uses it, and many can share one. It
is kept across `tune_reset` and `tune_load_music`. Setting or clearing the
bank unloads the loaded song, so no voice can point into PCM that is gone. A
song with header flag bit 3 must have no PCM of its own; one that has both
fails with `banked song carries PCM of its own`.

A version 1 bank (raw PCM) is rejected: delete it and pack its songs again.

### Bank header, 32 bytes

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | magic `TUNB` |
| 4 | 2 | version, `2` |
| 6 | 2 | header size, `32` |
| 8 | 4 | sample count |
| 12 | 4 | asset table offset |
| 16 | 4 | data offset |
| 20 | 4 | data bytes |
| 24 | 4 | total file size |
| 28 | 4 | reserved, `0` |

### Bank asset record, 32 bytes each

| Offset | Size | Field |
|---:|---:|---|
| 0 | 4 | sample rate |
| 4 | 4 | frames |
| 8 | 2 | channels, 1 or 2 |
| 10 | 1 | codec: 0 PCM16 little-endian, 1 Ogg Vorbis |
| 11 | 1 | reserved, `0` |
| 12 | 4 | PCM offset in the PCM image |
| 16 | 4 | PCM bytes, `frames * channels * 2` |
| 20 | 4 | content id of the original PCM16, as in the song |
| 24 | 4 | data offset, relative to the bank's data block |
| 28 | 4 | data bytes |

The PCM offset of a record is the sum of the PCM bytes of the records before
it. The data is the sample as its codec stores it; for PCM16, data bytes
equals PCM bytes. A Vorbis stream must have the record's rate and channels
and decode to exactly its frames (libvorbis records the length, and
stb_vorbis honors it). Otherwise the bank fails to load, as it does for an
unknown codec or a stream that does not decode. The packer writes Vorbis at
quality 5 and fixes the Ogg stream serial, so packing the same scores gives
the same bytes.

A song asset that reads the bank must match one bank record in sample rate,
frames, channels, offset, size and content id. Otherwise the load fails with
`sample bank does not match the song`. A song that needs a bank and has none
fails with `song needs a sample bank: set one before loading`.

## Effects

Each voice sends its dry signal to the bus of its event, and has independent
delay and room sends into that bus. A bus adds, in this order, its dry voices,
its echo and its rooms, multiplies the sum by its duck gain, and the master
stage gets the sum of the buses.

The bus delay is walzer's feedback delay line: a fractional delay time that
glides, with the fed-back signal 128 frames late, as a Web Audio graph has it.
The echo is not sent to the room.

The room is walzer's: the room send, after the pre-delay, is convolved with a
generated stereo impulse response. The response is walzer's `reverb_impulse`,
made when the song loads. Each channel is triangular noise from its own
SplitMix64 stream (the room seed XOR a constant per channel) through two
one-pole low-passes whose cutoff slides from `roomlp` towards `roomdim` as
`roomlp * (roomdim / roomlp)^(1 - e^(-2t / roomsize))`. Its level falls 60 dB
over `roomsize` seconds, rises over `roomfade` seconds along a raised cosine,
and ends in a raised cosine over its last 5%. It is
`max(1.25 * roomsize, roomfade + 0.05)` seconds long and scaled to an energy
of `0.32 * sqrt(roomsize)` per channel.

The convolution adds no latency. The first 128 frames of the response are
convolved directly; the rest goes through FFTs, in partitions of 128 frames
up to 4,096 (8,192 for a response over 4 s) and of 2,048 (4,096) frames from
there. The work of a large partition is spread over the 128-frame blocks
before its result is due, so no block carries a whole one. A room whose
send has been silent for longer than its response and pre-delay holds only
zeros and is skipped until the next signal.

The responses are prepared once per song and shared: every distinct room
setting of the song has one, whichever buses use it, and every engine that
plays the song reads the same ones (`Tune.releaseRooms`,
`Tune.loadMusicShared`; the audio engine does this in `loadSong`). They take
16 bytes per frame of response: 1.7 MB for the default room. A song may have
16 distinct rooms and 40 seconds of room size in total, as in walzer.

Every other buffer of a song is allocated when it loads and freed when it
unloads, in one block sized from the song: per bus, a delay line as long as
the bus's longest delay time and, per distinct room setting of the bus, the
pre-delay and the state of its convolution (another 16 bytes per frame of
response); and, if any event has a chorus, two delay lines of 21 ms (1,024
frames at 48 kHz) per voice slot. A bus gets a buffer only if an audible
event sends to that effect on that bus. Rendering allocates nothing.

The master stage applies gain, a DC high-pass, an optional compressor and an
optional soft limiter. The soft limiter is transparent below half the ceiling.

## Validation

`tools/tunepack.mjs` fails on:

- a score version other than 2;
- wavetables or waves other than the source kinds above;
- a sample speed between -0.05 and 0.05;
- an explicit `lpf` of 0, which would be silent in walzer;
- a filter control (`lpenv`, `lpq`, `drive`, `lprate`, `lpdepth`) without
  `lpf`, or an unknown `distorttype`;
- a `transient` that is not a number or `[attack, sustain]`;
- a sample loop that is not `[start, end]` in seconds, or ends before it starts;
- a phaser depth or tremolo depth outside its range;
- any control outside the supported set, including the `24db` filter type;
- no bus or more than 16 buses, or an event `bus` that is not a bus index;
- a bus field outside its range, a `roomseed` that is not a 32-bit integer,
  or a field this format does not have: walzer's other room types
  (`roomtype`, and `ir`, `irbegin`, `irspeed` for a recorded impulse
  response) or any unknown key;
- a bus change with a time outside the loop, or more than 1,024 changes on a
  bus;
- more than 16 distinct room settings, or more than 40 seconds of room size
  in total, among the buses that have a room send;
- a `duckbus` that is not a bus index, more than 16 duck targets on an event,
  a duck value outside its range, or a duck value without `duckbus`;
- a score seed that is not a 32-bit integer;
- an oscillator-only control (`unison`, `detune`, `spread`, `pw`, `pwrate`,
  `pwsweep`, `noise`) on a sample or a noise source, pitch modulation on a
  noise source, or ADSR on an ungated sample;
- a track or asset index outside its table;
- unsorted events, bad times, start frames at the loop end, or bad gates.

The error names the event and the control. Nothing is dropped.

## Versioning

The version is in the header. The packer and runtime share version `9`. The
loader rejects any other version with `not a tune v9 file`. A
change to a field, size or meaning needs a new version and a load error, not a
silent reinterpretation.
