// The song window of the manual-test UI: load packed .tune songs, play one
// in the music slot, and change its intensity and filters while it runs.
// Picking another song while one plays crossfades to it.
namespace song_panel;

import std;
import os;
import ui;
import tune from "../..";

let OPEN_LOWPASS: f32 = 20000.0;
let OPEN_HIGHPASS: f32 = 0.0;
let DEFAULT_INTENSITY: f32 = 0.7;
// Seconds a stop or a restart fades over, and a change of song crossfades.
let FADE: f32 = 0.25;
let CROSSFADE: f32 = 1.5;

struct State {
    path: u8[..512],
    status: u8[..512],
    song: tune::Song,
    // The song before `song`, kept loaded while it fades out.
    previous: tune::Song,
    bank: tune::SongBank,
    // The file `bank` was loaded from.
    bank_file: u8[..512],
    intensity: f32 = DEFAULT_INTENSITY,
    lowpass: f32 = OPEN_LOWPASS,
    highpass: f32 = OPEN_HIGHPASS,
    load_now: bool,
}

fn number(x: f64, decimals: i64) -> u8[>..] {
    var s: u8[>..] = [];
    format_flt(s, x, decimals);
    return s;
}

fn set_status(s: State&, a: const u8[:], b: const u8[:]) {
    s.status.resize(0);
    s.status.append(a);
    s.status.append(b[..min(b.len, 512 - a.len)]);
}

// A song packed with --bank reads its samples from <name>.tunebank beside
// it, or from music.tunebank in its folder.
fn bank_path(path: const u8[:]) -> u8[>..] {
    var p: u8[>..] = [];
    p.append(path);
    if p.len > 5 && p[p.len - 5..] == ".tune" { p.resize(p.len - 5); }
    p.append(".tunebank");
    if file_exists(p) { return p; }
    p.resize(0);
    var split: i64 = 0;
    for i in path.len { if path[i] == '/' { split = i; } }
    p.append(path[..split]);
    p.append("/music.tunebank");
    if !file_exists(p) { p.resize(0); }
    return p;
}

// Loads the bank at `path` unless it is the one already loaded. Loading
// decodes every sample, so songs that share a bank share one load. An empty
// path unloads the bank.
fn use_bank(s: State&, path: const u8[:]) -> bool {
    if s.bank.id != 0 && s.bank_file == path { return true; }
    tune::unload_song_bank(s.bank);
    s.bank = tune::SongBank { 0 };
    s.bank_file.resize(0);
    if path.len == 0 { return true; }
    s.bank = tune::load_song_bank_file(path);
    if s.bank.id == 0 {
        set_status(s, "bank failed: ", tune::error());
        return false;
    }
    s.bank_file.append(path);
    return true;
}

// Loads the song at `s.path` and makes it the current one. If music is
// playing, it crossfades to the new song. The song it replaces stays loaded
// until the next load, since unloading it would cut its fade-out. A bank
// that is replaced is freed once no song uses it.
fn load(s: State&) -> bool {
    if !use_bank(s, bank_path(s.path)) { return false; }
    let song = tune::load_song_file(s.path, s.bank);
    if song.id == 0 {
        set_status(s, "load failed: ", tune::error());
        return false;
    }
    tune::unload_song(s.previous);
    s.previous = s.song;
    s.song = song;
    set_status(s, "loaded ", s.path);
    if tune::music_voice().id != 0 { play(s, CROSSFADE); }
    return true;
}

// Makes the loaded song the music. It does not restart a song that is
// already playing.
fn play(s: State&, crossfade: f32) {
    let voice = tune::music_play(s.song, tune::MusicOptions {
        crossfade: crossfade, intensity: s.intensity });
    if voice.id == 0 {
        set_status(s, "play failed: ", tune::error());
        return;
    }
    tune::set_song_filter(voice, s.lowpass, s.highpass);
}

// Plays the loaded song from its start.
fn restart(s: State&, paused: bool) {
    tune::music_stop(FADE);
    play(s, FADE);
    if paused { tune::pause(tune::music_voice()); }
}

// Loads `path`, or the smoke fixture when it cannot.
fn init(s: State&, path: const u8[:], autoplay: bool) {
    s.path.append(path);
    if !load(s) {
        let fallback = "tests/fixtures/smoke.tune";
        if file_exists(fallback) {
            s.path.resize(0);
            s.path.append(fallback);
            load(s);
        }
    }
    if autoplay && s.song.id != 0 { play(s, FADE); }
}

fn state_text(s: State&) -> const u8[:] {
    if s.song.id == 0 { return "no song"; }
    let voice = tune::music_voice();
    if tune::playing(voice) { return "playing"; }
    if tune::paused(voice) { return "paused"; }
    return "stopped";
}

fn song_buttons(ctx: ui::Context, s: State&) {
    let folders: const u8[:][1] = ["assets/songs"];
    for folder in folders {
        var listing: u8[>..] = [];
        if !list_dir(folder, listing) { continue; }
        var first: i64 = 0;
        var column = 0;
        for i in listing.len + 1 {
            if i == listing.len || listing[i] == '\n' {
                let name = listing[first..i];
                if name.len > 5 && name[name.len - 5..] == ".tune" {
                    if column == 0 { ui::layout_row_dynamic(ctx, 24.0, 2); }
                    if ui::button_label(ctx, name) {
                        s.path.resize(0);
                        s.path.append(folder);
                        s.path.append("/");
                        s.path.append(name);
                        s.load_now = true;
                    }
                    column = 1 - column;
                }
                first = i + 1;
            }
        }
    }
}

fn slider(ctx: ui::Context, title: const u8[:], value: f32&, lo: f32, hi: f32, step: f32,
          shown: const u8[:]) -> bool {
    ui::layout_row_dynamic(ctx, 20.0, 1);
    ui::label(ctx, title, ui::TEXT_LEFT);
    ui::layout_row_dynamic(ctx, 24.0, 1);
    let changed = ui::slider_float(ctx, lo, value, hi, step);
    ui::layout_row_dynamic(ctx, 16.0, 1);
    ui::label(ctx, str("  ", shown), ui::TEXT_LEFT);
    return changed;
}

// Draws the window's contents; call between ui::begin and ui::end.
fn draw(ctx: ui::Context, s: State&) {
    ui::layout_row_dynamic(ctx, 20.0, 1);
    ui::label(ctx, "Songs in the music slot. Picking another crossfades to it.",
              ui::TEXT_LEFT);

    // A path field and one Load button. Enter in the field loads too.
    let path_row: f32[2] = [0.82, 0.18];
    ui::layout_row(ctx, ui::DYNAMIC, 26.0, path_row);
    let edited = ui::edit_string(ctx, ui::EDIT_FIELD | ui::EDIT_SIG_ENTER, s.path,
                                 ui::FILTER_DEFAULT);
    if ui::button_label(ctx, "Load") || (edited & ui::EDIT_COMMITTED) != 0 {
        s.load_now = true;
    }
    song_buttons(ctx, s);

    ui::layout_row_dynamic(ctx, 1.0, 1);
    ui::label(ctx, "", ui::TEXT_LEFT);

    // Transport.
    let transport: f32[4] = [0.25, 0.25, 0.25, 0.25];
    ui::layout_row(ctx, ui::DYNAMIC, 28.0, transport);
    let voice = tune::music_voice();
    if tune::playing(voice) {
        if ui::button_label(ctx, "Pause") { tune::pause(voice); }
    } else if tune::paused(voice) {
        if ui::button_label(ctx, "Resume") { tune::resume(voice); }
    } else {
        if ui::button_label(ctx, "Play") { play(s, FADE); }
    }
    if ui::button_label(ctx, "Stop") { tune::music_stop(FADE); }
    if ui::button_label(ctx, "Restart") { restart(s, false); }
    if ui::button_label(ctx, "Restart paused") { restart(s, true); }

    // Status.
    ui::layout_row_dynamic(ctx, 20.0, 1);
    let mode = if tune::song_looping(s.song) { "loop" } else { "one-shot" };
    ui::label(ctx, str("song ", tune::song_rate(s.song), " Hz, ", mode, ", ",
                       number(tune::song_duration(s.song), 1), " s; device ",
                       tune::sample_rate(), " Hz"),
              ui::TEXT_LEFT);
    let peak = tune::bus_peak(tune::MUSIC);
    ui::label(ctx, str("state ", state_text(s), "; song voices ", tune::song_voices(voice),
                       "; at ", number(tune::position(voice), 1), " s; music peak ",
                       number(peak, 3)),
              ui::TEXT_LEFT);
    ui::prog(ctx, min((peak * 100.0) as i64, 100), 100, false);

    if slider(ctx, "Walzer intensity (track thresholds fade layers in)", s.intensity,
              0.0, 1.0, 0.01, number(s.intensity, 2)) {
        tune::music_set_intensity(s.intensity);
    }
    var filters = false;
    if slider(ctx, "Song low-pass (20 kHz = open)", s.lowpass, 200.0, OPEN_LOWPASS, 50.0,
              str(number(s.lowpass, 0), " Hz")) {
        filters = true;
    }
    if slider(ctx, "Song high-pass (0 Hz = open)", s.highpass, OPEN_HIGHPASS, 2000.0, 10.0,
              str(number(s.highpass, 0), " Hz")) {
        filters = true;
    }
    ui::layout_row_dynamic(ctx, 24.0, 2);
    if ui::button_label(ctx, "Open filters") {
        s.lowpass = OPEN_LOWPASS;
        s.highpass = OPEN_HIGHPASS;
        filters = true;
    }
    if ui::button_label(ctx, "Reset intensity") {
        s.intensity = DEFAULT_INTENSITY;
        tune::music_set_intensity(s.intensity);
    }
    if filters { tune::set_song_filter(voice, s.lowpass, s.highpass); }

    if s.status.len > 0 {
        ui::layout_row_dynamic(ctx, 20.0, 1);
        ui::label_colored(ctx, s.status, ui::TEXT_LEFT, ui::rgb(190, 210, 230));
    }
}

// Work the window asked for, done outside the ui pass.
fn after_frame(s: State&) {
    if s.load_now {
        s.load_now = false;
        load(s);
    }
}
