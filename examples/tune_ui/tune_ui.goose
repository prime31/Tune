// tune manual test: two windows over the tune engine. "song" loads
// packed Walzer songs and plays them in the music slot; "mixer" has the bus
// strips, bus effects, the fixture Ogg files, sfxr presets, a cue and a
// positional source.
//
// Build and run from the project root:
//   ./tools/build-ui.sh
//   ./zig-out/bin/tune-ui
//
// `--frames N` draws N frames and exits, for a smoke test; `--play` starts
// the song immediately; `--song PATH` picks the song to load first.

import std;
import os;
import gfx;
import ui;
import tune from "../..";
import .song_panel;
import .mixer_panel;

let WIDTH: i64 = 1320;
let HEIGHT: i64 = 800;

fn main() {
    var frames: i64 = -1;
    var autoplay = false;
    var start: u8[>..] = [];
    start.append("assets/songs/servus-astra.tune");
    let argv = args();
    for i in argv.len {
        if argv[i] == "--frames" && i + 1 < argv.len {
            let n, ok = parse_int(argv[i + 1]);
            if ok { frames = n; }
        } else if argv[i] == "--play" {
            autoplay = true;
        } else if argv[i] == "--song" && i + 1 < argv.len {
            start.resize(0);
            start.append(argv[i + 1]);
        }
    }

    guard gfx::open("tune manual test", WIDTH, HEIGHT, gfx::WINDOW_RESIZABLE) else {
        write_stderr(str("gfx: ", gfx::error(), "\n"));
        return;
    }
    defer gfx::close();
    // gfx draws in the screen's pixels, and a high-density display has more
    // of them than the window has points. Draw the ui at the size of the
    // system's own controls: 2 on a Retina display, 1 elsewhere.
    let screen = gfx::screen_size();
    let ui_scale = max(min(screen.x as f32 / WIDTH, 4.0), 1.0);
    let ctx = ui::create(16.0, ui_scale);
    guard ctx.id != 0 else {
        write_stderr(str("ui: ", ui::error(), "\n"));
        return;
    }
    defer ui::destroy(ctx);

    var colors = ui::default_color_table();
    colors[ui::COLOR_TOGGLE_CURSOR] = ui::rgb(120, 200, 140);
    ui::style_from_table(ctx, colors);

    guard tune::init() else {
        write_stderr(str("audio: ", tune::error(), "\n"));
        return;
    }
    defer tune::shutdown();

    var song = song_panel::State { .. };
    song_panel::init(song, start, autoplay);
    var mixer = mixer_panel::State { .. };
    mixer_panel::init(mixer);

    let window = ui::WINDOW_BORDER | ui::WINDOW_MOVABLE | ui::WINDOW_SCALABLE |
                 ui::WINDOW_TITLE | ui::WINDOW_MINIMIZABLE;
    var drawn: i64 = 0;

    while gfx::frame() {
        if gfx::key_pressed("Escape") { break; }
        ui::input_from_gfx(ctx);

        if ui::begin(ctx, "song", ui::rect(20, 20, 560, 760), window) {
            song_panel::draw(ctx, song);
        }
        ui::end(ctx);
        if ui::begin(ctx, "mixer", ui::rect(600, 20, 700, 760), window) {
            mixer_panel::draw(ctx, mixer);
        }
        ui::end(ctx);

        song_panel::after_frame(song);
        tune::update();

        gfx::begin_screen(float4 { 0.08, 0.10, 0.13, 1.0 });
        gfx::end_pass();
        ui::render(ctx);
        drawn++;
        if drawn == frames { break; }
    }

    if frames >= 0 {
        let saved = gfx::screenshot("/tmp/tune_ui.png");
        print("drew ", drawn, " frames; scale ", ui::scale(ctx), "; song playing ",
              tune::playing(tune::music_voice()), "; voices ", tune::active_voices(),
              "; music peak ", tune::bus_peak(tune::MUSIC), "; screenshot ", saved, "\n");
    } else {
        print("drew ", drawn, " frames\n");
    }
}
