// A Goose-side smoke test of the package API. Build from the project root:
//   goose build tests/tune_goose_smoke.goose
//   ./tests/tune_goose_smoke
import std;
import os;
import tune from "..";

fn main() {
    var data: u8[>..] = [];
    if !read_file("fixtures/smoke.tune", data) {
        print("cannot read fixtures/smoke.tune\n");
        return;
    }
    let engine = tune::create(48000);
    assert(engine != 0);
    defer tune::destroy(engine);
    if !tune::load(engine, data) {
        print("load failed: ", tune::error(engine), "\n");
        return;
    }
    // load copies; reusing the caller's buffer must not affect playback.
    data.resize(0);
    data.append("not a tune file");
    assert(!tune::is_finished(0));
    assert(tune::duration(engine) > 0.0);
    assert(tune::sample_rate(engine) == 48000);
    assert(tune::loop_frames(engine) > 0);
    assert(tune::is_looping(engine));

    tune::set_intensity(engine, 0.7);
    tune::set_filter(engine, 800.0, 300.0);
    var out: f32[512] = [0.0; 512];
    assert(tune::render(engine, out));
    var peak: f32 = 0.0;
    for s in out {
        let a = if s < 0.0 { -s } else { s };
        if a > peak { peak = a; }
    }
    assert(peak > 0.0);
    print("goose core: rate ", tune::sample_rate(engine), ", voices ",
          tune::active_voices(engine), ", peak ", peak, "\n");

    assert(tune::reset(engine));
    assert(tune::render_add(engine, out));
    print("goose core: reset and render_add ok\n");
}
