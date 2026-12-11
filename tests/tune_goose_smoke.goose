// A Goose-side smoke test of the tune engine, with no device. Build and run from
// the project root:
//   goose build tests/tune_goose_smoke.goose
//   ./tests/tune_goose_smoke
import std;
import vec;
import tune from "..";

// The loudest sample on each side.
struct Peaks { left: f32, right: f32 }

fn loudest(p: Peaks) -> f32 { max(p.left, p.right) }

// Mixes `seconds` of audio.
fn run(seconds: f64) -> Peaks {
    var out: f32[960] = [0.0; 960];
    var peaks = Peaks { 0.0, 0.0 };
    let blocks = (seconds * 100.0) as i64;
    for b in blocks {
        assert(tune::render(out));
        tune::update();
        for i in out.len / 2 {
            peaks.left = max(peaks.left, abs(out[i * 2]));
            peaks.right = max(peaks.right, abs(out[i * 2 + 1]));
        }
    }
    return peaks;
}

fn near(a: f32, b: f32) -> bool { abs(a - b) < 0.001 }

fn main() {
    assert(tune::init_offline(48000));
    defer tune::shutdown();
    assert(tune::sample_rate() == 48000);

    // A decoded one-shot plays and ends.
    let shot = tune::load_ogg_file("assets/sounds/gunshot.ogg");
    assert(shot.id != 0);
    assert(tune::sound_duration(shot) > 0.0);
    let v = tune::play(shot, tune::PlayOptions { pan: -0.3, pitch: 1.2 });
    assert(tune::playing(v));
    assert(run(0.1).loudest() > 0.0);
    assert(tune::voice_add_effect(v, tune::lowpass(800.0)) == 0);
    run(tune::sound_duration(shot) + 0.2);
    assert(!tune::alive(v));

    // A file that is not there fails and says which.
    assert(tune::load_ogg_file("assets/sounds/missing.ogg").id == 0);
    assert(tune::error() == "cannot read assets/sounds/missing.ogg");
    assert(tune::load_song_file("missing.tune").id == 0);
    assert(tune::error() == "cannot read missing.tune");
    assert(tune::load_song_bank_file("missing.tunebank").id == 0);
    assert(tune::error() == "cannot read missing.tunebank");

    // A streamed loop on a bus with reverb, then a fade-out stop.
    let drips = tune::load_ogg_file("assets/sounds/drips.ogg", true);
    assert(drips.id != 0);
    let slot = tune::bus_add_effect(tune::AMBIENCE, tune::reverb(1.5));
    assert(slot == 0);
    assert(tune::bus_set_effect(tune::AMBIENCE, slot, tune::reverb(2.0, 0.5, 0.4)));
    assert(!tune::bus_set_effect(tune::AMBIENCE, slot, tune::delay()));
    let ambience = tune::play(drips, tune::PlayOptions { bus: tune::AMBIENCE, looping: true });
    assert(run(0.2).loudest() > 0.0);
    assert(tune::bus_peak(tune::AMBIENCE) > 0.0);
    tune::stop(ambience, 0.05);
    run(0.1);
    assert(!tune::alive(ambience));
    tune::bus_remove_effect(tune::AMBIENCE, slot);

    // A muted bus is silent once its gain has ramped down.
    tune::bus_set_muted(tune::SFX, true);
    run(0.02);
    tune::play_sfxr(tune::EXPLOSION);
    assert(run(0.1).loudest() == 0.0);
    tune::bus_set_muted(tune::SFX, false);
    tune::stop_all();
    run(0.05);

    // Positions. A steady mono signal makes the gains readable: 0.5 times
    // the distance gain, on the side the source is on.
    let steady: f32[4800] = [0.5; 4800];
    let tone = tune::load_pcm(steady, 1, 48000);
    assert(tone.id != 0);
    let looped = tune::PlayOptions { looping: true };
    // Far to the left of the listener: silent, but still playing.
    let source = tune::play_at(tone, float3 { -80.0, 0.0, 0.0 }, looped);
    assert(run(0.1).loudest() == 0.0);
    assert(tune::playing(source));
    // Halfway from near (1) to far (50): a quarter as loud, all on the left.
    tune::set_position(source, float3 { -25.5, 0.0, 0.0 });
    run(0.05);
    var heard = run(0.05);
    assert(near(heard.left, 0.125) && near(heard.right, 0.0));
    // The listener passes it: now it is on the right.
    tune::set_listener(float3 { -51.0, 0.0, 0.0 });
    run(0.05);
    heard = run(0.05);
    assert(near(heard.left, 0.0) && near(heard.right, 0.125));
    // Turned around to face +Z, the listener hears it on the left again.
    tune::set_listener(float3 { -51.0, 0.0, 0.0 }, float3 { 0.0, 0.0, 1.0 });
    run(0.05);
    heard = run(0.05);
    assert(near(heard.left, 0.125) && near(heard.right, 0.0));
    // Its own distances, and the engine's defaults.
    tune::stop(source);
    tune::set_listener(float3 { 0.0, 0.0, 0.0 });
    run(0.05);
    let close = tune::play_at(tone, float3 { 0.0, 0.0, 3.0 }, tune::PlayOptions { looping: true, far: 2.0 });
    assert(run(0.05).loudest() == 0.0);
    tune::stop(close);
    tune::set_distances(4.0, 8.0);
    let plain = tune::play(tone, looped);
    run(0.05);
    tune::set_position(plain, float3 { 3.0, 0.0, 0.0 });
    run(0.05);
    heard = run(0.05);
    assert(heard.right > 0.3 && heard.left < heard.right);
    tune::stop(plain);
    tune::set_distances(1.0, 50.0);
    run(0.05);
    // An sfxr voice past far.
    tune::play_sfxr_at(tune::BLIP_SELECT, float3 { 0.0, 0.0, 60.0 });
    assert(run(0.1).loudest() == 0.0);
    tune::stop_all();
    run(0.05);

    // A cue: its options in one struct, read back and changed live.
    let set = tune::cue_set_create();
    let hit = tune::cue_create(set, tune::CueOptions {
        pitch_min: 0.9, pitch_max: 1.1, max_voices: 1, steal_oldest: false, far: 10.0 });
    var options = tune::cue_options(hit);
    assert(options.bus == tune::SFX && options.volume_min == 1.0 && options.volume_max == 1.0);
    assert(options.pitch_min == 0.9 && options.pitch_max == 1.1);
    assert(options.pan_min == 0.0 && options.pan_max == 0.0 && options.cooldown == 0.0);
    assert(options.max_voices == 1 && !options.steal_oldest && !options.looping);
    assert(options.near == 0.0 && options.far == 10.0);
    assert(tune::cue_add_sfxr(hit, tune::HIT_HURT));
    assert(tune::cue_add_ogg_file(hit, "assets/sounds/gunshot.ogg").id != 0);
    assert(tune::cue_add_ogg_file(hit, "missing.ogg").id == 0);
    assert(tune::error() == "cannot read missing.ogg");
    assert(tune::cue_play(hit).id != 0);
    // At its cap of one voice, it rejects.
    assert(tune::cue_play(hit).id == 0);
    assert(tune::error() == "the cue is at its voice cap");
    assert(tune::cue_live_voices(hit) == 1);
    options.max_voices = 3;
    options.bus = tune::UI;
    assert(tune::cue_configure(hit, options));
    assert(tune::cue_options(hit) == options);
    assert(tune::cue_play(hit).id != 0);
    assert(tune::cue_live_voices(hit) == 2);
    assert(tune::bus_peak(tune::UI) == 0.0);
    assert(run(0.05).loudest() > 0.0);
    assert(tune::bus_peak(tune::UI) > 0.0);
    // With a cooldown, a trigger too soon after the last is rejected.
    options.cooldown = 0.5;
    assert(tune::cue_configure(hit, options));
    assert(tune::cue_play(hit).id == 0);
    assert(tune::error() == "the cue is cooling down");
    // Past the cue's far, a positional trigger is silent.
    tune::cue_stop(hit);
    run(0.6);
    assert(tune::cue_play_at(hit, float3 { 0.0, 0.0, 20.0 }).id != 0);
    assert(run(0.05).loudest() == 0.0);
    assert(!tune::cue_configure(tune::Cue { 0 }, options));
    assert(tune::cue_options(tune::Cue { 0 }) == default<tune::CueOptions>());
    tune::cue_set_destroy(set);
    run(0.05);
    assert(tune::active_voices() == 0);

    // A Walzer song on the music bus.
    let song = tune::load_song_file("tests/fixtures/smoke.tune");
    assert(song.id != 0);
    assert(tune::song_duration(song) > 0.0);
    let music = tune::play_song(song, tune::SongOptions { intensity: 1.0 });
    assert(run(0.3).loudest() > 0.0);
    assert(tune::song_voices(music) > 0);
    tune::set_intensity(music, 0.2);
    tune::set_song_filter(music, 2000.0, 100.0);
    tune::stop(music, 0.05);
    run(0.1);
    assert(!tune::alive(music));

    // The music slot: one song at a time, crossfading between them.
    let bank = tune::load_song_bank_file("tests/fixtures/bank/smoke.tunebank");
    let other = tune::load_song_file("tests/fixtures/bank/smoke.tune", bank);
    assert(bank.id != 0 && other.id != 0);
    assert(tune::music_voice().id == 0);
    let first = tune::music_play(song, tune::MusicOptions { crossfade: 0.0, intensity: 1.0 });
    assert(first.id != 0 && tune::music_voice() == first);
    assert(run(0.3).loudest() > 0.0);
    assert(tune::bus_peak(tune::MUSIC) > 0.0);
    // The same song again keeps playing.
    assert(tune::music_play(song) == first);
    tune::music_set_intensity(0.5);
    let second = tune::music_play(other, tune::MusicOptions { crossfade: 0.2 });
    assert(second.id != 0 && second != first && tune::music_voice() == second);
    run(0.1);
    assert(tune::alive(first) && tune::alive(second));
    run(0.2);
    assert(!tune::alive(first) && tune::playing(second));
    assert(tune::active_voices() == 1);
    // Unloading the music's song empties the slot.
    tune::unload_song(other);
    assert(tune::music_voice().id == 0);
    assert(tune::music_play(song).id != 0);
    tune::music_stop(0.05);
    assert(tune::music_voice().id == 0);
    run(0.1);
    assert(tune::active_voices() == 0);

    // Failures say why.
    assert(tune::load_ogg("not an ogg").id == 0);
    assert(tune::error() == "not an Ogg Vorbis file");

    print("goose tune: ok, time ", tune::time(), " s\n");
}
