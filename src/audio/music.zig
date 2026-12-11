//! The music slot: one piece of music at a time, crossfading when it
//! changes. Like cues, it is game policy on top of the engine and kept out
//! of it. It allocates nothing of its own.
//!
//! The slot holds the song it last started and that song's voice. It is
//! empty again once that voice has ended or is fading out, whoever stopped
//! it: `stop`, the engine's `stop`, or unloading the song under it.

const engine_mod = @import("engine.zig");

const Engine = engine_mod.Engine;
const Song = engine_mod.Song;
const Voice = engine_mod.Voice;
const Bus = engine_mod.Bus;

pub const Options = struct {
    /// Seconds the outgoing music fades out and the new one fades in.
    crossfade: f32 = 1,
    /// Walzer intensity, 0..1.
    intensity: f32 = 0.7,
    volume: f32 = 1,
    bus: Bus = .music,
};

pub const Music = struct {
    engine: *Engine,
    song: Song = .none,
    voice: Voice = .none,

    pub fn init(engine: *Engine) Music {
        return .{ .engine = engine };
    }

    /// Makes `song` the music. If it already is, it keeps playing where it
    /// is and only takes the intensity and volume. Otherwise the current
    /// music fades out over `crossfade` while `song` fades in. Null when
    /// `song` cannot start (see the engine's `lastError`); the current music
    /// then plays on.
    pub fn play(self: *Music, song: Song, opts: Options) ?Voice {
        const playing = self.current();
        if (playing) |voice| {
            if (song == self.song) {
                self.engine.setIntensity(voice, opts.intensity);
                self.engine.setVolume(voice, opts.volume);
                return voice;
            }
        }
        const fade = @max(opts.crossfade, engine_mod.default_fade);
        const voice = self.engine.playSong(song, .{
            .bus = opts.bus,
            .volume = opts.volume,
            .fade_in = fade,
        }, opts.intensity) orelse return null;
        if (playing) |old| self.engine.stop(old, fade);
        self.song = song;
        self.voice = voice;
        return voice;
    }

    /// Fades the music out over `fade` seconds and empties the slot.
    pub fn stop(self: *Music, fade: f32) void {
        if (self.current()) |voice| self.engine.stop(voice, fade);
        self.song = .none;
        self.voice = .none;
    }

    pub fn setIntensity(self: *Music, value: f32) void {
        if (self.current()) |voice| self.engine.setIntensity(voice, value);
    }

    /// The music's voice, for pause, volume, filters or a position. Null
    /// when the slot is empty.
    pub fn current(self: *const Music) ?Voice {
        if (!self.engine.isAlive(self.voice) or self.engine.isStopping(self.voice)) return null;
        return self.voice;
    }
};
