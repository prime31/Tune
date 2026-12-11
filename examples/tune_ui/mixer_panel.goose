// The mixer window of the manual-test UI: bus strips, bus effect chains,
// the fixture Ogg files, sfxr presets, a cue with variants, jitter, a
// cooldown and a voice cap, and a positional source to move around.
namespace mixer_panel;

import std;
import os;
import ui;
import vec;
import tune from "../..";

let BUS_COUNT: i64 = 5;
let SOUND_FOLDER: const u8[:] = "assets/sounds";
let MAX_CLIPS: i64 = 16;
// Seconds the stop buttons fade over.
let FADE: f32 = 0.1;
// The loop the positional source plays, and how far its sliders reach. The
// engine's default distances are 1 and 50.
let SPATIAL_SOUND: const u8[:] = "assets/sounds/drum_loop.ogg";
let SPATIAL_REACH: f32 = 60.0;

struct Strip {
    volume: f32 = 1.0,
    pan: f32 = 0.0,
    pitch: f32 = 1.0,
    muted: bool,
    paused: bool,
}

// One fixture file, loaded both ways.
struct Clip {
    name: u8[..64],
    decoded: tune::Sound,
    streamed: tune::Sound,
}

struct State {
    strips: Strip[5],
    // The effect in each bus's chain slot; kind -1 is empty.
    effects: tune::Effect[20],
    effect_bus: i64 = 1,
    effect_kind: i64 = 3,

    clips: Clip[..16],
    play_bus: i64 = 1,
    looping: bool,
    streamed: bool,
    voice_lowpass: bool,
    last: tune::Voice,

    cue_set: tune::CueSet,
    cue: tune::Cue,
    volume_jitter: f32 = 0.3,
    pitch_jitter: f32 = 0.15,
    pan_jitter: f32 = 0.5,
    cooldown: f32 = 0.1,
    cap: i64 = 3,
    steal_oldest: bool = true,
    cue_status: u8[..128],

    spatial_sound: tune::Sound,
    spatial_voice: tune::Voice,
    spatial_x: f32 = 10.0,
    spatial_z: f32 = 0.0,
}

fn number(x: f64, decimals: i64) -> u8[>..] {
    var s: u8[>..] = [];
    format_flt(s, x, decimals);
    return s;
}

fn bus_names() -> const u8[:][5] { ["master", "sfx", "ui", "ambience", "music"] }

fn effect_names() -> const u8[:][6] {
    ["lowpass", "highpass", "delay", "reverb", "phaser", "tremolo"]
}

fn preset_names() -> const u8[:][11] {
    ["coin", "laser", "explosion", "power up", "hit", "jump", "blip", "synth", "tone",
     "click", "random"]
}

fn default_effect(kind: i64) -> tune::Effect {
    if kind == tune::LOWPASS { return tune::lowpass(); }
    if kind == tune::HIGHPASS { return tune::highpass(); }
    if kind == tune::DELAY { return tune::delay(); }
    if kind == tune::REVERB { return tune::reverb(); }
    if kind == tune::PHASER { return tune::phaser(); }
    return tune::tremolo();
}

// --- setup -------------------------------------------------------------

fn load_clips(s: State&) {
    var listing: u8[>..] = [];
    if !list_dir(SOUND_FOLDER, listing) { return; }
    var first: i64 = 0;
    for i in listing.len + 1 {
        if i == listing.len || listing[i] == '\n' {
            let name = listing[first..i];
            first = i + 1;
            if name.len <= 4 || name.len > 64 || name[name.len - 4..] != ".ogg" { continue; }
            if s.clips.len == MAX_CLIPS { return; }
            let path = str(SOUND_FOLDER, "/", name);
            var clip = Clip { decoded: tune::load_ogg_file(path),
                              streamed: tune::load_ogg_file(path, true), .. };
            if clip.decoded.id == 0 || clip.streamed.id == 0 { continue; }
            clip.name.append(name);
            s.clips.push(clip);
        }
    }
}

// An impact cue: a gunshot and two sfxr presets, never the same twice
// running, with rolled volume, pitch and pan.
fn make_cue(s: State&) {
    s.cue_set = tune::cue_set_create();
    s.cue = tune::cue_create(s.cue_set, cue_options(s, default<tune::CueOptions>()));
    tune::cue_add_ogg_file(s.cue, str(SOUND_FOLDER, "/gunshot.ogg"));
    tune::cue_add_sfxr(s.cue, tune::HIT_HURT);
    tune::cue_add_sfxr(s.cue, tune::EXPLOSION);
}

// `o` with the panel's controls applied.
fn cue_options(s: State&, o: tune::CueOptions) -> tune::CueOptions {
    var r = o;
    r.volume_min = 1.0 - s.volume_jitter;
    r.volume_max = 1.0;
    r.pitch_min = 1.0 - s.pitch_jitter;
    r.pitch_max = 1.0 + s.pitch_jitter;
    r.pan_min = -s.pan_jitter;
    r.pan_max = s.pan_jitter;
    r.cooldown = s.cooldown;
    r.max_voices = s.cap;
    r.steal_oldest = s.steal_oldest;
    return r;
}

fn init(s: State&) {
    for i in s.effects.len { s.effects[i] = tune::Effect { kind: -1 }; }
    load_clips(s);
    make_cue(s);
    s.spatial_sound = tune::load_ogg_file(SPATIAL_SOUND);
}

// --- sections ----------------------------------------------------------

fn bus_strips(ctx: ui::Context, s: State&) {
    let names = bus_names();
    let row: f32[7] = [0.13, 0.2, 0.2, 0.2, 0.09, 0.09, 0.09];
    for b in BUS_COUNT {
        let st = &s.strips[b];
        ui::layout_row(ctx, ui::DYNAMIC, 24.0, row);
        ui::label(ctx, names[b], ui::TEXT_LEFT);
        if ui::property_float(ctx, "vol", 0.0, st.volume, 2.0, 0.05, 0.005) {
            tune::bus_set_volume(b, st.volume);
        }
        if ui::property_float(ctx, "pan", -1.0, st.pan, 1.0, 0.1, 0.005) {
            tune::bus_set_pan(b, st.pan);
        }
        if ui::property_float(ctx, "pitch", 0.25, st.pitch, 4.0, 0.05, 0.005) {
            tune::bus_set_pitch(b, st.pitch);
        }
        let muted = ui::check_label(ctx, "M", st.muted);
        if muted != st.muted {
            st.muted = muted;
            tune::bus_set_muted(b, muted);
        }
        let paused = ui::check_label(ctx, "P", st.paused);
        if paused != st.paused {
            st.paused = paused;
            tune::bus_set_paused(b, paused);
        }
        ui::prog(ctx, min((tune::bus_peak(b) * 100.0) as i64, 100), 100, false);
    }
    ui::layout_row_dynamic(ctx, 20.0, 1);
    ui::label(ctx, str("voices ", tune::active_voices(), "; master rms ",
                       number(tune::master_rms(), 3), "; audio time ",
                       number(tune::time(), 1), " s"),
              ui::TEXT_LEFT);
}

// A parameter's label and range: field order matches tune::Effect's a, b, c.
fn param(ctx: ui::Context, kind: i64, i: i64, value: f32&) -> bool {
    var name = "";
    var lo: f32 = 0.0;
    var hi: f32 = 1.0;
    var step: f32 = 0.01;
    if kind == tune::LOWPASS || kind == tune::HIGHPASS {
        name = "cutoff";
        lo = if kind == tune::LOWPASS { 10.0 } else { 0.0 };
        hi = if kind == tune::LOWPASS { 20000.0 } else { 5000.0 };
        step = 10.0;
    } else if kind == tune::DELAY {
        if i == 0 { name = "time"; lo = 0.01; hi = 2.0; }
        else if i == 1 { name = "feedback"; hi = 0.95; }
        else { name = "wet"; }
    } else if kind == tune::REVERB {
        if i == 0 { name = "time"; lo = 0.05; hi = 10.0; step = 0.05; }
        else if i == 1 { name = "damping"; }
        else { name = "wet"; }
    } else if kind == tune::PHASER {
        if i == 0 { name = "rate"; hi = 5.0; }
        else if i == 1 { name = "depth"; hi = 0.95; }
        else { name = "feedback"; hi = 0.95; }
    } else {
        if i == 0 { name = "rate"; hi = 20.0; step = 0.1; }
        else { name = "depth"; }
    }
    return ui::property_float(ctx, name, lo, value, hi, step, step * 0.5);
}

fn param_count(kind: i64) -> i64 {
    if kind == tune::LOWPASS || kind == tune::HIGHPASS { return 1; }
    if kind == tune::TREMOLO { return 2; }
    return 3;
}

fn effect_chain(ctx: ui::Context, s: State&) {
    let combo_size = float2 { 200.0, 200.0 };
    ui::layout_row_dynamic(ctx, 24.0, 3);
    ui::label(ctx, "bus", ui::TEXT_LEFT);
    s.effect_bus = ui::combo(ctx, bus_names(), s.effect_bus, 22, combo_size);
    ui::label(ctx, "", ui::TEXT_LEFT);

    let b = s.effect_bus;
    let names = effect_names();
    for slot in tune::MAX_EFFECTS {
        let e = &s.effects[b * tune::MAX_EFFECTS + slot];
        if e.kind < 0 { continue; }
        let row: f32[5] = [0.14, 0.22, 0.22, 0.22, 0.2];
        ui::layout_row(ctx, ui::DYNAMIC, 24.0, row);
        ui::label(ctx, str(slot, ": ", names[e.kind]), ui::TEXT_LEFT);
        var changed = false;
        let n = param_count(e.kind);
        if param(ctx, e.kind, 0, e.a) { changed = true; }
        if n > 1 { if param(ctx, e.kind, 1, e.b) { changed = true; } } else { ui::label(ctx, "", ui::TEXT_LEFT); }
        if n > 2 { if param(ctx, e.kind, 2, e.c) { changed = true; } } else { ui::label(ctx, "", ui::TEXT_LEFT); }
        if changed { tune::bus_set_effect(b, slot, e); }
        if ui::button_label(ctx, "Remove") {
            tune::bus_remove_effect(b, slot);
            e.kind = -1;
        }
    }

    ui::layout_row_dynamic(ctx, 24.0, 3);
    ui::label(ctx, "effect", ui::TEXT_LEFT);
    s.effect_kind = ui::combo(ctx, names, s.effect_kind, 22, combo_size);
    if ui::button_label(ctx, "Add") {
        let e = default_effect(s.effect_kind);
        let slot = tune::bus_add_effect(b, e);
        if slot >= 0 { s.effects[b * tune::MAX_EFFECTS + slot] = e; }
    }
}

fn last_voice(ctx: ui::Context, s: State&) {
    let v = s.last;
    let row: f32[4] = [0.4, 0.2, 0.2, 0.2];
    ui::layout_row(ctx, ui::DYNAMIC, 24.0, row);
    let state = if tune::playing(v) { "playing" } else if tune::paused(v) { "paused" }
                else { "ended" };
    ui::label(ctx, str("last voice: ", state, " ", number(tune::position(v), 2), " / ",
                       number(tune::duration(v), 2), " s"),
              ui::TEXT_LEFT);
    if tune::paused(v) {
        if ui::button_label(ctx, "Resume") { tune::resume(v); }
    } else {
        if ui::button_label(ctx, "Pause") { tune::pause(v); }
    }
    if ui::button_label(ctx, "Stop") { tune::stop(v, FADE); }
    if ui::button_label(ctx, "Stop all") { tune::stop_all(FADE); }

    // Seeking by dragging the position.
    let length = tune::duration(v) as f32;
    if length > 0.0 {
        ui::layout_row_dynamic(ctx, 20.0, 1);
        var at = tune::position(v) as f32;
        if ui::slider_float(ctx, 0.0, at, length, 0.01) { tune::seek(v, at); }
    }
}

fn clips(ctx: ui::Context, s: State&) {
    let combo_size = float2 { 200.0, 200.0 };
    ui::layout_row_dynamic(ctx, 24.0, 4);
    s.play_bus = ui::combo(ctx, bus_names(), s.play_bus, 22, combo_size);
    s.looping = ui::check_label(ctx, "loop", s.looping);
    s.streamed = ui::check_label(ctx, "stream", s.streamed);
    s.voice_lowpass = ui::check_label(ctx, "voice lowpass", s.voice_lowpass);

    for c, i in s.clips {
        if i % 3 == 0 { ui::layout_row_dynamic(ctx, 24.0, 3); }
        if ui::button_label(ctx, c.name) {
            let source = if s.streamed { c.streamed } else { c.decoded };
            s.last = tune::play(source, tune::PlayOptions { bus: s.play_bus,
                                                              looping: s.looping });
            if s.voice_lowpass { tune::voice_add_effect(s.last, tune::lowpass(700.0)); }
        }
    }
    if s.clips.len == 0 {
        ui::layout_row_dynamic(ctx, 20.0, 1);
        ui::label(ctx, str("no .ogg files in ", SOUND_FOLDER), ui::TEXT_LEFT);
    }
    last_voice(ctx, s);
}

fn sfxr_buttons(ctx: ui::Context, s: State&) {
    let names = preset_names();
    for p in tune::PRESET_COUNT {
        if p % 4 == 0 { ui::layout_row_dynamic(ctx, 24.0, 4); }
        if ui::button_label(ctx, names[p]) {
            s.last = tune::play_sfxr(p, tune::PlayOptions { bus: s.play_bus });
        }
    }
}

fn cue_panel(ctx: ui::Context, s: State&) {
    ui::layout_row_dynamic(ctx, 20.0, 1);
    ui::label(ctx, "impact: gunshot, hit and explosion; no variant twice running",
              ui::TEXT_LEFT);
    var changed = false;
    ui::layout_row_dynamic(ctx, 24.0, 2);
    if ui::property_float(ctx, "volume jitter", 0.0, s.volume_jitter, 1.0, 0.05, 0.005) {
        changed = true;
    }
    if ui::property_float(ctx, "pitch jitter", 0.0, s.pitch_jitter, 0.9, 0.05, 0.005) {
        changed = true;
    }
    if ui::property_float(ctx, "pan jitter", 0.0, s.pan_jitter, 1.0, 0.05, 0.005) {
        changed = true;
    }
    if ui::property_float(ctx, "cooldown s", 0.0, s.cooldown, 1.0, 0.01, 0.002) {
        changed = true;
    }
    if ui::property_int(ctx, "max voices", 0, s.cap, 16, 1, 0.1) { changed = true; }
    let steal = ui::check_label(ctx, "steal oldest (else reject)", s.steal_oldest);
    if steal != s.steal_oldest {
        s.steal_oldest = steal;
        changed = true;
    }
    if changed { tune::cue_configure(s.cue, cue_options(s, tune::cue_options(s.cue))); }

    ui::layout_row_dynamic(ctx, 28.0, 3);
    var fired: i64 = 0;
    var tries: i64 = 0;
    if ui::button_label(ctx, "Trigger") { tries = 1; }
    if ui::button_label(ctx, "Trigger x5") { tries = 5; }
    if ui::button_label(ctx, "Stop cue") { tune::cue_stop(s.cue, FADE); }
    for t in tries {
        let v = tune::cue_play(s.cue);
        if v.id != 0 {
            fired++;
            s.last = v;
        }
    }
    if tries > 0 {
        s.cue_status.resize(0);
        s.cue_status.append(str(fired, " of ", tries, " played"));
        if fired < tries {
            s.cue_status.append("; ");
            let why = tune::error();
            s.cue_status.append(why[..min(why.len, 100)]);
        }
    }
    ui::layout_row_dynamic(ctx, 20.0, 1);
    ui::label(ctx, str("live voices ", tune::cue_live_voices(s.cue), "; ", s.cue_status),
              ui::TEXT_LEFT);
}

// A looping source on the ground plane (x right, -z ahead), heard by the
// listener at the origin facing -z: it fades with its distance and pans to
// its side.
fn spatial_panel(ctx: ui::Context, s: State&) {
    let row: f32[2] = [0.25, 0.75];
    ui::layout_row(ctx, ui::DYNAMIC, 24.0, row);
    var moved = false;
    ui::label(ctx, str("source x ", number(s.spatial_x, 1)), ui::TEXT_LEFT);
    if ui::slider_float(ctx, -SPATIAL_REACH, s.spatial_x, SPATIAL_REACH, 0.5) { moved = true; }
    ui::label(ctx, str("source z ", number(s.spatial_z, 1)), ui::TEXT_LEFT);
    if ui::slider_float(ctx, -SPATIAL_REACH, s.spatial_z, SPATIAL_REACH, 0.5) { moved = true; }
    if moved { tune::set_position(s.spatial_voice, float3 { s.spatial_x, 0.0, s.spatial_z }); }

    ui::layout_row_dynamic(ctx, 24.0, 2);
    if tune::alive(s.spatial_voice) {
        if ui::button_label(ctx, "Stop source") { tune::stop(s.spatial_voice, FADE); }
    } else if ui::button_label(ctx, "Play source") {
        s.spatial_voice = tune::play_at(s.spatial_sound, float3 { s.spatial_x, 0.0, s.spatial_z },
                                        tune::PlayOptions { bus: tune::AMBIENCE,
                                                            looping: true, fade_in: FADE });
    }
    if ui::button_label(ctx, "Source to listener") {
        s.spatial_x = 0.0;
        s.spatial_z = 0.0;
        tune::set_position(s.spatial_voice, float3_0);
    }

    let distance = sqrt(s.spatial_x * s.spatial_x + s.spatial_z * s.spatial_z);
    let side = if s.spatial_x < 0.0 { "left" } else if s.spatial_x > 0.0 { "right" }
               else { "centre" };
    ui::layout_row_dynamic(ctx, 20.0, 1);
    ui::label(ctx, str("listener at the origin facing -z; source ", number(distance, 1), " away, ", side),
              ui::TEXT_LEFT);
    ui::label(ctx, "full level within 1, silent from 50", ui::TEXT_LEFT);
    if s.spatial_sound.id == 0 {
        ui::label(ctx, str("no ", SPATIAL_SOUND), ui::TEXT_LEFT);
    }
}

// Draws the window's contents; call between ui::begin and ui::end.
fn draw(ctx: ui::Context, s: State&) {
    if ui::tree_push(ctx, ui::TREE_TAB, "Buses", ui::MAXIMIZED) {
        bus_strips(ctx, s);
        ui::tree_pop(ctx);
    }
    if ui::tree_push(ctx, ui::TREE_TAB, "Bus effects", ui::MAXIMIZED) {
        effect_chain(ctx, s);
        ui::tree_pop(ctx);
    }
    if ui::tree_push(ctx, ui::TREE_TAB, "Ogg files", ui::MAXIMIZED) {
        clips(ctx, s);
        ui::tree_pop(ctx);
    }
    if ui::tree_push(ctx, ui::TREE_TAB, "sfxr", ui::MAXIMIZED) {
        sfxr_buttons(ctx, s);
        ui::tree_pop(ctx);
    }
    if ui::tree_push(ctx, ui::TREE_TAB, "Cue", ui::MAXIMIZED) {
        cue_panel(ctx, s);
        ui::tree_pop(ctx);
    }
    if ui::tree_push(ctx, ui::TREE_TAB, "Spatial", ui::MAXIMIZED) {
        spatial_panel(ctx, s);
        ui::tree_pop(ctx);
    }
}
