// tune manual test: load packed songs, play them, and change the engine while
// they run. Built with Goose's ui module and the tune package host.
//
// Build and run from the project root:
//   ./tools/build-ui.sh
//   ./zig-out/bin/tune-ui
//
// `--frames N` draws N frames and exits, for a smoke test; `--play` starts
// playback immediately; `--song PATH` picks the song to load first.

import std;
import os;
import gfx;
import ui;
import tune from "..";
import tune.host;

fn append_error(status: u8[..512]&, prefix: const u8[:]) {
    var err: u8[..512] = [];
    err.resize(512, 0);
    let n = tune::host_error_into(err);
    status.resize(0);
    status.append(prefix);
    if n > 0 { status.append(err[..n]); }
    err.resize(0);
}

fn number(x: f32, decimals: i64) -> u8[>..] {
    var s: u8[>..] = [];
    format_flt(s, x, decimals);
    return s;
}

fn load_song(path: const u8[:], status: u8[..512]&, intensity: f32,
             lowpass: f32, highpass: f32) -> bool {
    var data: u8[>..] = [];
    if !read_file(path, data) {
        status.resize(0);
        status.append("cannot read ");
        status.append(path);
        return false;
    }
    // A song packed with --bank reads its samples from <name>.tunebank beside
    // it, or from music.tunebank in its folder. Load that first; otherwise
    // clear an old one.
    var bank_path: u8[..512] = [];
    bank_path.append(path);
    if bank_path.len > 5 && bank_path[bank_path.len - 5..] == ".tune" {
        bank_path.resize(bank_path.len - 5);
    }
    bank_path.append(".tunebank");
    if !file_exists(bank_path) {
        bank_path.resize(0);
        var split: i64 = 0;
        for i in path.len { if path[i] == '/' { split = i; } }
        bank_path.append(path[..split]);
        bank_path.append("/music.tunebank");
    }
    var bank: u8[>..] = [];
    if file_exists(bank_path) && read_file(bank_path, bank) {
        tune::host_set_bank(bank);
    } else {
        tune::host_clear_bank();
    }
    tune::host_set_intensity(intensity);
    tune::host_set_filter(lowpass, highpass);
    let ok = tune::host_load(data);
    if ok {
        status.resize(0);
        status.append("loaded ");
        status.append(path);
    } else {
        append_error(status, "load failed: ");
    }
    return ok;
}

fn main() {
    var frames: i64 = -1;
    var autoplay = false;
    var start: u8[>..] = [];
    start.append("fixtures/servus.tune");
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

    let start_width: i64 = 780;
    guard gfx::open("tune manual test", start_width, 680, gfx::WINDOW_RESIZABLE) else {
        write_stderr(str("gfx: ", gfx::error(), "\n"));
        return;
    }
    defer gfx::close();
    // gfx draws in the screen's pixels, and a high-density display has more
    // of them than the window has points. Draw the ui at the size of the
    // system's own controls: 2 on a Retina display, 1 elsewhere.
    let screen = gfx::screen_size();
    let ui_scale = max(min(screen.x as f32 / start_width, 4.0), 1.0);
    let ctx = ui::create(16.0, ui_scale);
    guard ctx.id != 0 else {
        write_stderr(str("ui: ", ui::error(), "\n"));
        return;
    }
    defer ui::destroy(ctx);
    defer tune::host_shutdown();

    var colors = ui::default_color_table();
    colors[ui::COLOR_TOGGLE_CURSOR] = ui::rgb(120, 200, 140);
    ui::style_from_table(ctx, colors);

    var path: u8[..512] = [];
    path.append(start);
    var status:    u8[..512] = [];
    var intensity: f32       = 0.7;
    var volume:    f32       = 1.0;
    var lowpass:   f32       = 20000.0;
    var highpass:  f32       = 0.0;
    var load_now = false;
    var drawn: i64 = 0;

    if !tune::host_init() {
        append_error(status, "audio init failed: ");
    } else if !load_song(path, status, intensity, lowpass, highpass) {
        let fallback = "fixtures/smoke.tune";
        if file_exists(fallback) {
            path.resize(0);
            path.append(fallback);
            load_song(path, status, intensity, lowpass, highpass);
        }
    }
    if autoplay { tune::host_play(); }

    let window = ui::WINDOW_BORDER | ui::WINDOW_MOVABLE | ui::WINDOW_SCALABLE |
                 ui::WINDOW_TITLE | ui::WINDOW_MINIMIZABLE;

    while gfx::frame() {
        if gfx::key_pressed("Escape") { break; }
        ui::input_from_gfx(ctx);

        if ui::begin(ctx, "tune manual test", ui::rect(30, 30, 720, 620), window) {
            ui::layout_row_dynamic(ctx, 20.0, 1);
            ui::label(ctx, "Packed .tune songs from the fixture folders. Playback and controls are live.",
                      ui::TEXT_LEFT);

            // A path field and one Load button. Enter in the field loads too.
            let path_row: f32[2] = [0.82, 0.18];
            ui::layout_row(ctx, ui::DYNAMIC, 26.0, path_row);
            let edited = ui::edit_string(ctx, ui::EDIT_FIELD | ui::EDIT_SIG_ENTER, path,
                                         ui::FILTER_DEFAULT);
            if ui::button_label(ctx, "Load") || (edited & ui::EDIT_COMMITTED) != 0 {
                load_now = true;
            }

            // Every .tune in the fixture folders gets a button.
            let folders: const u8[:][2] = ["fixtures", "fixtures/examples"];
            for folder in folders {
                var listing: u8[>..] = [];
                if list_dir(folder, listing) {
                    var start: i64 = 0;
                    var column = 0;
                    for i in listing.len + 1 {
                        if i == listing.len || listing[i] == '\n' {
                            let name = listing[start..i];
                            if name.len > 5 && name[name.len - 5..] == ".tune" {
                                if column == 0 { ui::layout_row_dynamic(ctx, 24.0, 2); }
                                if ui::button_label(ctx, name) {
                                    path.resize(0);
                                    path.append(folder);
                                    path.append("/");
                                    path.append(name);
                                    load_now = true;
                                }
                                column = 1 - column;
                            }
                            start = i + 1;
                        }
                    }
                }
            }

            ui::layout_row_dynamic(ctx, 1.0, 1);
            ui::label(ctx, "", ui::TEXT_LEFT);

            // Transport.
            let transport: f32[4] = [0.25, 0.25, 0.25, 0.25];
            ui::layout_row(ctx, ui::DYNAMIC, 28.0, transport);
            if tune::host_playing() {
                if ui::button_label(ctx, "Pause") { tune::host_pause(); }
            } else {
                if ui::button_label(ctx, "Play") { tune::host_play(); }
            }
            if ui::button_label(ctx, "Stop") { tune::host_stop(); }
            if ui::button_label(ctx, "Restart") { tune::host_restart(true); }
            if ui::button_label(ctx, "Restart paused") { tune::host_restart(false); }

            // Status.
            ui::layout_row_dynamic(ctx, 20.0, 1);
            let mode = if tune::host_looping() { "loop" } else { "one-shot" };
            var dur: u8[>..] = [];
            format_flt(dur, tune::host_duration(), 1);
            ui::label(ctx, str("file ", tune::host_file_rate(), " Hz, ", mode, ", ", dur,
                               " s; device ", tune::host_device_rate(), " Hz"),
                      ui::TEXT_LEFT);
            let state = if !tune::host_loaded() { "no song" }
                        else if tune::host_finished() { "finished" }
                        else if tune::host_paused() { "paused" }
                        else if tune::host_playing() { "playing" }
                        else { "stopped" };
            var peak: u8[>..] = [];
            var rms:  u8[>..] = [];
            format_flt(peak, tune::host_peak(), 3);
            format_flt(rms, tune::host_rms(), 3);
            ui::label(ctx, str("state ", state, "; voices ", tune::host_active_voices(),
                               "; peak ", peak, "; rms ", rms),
                      ui::TEXT_LEFT);
            ui::prog(ctx, min((tune::host_peak() * 100.0) as i64, 100), 100, false);

            // Live intensity.
            ui::layout_row_dynamic(ctx, 20.0, 1);
            ui::label(ctx, "Walzer intensity (track thresholds fade layers in)", ui::TEXT_LEFT);
            ui::layout_row_dynamic(ctx, 24.0, 1);
            if ui::slider_float(ctx, 0.0, intensity, 1.0, 0.01) {
                tune::host_set_intensity(intensity);
            }
            ui::layout_row_dynamic(ctx, 16.0, 1);
            ui::label(ctx, str("  ", number(intensity, 2)), ui::TEXT_LEFT);

            // Master output gain.
            ui::layout_row_dynamic(ctx, 20.0, 1);
            ui::label(ctx, "Master volume", ui::TEXT_LEFT);
            ui::layout_row_dynamic(ctx, 24.0, 1);
            if ui::slider_float(ctx, 0.0, volume, 2.0, 0.01) {
                tune::host_set_volume(volume);
            }
            ui::layout_row_dynamic(ctx, 16.0, 1);
            ui::label(ctx, str("  ", number(volume, 2)), ui::TEXT_LEFT);

            // Master filters. 20 kHz on the low-pass and 0 Hz on the high-pass
            // are the open positions.
            ui::layout_row_dynamic(ctx, 20.0, 1);
            ui::label(ctx, "Master low-pass (20 kHz = open)", ui::TEXT_LEFT);
            ui::layout_row_dynamic(ctx, 24.0, 1);
            var filters_changed = false;
            if ui::slider_float(ctx, 200.0, lowpass, 20000.0, 50.0) {
                filters_changed = true;
            }
            ui::layout_row_dynamic(ctx, 16.0, 1);
            ui::label(ctx, str("  ", number(lowpass, 0), " Hz"), ui::TEXT_LEFT);
            ui::layout_row_dynamic(ctx, 20.0, 1);
            ui::label(ctx, "Master high-pass (0 Hz = open)", ui::TEXT_LEFT);
            ui::layout_row_dynamic(ctx, 24.0, 1);
            if ui::slider_float(ctx, 0.0, highpass, 2000.0, 10.0) {
                filters_changed = true;
            }
            ui::layout_row_dynamic(ctx, 16.0, 1);
            ui::label(ctx, str("  ", number(highpass, 0), " Hz"), ui::TEXT_LEFT);
            if filters_changed { tune::host_set_filter(lowpass, highpass); }

            ui::layout_row_dynamic(ctx, 24.0, 3);
            if ui::button_label(ctx, "Open filters") {
                lowpass = 20000.0;
                highpass = 0.0;
                tune::host_set_filter(lowpass, highpass);
            }
            if ui::button_label(ctx, "Reset intensity") {
                intensity = 0.7;
                tune::host_set_intensity(intensity);
            }
            if ui::button_label(ctx, "Unity volume") {
                volume = 1.0;
                tune::host_set_volume(volume);
            }

            if status.len > 0 {
                ui::layout_row_dynamic(ctx, 20.0, 1);
                ui::label_colored(ctx, status, ui::TEXT_LEFT, ui::rgb(190, 210, 230));
            }
        }
        ui::end(ctx);

        if load_now {
            load_now = false;
            load_song(path, status, intensity, lowpass, highpass);
        }

        gfx::begin_screen(float4 { 0.08, 0.10, 0.13, 1.0 });
        gfx::end_pass();
        ui::render(ctx);
        drawn++;
        if drawn == frames { break; }
    }

    if frames >= 0 {
        let saved = gfx::screenshot("/tmp/tune_ui.png");
        print("drew ", drawn, " frames; scale ", ui::scale(ctx), "; playing ",
              tune::host_playing(), "; voices ", tune::host_active_voices(),
              "; peak ", tune::host_peak(), "; screenshot ", saved, "\n");
    } else {
        print("drew ", drawn, " frames\n");
    }
}
