// A Goose-side smoke test of the Walzer song core. Build from the project root:
//   goose build tests/walzer_goose_smoke.goose
//   ./tests/walzer_goose_smoke
import std;
import tune from "..";
import tune.walzer;

fn main() {
    let engine = tune::walzer_create(48000);
    assert(engine != 0);
    defer tune::walzer_destroy(engine);

    // A file that is not there fails and says which.
    assert(!tune::walzer_load_file(engine, "tests/fixtures/missing.tune"));
    assert(tune::walzer_error(engine) == "cannot read tests/fixtures/missing.tune");
    assert(!tune::walzer_load_file(0, "tests/fixtures/smoke.tune"));
    assert(tune::walzer_error(0) == "no engine");

    if !tune::walzer_load_file(engine, "tests/fixtures/smoke.tune") {
        print("load failed: ", tune::walzer_error(engine), "\n");
        return;
    }
    assert(!tune::walzer_is_finished(0));
    assert(tune::walzer_duration(engine) > 0.0);
    assert(tune::walzer_sample_rate(engine) == 48000);
    assert(tune::walzer_loop_frames(engine) > 0);
    assert(tune::walzer_is_looping(engine));

    tune::walzer_set_intensity(engine, 0.7);
    tune::walzer_set_filter(engine, 800.0, 300.0);
    var out: f32[512] = [0.0; 512];
    assert(tune::walzer_render(engine, out));
    var peak: f32 = 0.0;
    for s in out {
        let a = if s < 0.0 { -s } else { s };
        if a > peak { peak = a; }
    }
    assert(peak > 0.0);
    print("goose walzer: rate ", tune::walzer_sample_rate(engine), ", voices ",
          tune::walzer_active_voices(engine), ", peak ", peak, "\n");

    assert(tune::walzer_reset(engine));
    assert(tune::walzer_render_add(engine, out));
    print("goose walzer: reset and render_add ok\n");
}
