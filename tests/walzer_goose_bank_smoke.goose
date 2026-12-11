// Check the shared sample bank from Goose. Build and run from the project
// root:
//   goose build tests/walzer_goose_bank_smoke.goose
//   ./tests/walzer_goose_bank_smoke
// The song in tests/fixtures/bank/ carries no PCM; it reads it from the bank.
import std;
import tune from "..";
import tune.walzer;

let BANK: const u8[:] = "tests/fixtures/bank/smoke.tunebank";
let SONG: const u8[:] = "tests/fixtures/bank/smoke.tune";

fn main() {
    // A file that is not a bank, or is not there, fails and says why.
    assert(tune::walzer_bank_create_file(SONG) == 0);
    assert(index_of(tune::walzer_bank_error(), "sample bank") >= 0);
    assert(tune::walzer_bank_create_file("tests/fixtures/missing.tunebank") == 0);
    assert(tune::walzer_bank_error() == "cannot read tests/fixtures/missing.tunebank");

    // The bank is decoded here, once. It outlives the engine that uses it.
    let samples = tune::walzer_bank_create_file(BANK);
    if samples == 0 {
        print("bank failed: ", tune::walzer_bank_error(), "\n");
        return;
    }
    defer tune::walzer_bank_destroy(samples);

    let engine = tune::walzer_create(48000);
    assert(engine != 0);
    defer tune::walzer_destroy(engine);

    // Without the bank, the song must fail and say why.
    assert(!tune::walzer_load_file(engine, SONG));
    let message = tune::walzer_error(engine);
    assert(index_of(message, "sample bank") >= 0);

    tune::walzer_set_bank(engine, samples);
    if !tune::walzer_load_file(engine, SONG) {
        print("bank load failed: ", tune::walzer_error(engine), "\n");
        return;
    }
    tune::walzer_set_intensity(engine, 0.7);
    var out: f32[512] = [0.0; 512];
    assert(tune::walzer_render(engine, out));
    var peak: f32 = 0.0;
    for s in out {
        let a = if s < 0.0 { -s } else { s };
        if a > peak { peak = a; }
    }
    assert(peak > 0.0);
    print("goose bank: peak ", peak, "\n");

    // Clearing the bank unloads the song, and the song needs it again.
    tune::walzer_set_bank(engine, 0);
    assert(!tune::walzer_load_file(engine, SONG));

    // The engine shares one bank among the songs that use it.
    assert(tune::init_offline(48000));
    defer tune::shutdown();
    assert(tune::load_song_file(SONG).id == 0);
    let shared = tune::load_song_bank_file(BANK);
    assert(shared.id != 0);
    let banked = tune::load_song_file(SONG, shared);
    if banked.id == 0 {
        print("engine bank load failed: ", tune::error(), "\n");
        return;
    }
    let voice = tune::play_song(banked);
    var mix: f32[1024] = [0.0; 1024];
    var loudest: f32 = 0.0;
    for b in 20 {
        assert(tune::render(mix));
        for s in mix {
            let a = if s < 0.0 { -s } else { s };
            if a > loudest { loudest = a; }
        }
    }
    assert(tune::playing(voice));
    assert(loudest > 0.0);
    print("goose tune: banked song plays, ", tune::song_duration(banked), " s\n");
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
