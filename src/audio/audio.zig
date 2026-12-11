//! The audio engine: a stereo software mixer for games, with buses, effects,
//! Ogg Vorbis (decoded or streamed), live sfxr synthesis, Walzer songs, 3D
//! positional voices, a cue layer for SFX policy and a music slot that
//! crossfades.
//!
//! ```
//! const rate = try audio.device.open(.{});
//! const engine = try audio.Engine.create(allocator, .{ .sample_rate = rate });
//! audio.device.attach(engine);
//! const coin = try engine.loadOgg(bytes, .{});
//! _ = engine.play(coin, .{ .bus = .sfx, .pitch = 1.2 });
//! // every frame:
//! engine.update();
//! // at exit:
//! audio.device.close();
//! engine.destroy();
//! ```

pub const engine = @import("engine.zig");
pub const cues = @import("cues.zig");
pub const music = @import("music.zig");
pub const effects = @import("effects.zig");
pub const sfxr = @import("sfxr.zig");
pub const device = @import("device.zig");

pub const Engine = engine.Engine;
pub const Config = engine.Config;
pub const PlayOptions = engine.PlayOptions;
pub const LoadOptions = engine.LoadOptions;
pub const Sound = engine.Sound;
pub const Voice = engine.Voice;
pub const Song = engine.Song;
pub const SongBank = engine.SongBank;
pub const Bus = engine.Bus;
pub const Vec3 = engine.Vec3;
pub const ListenerPlacement = engine.ListenerPlacement;
pub const Cues = cues.Cues;
pub const Music = music.Music;

test {
    _ = @import("ring.zig");
    _ = @import("handle.zig");
    _ = @import("mixer.zig");
    _ = @import("spatial.zig");
    _ = effects;
    _ = sfxr;
    _ = cues;
    _ = @import("tests.zig");
}
