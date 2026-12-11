# Using tune from Goose

The repo root is a Goose package. Importing it builds the native library
through CMake, which runs `zig build lib`. No other build step is needed.

```goose
import tune from "../audio_engine";   // path to this repo; everything is in `tune::`
```

## Basics

```goose
fn main() {
    guard tune::init() else { print(tune::error(), "\n"); return; }
    defer tune::shutdown();

    let shot = tune::load_ogg_file("assets/sounds/gunshot.ogg");
    tune::play(shot, tune::PlayOptions { pan: -0.4, pitch: 1.1 });

    while running() {
        tune::update();                             // once a frame
    }
}
```

- `init(rate = 48000, voices = 64)` opens the device. `init_offline` plus
  `render(out)` runs the engine without a device, for tests.
- Call `update()` once a frame. It frees what ended voices held.
- Handles (`Sound`, `Voice`, `Song`, `SongBank`, `CueSet`, `Cue`) are structs
  around a `u64`. A null or stale handle is harmless.
- A failed call returns a null handle, `false` or `-1`. `error()` says why.
- Every load copies or decodes what it needs, so free the bytes after it.
  Each loader has a `_file` form that reads the file itself. If it cannot,
  `error()` is `cannot read <path>`.
- `tune::` holds only the API. The few raw bindings behind it are in
  `tune_c::` and `walzer_c::` (`src/goose/*.goose`); do not call those.

## Sounds and voices

| Call | Notes |
|---|---|
| `load_ogg(bytes, streamed = false)`, `load_ogg_file(path, streamed = false)` | Streamed keeps the compressed file and decodes while it plays. Use it for music and long loops. |
| `load_pcm(samples, channels, rate)`, `unload(sound)` | |
| `play(sound, PlayOptions {...})` | Options: `bus`, `volume`, `pan`, `pitch`, `looping`, `paused`, `fade_in`, and `near` and `far` for a positional voice |
| `play_sfxr(PICKUP_COIN .. RANDOM, opts)` | A fresh procedural effect each time |
| `stop(v, fade)`, `pause`, `resume`, `seek(v, seconds)` | Fades are in seconds |
| `set_volume`, `set_pan`, `set_pitch` | Changes are smoothed |
| `playing`, `alive`, `paused`, `position`, `duration` | |

## Positional

A positional voice has a place in the 3D world. It is at full level within
`near` of the listener, fades to silence at `far`, and pans to the side of the
listener it is on. Its own volume and pan still apply. Points are `float3`
(`import vec;`).

```goose
tune::set_listener(cam.position, cam.forward, cam.up);   // every frame
let fire = tune::play_at(crackle, float3 { 40.0, 0.0, -12.0 }, tune::PlayOptions { looping: true });
tune::set_position(fire, torch.position);                // a moving source
tune::play_sfxr_at(tune::EXPLOSION, float3 { 5.0, 2.0, -3.0 });
tune::cue_play_at(hit, enemy.position);
```

- Axes are right-handed, as in goose_gfx. The listener starts at the origin
  facing -Z with +Y up; `forward` and `up` default to that.
- Stereo has no front/back or up/down cue: a voice is heard by its distance
  and by how far it is to the listener's left or right.
- `set_distances(near, far)` sets the distances for every voice that has
  none of its own. They start at 1 and 50. `PlayOptions` and `CueOptions`
  have `near` and `far` for one voice or cue; 0 means the engine's.
- Units are the game's own.
- A voice past `far` keeps running silently, so a looping ambience is still
  there when the listener comes back.
- `set_position` makes any voice positional, a song's too.
- Moving or turning the listener, or moving a voice, never clicks: the change
  ramps like any volume change.

## Buses and effects

The buses are `MASTER`, `SFX`, `UI`, `AMBIENCE` and `MUSIC`. `bus_create()`
adds more, up to 16 buses in all.

```goose
tune::bus_set_volume(tune::MUSIC, 0.6);
tune::bus_set_paused(tune::SFX, true);       // fades out and holds its voices
let slot = tune::bus_add_effect(tune::AMBIENCE, tune::reverb(2.0, 0.5, 0.3));
tune::bus_set_effect(tune::AMBIENCE, slot, tune::reverb(3.0));   // live
tune::bus_remove_effect(tune::AMBIENCE, slot);
```

- The effects are `lowpass`, `highpass`, `delay`, `reverb`, `phaser` and
  `tremolo`. A bus or a voice holds up to 4 (`voice_add_effect` for a voice).
- `bus_set_muted` silences a bus while its voices keep running.
- `bus_peak(bus)` and `master_rms()` are for meters.

## Walzer songs

```goose
let bank = tune::load_song_bank_file("assets/songs/music.tunebank");
let song = tune::load_song_file("assets/songs/kanal-neon.tune", bank);
let v = tune::play_song(song, tune::SongOptions { intensity: 0.4, fade_in: 1.0 });
tune::set_intensity(v, 0.9);                  // layers fade in by track threshold
tune::set_song_filter(v, 800.0, 0.0);         // low-pass, high-pass (Hz); 20000 and 0 are open
```

`load_song_bank` decodes the bank's samples once (about 0.15 s for the
example bank on a desktop). Every song loaded with the bank shares that one
copy.

Each `play_song` is its own instance on the `MUSIC` bus by default. Stop,
pause and volume work as for any voice.

## Music

For background music, use the music slot instead of `play_song`. It holds
one song at a time and crossfades when the song changes.

```goose
tune::music_play(town);                               // fades in over 1 s
tune::music_play(battle, tune::MusicOptions { crossfade: 2.0, intensity: 0.9 });
tune::music_set_intensity(0.4);
tune::set_song_filter(tune::music_voice(), 800.0, 0.0);
tune::music_stop(2.0);                                // fade out; default 1 s
```

- `MusicOptions` has `crossfade` (1 s), `intensity`, `volume` and `bus`
  (`MUSIC`).
- `music_play` with the song that is already playing does not restart it. It
  only applies the intensity and volume, so it is safe to call on every
  scene change.
- `music_voice()` is the music's voice, for pause, volume or filters. It is
  null when the slot is empty.
- Keep the outgoing song loaded until its fade-out is over: unloading a song
  stops its voices at once.

## Cues

A cue is a game event's sound, with variety and limits built in:

```goose
let set = tune::cue_set_create();                     // a scene's bank
let hit = tune::cue_create(set, tune::CueOptions {
    pitch_min: 0.9, pitch_max: 1.1,                   // rolled per trigger
    cooldown: 0.05,
    max_voices: 3,                                    // at the cap, steal the oldest
});
tune::cue_add_ogg_file(hit, "assets/sounds/gunshot.ogg");   // loaded into the cue's set
tune::cue_add_sfxr(hit, tune::HIT_HURT);              // variants, never the same twice running
tune::cue_play(hit);
tune::cue_set_destroy(set);                           // stops and frees everything in it
```

- `CueOptions` has `bus`, `volume_min`/`_max`, `pitch_min`/`_max`,
  `pan_min`/`_max`, `cooldown`, `max_voices`, `steal_oldest`, `looping`,
  `near` and `far`.
- To change a cue in use, read its options, change them and write them back:

  ```goose
  var o = tune::cue_options(hit);
  o.cooldown = 0.2;
  tune::cue_configure(hit, o);
  ```

- `cue_add_ogg(cue, bytes)` is the same from bytes. To share one sound among
  cues, load it with `cue_set_load_ogg(set, bytes)` and give it to each with
  `cue_add_sound`.

## Walzer song core only

`import tune.walzer;` adds the song core with no device, as `tune::walzer_*`.
Use it to render songs into your own audio callback with `walzer_create`,
`walzer_load` or `walzer_load_file`, `walzer_set_intensity`, `walzer_render`
or `walzer_render_add`, and `walzer_destroy`. Don't combine it with `tune::init`
and another device: run one device per process. goose_gfx's SDL3 `audio`
module is another device.

For a song packed with `--bank`, load its bank first:

```goose
let bank = tune::walzer_bank_create_file("assets/songs/music.tunebank");   // 0 on failure: tune::walzer_bank_error()
tune::walzer_set_bank(engine, bank);                                       // 0 clears it
tune::walzer_load_file(engine, "assets/songs/kanal-neon.tune");            // false: tune::walzer_error(engine)
// ...
tune::walzer_destroy(engine);
tune::walzer_bank_destroy(bank);                                           // after the engines that use it
```

## Examples

`examples/tune_ui/` uses every call above. `tests/*.goose` are short,
complete programs.
