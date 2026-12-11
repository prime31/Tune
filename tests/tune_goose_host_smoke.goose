// Exercise the package host controls. Build and run from the project root:
//   goose build tests/tune_goose_host_smoke.goose
//   ./tests/tune_goose_host_smoke
// It skips cleanly when the machine has no audio device.
import std;
import os;
import tune from "..";
import tune.host;

fn main() {
    if !tune::host_init() {
        print("audio unavailable; host test skipped: ", tune::host_error(), "\n");
        return;
    }
    defer tune::host_shutdown();

    var data: u8[>..] = [];
    if !read_file("fixtures/smoke.tune", data) {
        print("cannot read fixtures/smoke.tune\n");
        return;
    }
    assert(tune::host_loaded() == false);
    if !tune::host_load(data) {
        print("host load failed: ", tune::host_error(), "\n");
        return;
    }
    data.resize(0);
    assert(tune::host_loaded());
    assert(tune::host_playing() == false);
    assert(tune::host_paused() == false);
    assert(tune::host_file_rate() == 48000);
    assert(tune::host_duration() > 0.0);

    tune::host_set_intensity(0.4);
    tune::host_set_filter(800.0, 300.0);
    tune::host_set_volume(1.0);

    tune::host_play();
    assert(tune::host_playing());
    tune::host_pause();
    assert(tune::host_paused());
    assert(tune::host_playing() == false);
    tune::host_play();
    assert(tune::host_playing());

    assert(tune::host_restart(true));
    assert(tune::host_playing());
    assert(tune::host_restart(false));
    assert(tune::host_playing() == false);
    tune::host_stop();
    assert(tune::host_playing() == false);
    assert(tune::host_error().len == 0);
    print("goose host: file ", tune::host_file_rate(), " Hz, device ",
          tune::host_device_rate(), " Hz, controls ok\n");
}
