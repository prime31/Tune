//! The tune library: the Walzer song core (song/) and its C ABI, the audio
//! engine (audio/), and the C ABI the Goose package binds (goose/).

pub const tune = @import("song/tune.zig");
pub const audio = @import("audio/audio.zig");

comptime {
    // Emit the C exports of every ABI file.
    _ = @import("song/c_api.zig");
    _ = @import("goose/tune_api.zig");
    _ = @import("goose/audio_api.zig");
}

test {
    _ = tune;
    _ = @import("song/format.zig");
    _ = @import("song/vorbis.zig");
    _ = @import("song/bank.zig");
    _ = @import("song/dsp.zig");
    _ = @import("song/filter.zig");
    _ = @import("song/source.zig");
    _ = @import("song/voice.zig");
    _ = @import("song/fft.zig");
    _ = @import("song/convolver.zig");
    _ = @import("song/room.zig");
    _ = @import("song/bus.zig");
    _ = @import("song/master.zig");
    _ = audio;
}
