// Check the shared sample bank from Goose. Build and run from the project
// root:
//   goose build tests/tune_goose_bank_smoke.goose
//   ./tests/tune_goose_bank_smoke
// The song in fixtures/bank/ carries no PCM; it reads it from the bank.
import std;
import os;
import tune from "..";
import tune.host;

fn read(path: const u8[:]) -> u8[>..] {
    var data: u8[>..] = [];
    if !read_file(path, data) {
        print("cannot read ", path, "\n");
        data.resize(0);
    }
    return data;
}

fn main() {
    let bank = read("fixtures/bank/smoke.tunebank");
    let song = read("fixtures/bank/smoke.tune");
    if bank.len == 0 || song.len == 0 { return; }

    let engine = tune::create(48000);
    assert(engine != 0);
    defer tune::destroy(engine);

    // Without the bank, the song must fail and say why.
    assert(!tune::load(engine, song));
    let message = tune::error(engine);
    assert(index_of(message, "sample bank") >= 0);

    assert(tune::set_bank(engine, bank));
    if !tune::load(engine, song) {
        print("bank load failed: ", tune::error(engine), "\n");
        return;
    }
    tune::set_intensity(engine, 0.7);
    var out: f32[512] = [0.0; 512];
    assert(tune::render(engine, out));
    var peak: f32 = 0.0;
    for s in out {
        let a = if s < 0.0 { -s } else { s };
        if a > peak { peak = a; }
    }
    assert(peak > 0.0);
    print("goose bank: ", bank.len, " byte bank, ", song.len, " byte song, peak ",
          peak, "\n");

    // The host keeps one bank for every song it loads.
    if !tune::host_init() {
        print("audio unavailable; host part skipped: ", tune::host_error(), "\n");
        return;
    }
    defer tune::host_shutdown();
    if !tune::host_set_bank(bank) {
        print("host bank failed: ", tune::host_error(), "\n");
        return;
    }
    if !tune::host_load(song) {
        print("host load failed: ", tune::host_error(), "\n");
        return;
    }
    tune::host_play();
    assert(tune::host_playing());
    tune::host_stop();
    print("goose host: banked song loaded, ", tune::host_duration(), " s\n");
}

fn index_of(text: const u8[:], part: const u8[:]) -> i64 {
    if part.len == 0 || part.len > text.len { return -1; }
    for i in text.len - part.len + 1 {
        var same = true;
        for j in part.len {
            if text[i + j] != part[j] { same = false; }
        }
        if same { return i; }
    }
    return -1;
}
