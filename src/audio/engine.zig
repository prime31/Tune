//! The game-thread half of the audio engine: the API a game calls.
//!
//! The engine owns every resource (decoded sounds, Ogg bytes for streaming,
//! songs and their sample banks, effects, generators) and hands the audio
//! thread borrowed pointers through commands. It frees a resource only once
//! the audio thread has let go of it: a voice's resources after its ended
//! event, a detached effect after the mixer has applied the detach. Call
//! `update` once per game frame to collect those.
//!
//! The API is not thread-safe: call it from one thread. `render` is the only
//! function for the audio thread.

const std = @import("std");
const effects = @import("effects.zig");
const handle = @import("handle.zig");
const mixer_mod = @import("mixer.zig");
const sfxr = @import("sfxr.zig");
const shared = @import("shared.zig");
const source = @import("source.zig");
const spatial = @import("spatial.zig");
const vorbis = @import("../song/vorbis.zig");
const song_bank = @import("../song/bank.zig");
const song_tune = @import("../song/tune.zig");
const Tune = song_tune.Tune;
const RoomSet = song_tune.RoomSet;
const SampleBank = song_bank.SampleBank;

pub const Sound = handle.Handle(.sound);
pub const Voice = handle.Handle(.voice);
pub const Song = handle.Handle(.song);
pub const SongBank = handle.Handle(.song_bank);

/// Buses 0-4 exist from the start. `createBus` adds more, up to
/// `shared.max_buses`. Every bus sums into the master.
pub const Bus = enum(u8) { master = 0, sfx = 1, ui = 2, ambience = 3, music = 4, _ };

/// A point or direction in the 3D world. Right-handed, as in goose_gfx.
pub const Vec3 = spatial.Vec3;

/// Where the listener is and which way it faces; see `Engine.setListener`.
pub const ListenerPlacement = struct {
    position: Vec3 = @splat(0),
    forward: Vec3 = spatial.default_forward,
    up: Vec3 = spatial.default_up,
};
const default_bus_count = 5;

pub const max_sounds = 512;
pub const max_songs = 64;
pub const max_song_banks = 16;
pub const max_voices = shared.max_voices;

/// Start, stop and pause fades, unless asked otherwise: long enough that a
/// cut does not click, short enough to sound instant.
pub const default_fade: f32 = 0.005;

pub const Config = struct {
    sample_rate: u32 = 48000,
    /// Concurrent voices, at most `shared.max_voices`.
    voices: u16 = 64,
    /// Seeds sfxr presets and noise, so a session can be replayed exactly.
    seed: u64 = 0x5eed_a0d1,
};

pub const PlayOptions = struct {
    bus: Bus = .sfx,
    volume: f32 = 1,
    /// -1 left .. 1 right.
    pan: f32 = 0,
    /// Playback rate: 2 is an octave up and twice as fast.
    pitch: f32 = 1,
    loop: bool = false,
    /// Start silent and still; `resumeVoice` fades it in.
    paused: bool = false,
    fade_in: f32 = default_fade,
    /// Where the voice is in the 3D world, which makes it positional: it
    /// fades with its distance from the listener and pans to its side. Null
    /// plays it as it is. See `setListener` and `setPosition`.
    position: ?Vec3 = null,
    /// The distance within which a positional voice is at full level, and
    /// the one from which it is silent. 0 takes the engine's; see
    /// `setDistances`.
    near: f32 = 0,
    far: f32 = 0,
};

pub const LoadOptions = struct {
    /// Keep the Ogg bytes and decode while playing, instead of decoding the
    /// whole file now. Each voice of a streamed sound has its own decoder,
    /// so it may overlap itself.
    streamed: bool = false,
};

pub const EffectTarget = union(enum) { bus: Bus, voice: Voice };

pub const Error = error{
    OutOfMemory,
    InvalidOgg,
    InvalidPcm,
    InvalidSong,
    InvalidBank,
    InvalidSampleRate,
    TooManySounds,
    TooManySongs,
    TooManyBanks,
    NoSuchBank,
};

const SoundEntry = struct {
    data: union(enum) { pcm: source.Pcm, ogg: []u8 },
    rate: u32,
    frames: u64,
    refs: u32 = 0,
    unloading: bool = false,
};

const SongEntry = struct {
    bytes: []u8,
    /// The song's rooms, prepared once; every voice of the song reads them.
    rooms: *const RoomSet,
    bank: ?u32,
    rate: u32,
    frames: u64,
    looping: bool,
    refs: u32 = 0,
    unloading: bool = false,
};

const BankEntry = struct {
    /// Decoded once; every voice of every song that uses it reads this.
    bank: *SampleBank,
    refs: u32 = 0,
    unloading: bool = false,
};

const EffectRef = struct { effect: *effects.Effect, kind: effects.Kind };
const EffectSlots = [effects.max_chain]?EffectRef;

const VoiceEntry = struct {
    owner: union(enum) { none, sound: u32, song: u32 } = .none,
    generated: ?*source.Generated = null,
    effects: EffectSlots = @splat(null),
    bus: Bus = .sfx,
    paused: bool = false,
    stopping: bool = false,
    loop: bool = false,
    rate: u32 = 1,
    /// The source's length, 0 when unknown.
    frames: u64 = 0,
};

const Garbage = struct { tag: usize, effect: *effects.Effect };

pub const Engine = struct {
    allocator: std.mem.Allocator,
    rate: u32,
    shared: shared.Shared = .{},
    mixer: mixer_mod.Mixer,
    prng: std.Random.DefaultPrng,

    sound_slots: handle.Slots(max_sounds) = .{},
    sounds: [max_sounds]SoundEntry = undefined,
    voice_slots: handle.Slots(shared.max_voices) = .{},
    voices: [shared.max_voices]VoiceEntry = @splat(.{}),
    song_slots: handle.Slots(max_songs) = .{},
    songs: [max_songs]SongEntry = undefined,
    bank_slots: handle.Slots(max_song_banks) = .{},
    banks: [max_song_banks]BankEntry = undefined,

    bus_count: u8 = default_bus_count,
    bus_effects: [shared.max_buses]EffectSlots = @splat(@splat(null)),
    garbage: std.ArrayList(Garbage) = .empty,

    error_buf: [256]u8 = undefined,
    error_len: usize = 0,

    pub fn create(allocator: std.mem.Allocator, config: Config) Error!*Engine {
        if (config.sample_rate < 8000 or config.sample_rate > 192000) return error.InvalidSampleRate;
        const self = try allocator.create(Engine);
        self.* = .{
            .allocator = allocator,
            .rate = config.sample_rate,
            .mixer = .init(config.sample_rate),
            .prng = .init(config.seed),
        };
        self.sound_slots.init(max_sounds);
        self.voice_slots.init(@min(@max(config.voices, 1), shared.max_voices));
        self.song_slots.init(max_songs);
        self.bank_slots.init(max_song_banks);
        return self;
    }

    /// Frees everything. Stop the device first: nothing may render after.
    pub fn destroy(self: *Engine) void {
        for (0..shared.max_voices) |i| {
            if (self.voice_slots.used[i]) self.freeVoiceResources(&self.voices[i]);
        }
        for (self.garbage.items) |g| g.effect.destroy(self.allocator);
        self.garbage.deinit(self.allocator);
        for (&self.bus_effects) |*slots| freeEffectSlots(self.allocator, slots);
        for (0..max_sounds) |i| if (self.sound_slots.used[i]) self.freeSoundData(&self.sounds[i]);
        for (0..max_songs) |i| if (self.song_slots.used[i]) {
            self.songs[i].rooms.destroy();
            self.allocator.free(self.songs[i].bytes);
        };
        for (0..max_song_banks) |i| if (self.bank_slots.used[i]) self.banks[i].bank.destroy();
        self.allocator.destroy(self);
    }

    /// The audio thread's entry: fill `out` (interleaved stereo) with the
    /// next frames. Call it from one thread, the device callback or an
    /// offline renderer.
    pub fn render(self: *Engine, out: []f32) void {
        self.mixer.render(&self.shared, out);
    }

    /// Collects what the audio thread has finished with. Call once a frame.
    pub fn update(self: *Engine) void {
        while (self.shared.events.pop()) |event| switch (event) {
            .voice_ended => |ended| self.releaseVoice(ended),
        };
        const processed = self.shared.processed.load(.acquire);
        var i: usize = 0;
        while (i < self.garbage.items.len) {
            const g = self.garbage.items[i];
            if (@as(isize, @bitCast(processed -% g.tag)) >= 0) {
                g.effect.destroy(self.allocator);
                _ = self.garbage.swapRemove(i);
            } else i += 1;
        }
    }

    pub fn sampleRate(self: *const Engine) u32 {
        return self.rate;
    }

    /// Seconds of audio rendered so far; the clock cooldowns use.
    pub fn time(self: *const Engine) f64 {
        return @as(f64, @floatFromInt(self.shared.frames.load(.monotonic))) / @as(f64, @floatFromInt(self.rate));
    }

    pub fn activeVoices(self: *const Engine) u32 {
        return self.shared.active_voices.load(.monotonic);
    }

    pub fn lastError(self: *const Engine) []const u8 {
        return self.error_buf[0..self.error_len];
    }

    pub fn clearError(self: *Engine) void {
        self.error_len = 0;
    }

    pub fn setError(self: *Engine, message: []const u8) void {
        const n = @min(message.len, self.error_buf.len);
        @memcpy(self.error_buf[0..n], message[0..n]);
        self.error_len = n;
    }

    fn fail(self: *Engine, err: Error, message: []const u8) Error {
        self.setError(message);
        return err;
    }

    fn send(self: *Engine, cmd: shared.Command) bool {
        if (self.shared.commands.push(cmd)) return true;
        self.setError("the command queue is full; is anything rendering?");
        return false;
    }

    // --- sounds --------------------------------------------------------

    /// Loads an Ogg Vorbis file. The bytes are copied.
    pub fn loadOgg(self: *Engine, bytes: []const u8, opts: LoadOptions) Error!Sound {
        const slot = self.sound_slots.alloc() orelse return self.fail(error.TooManySounds, "too many sounds loaded");
        errdefer self.sound_slots.free(slot.index);
        if (opts.streamed) {
            var dec = vorbis.Decoder.open(bytes) catch return self.fail(error.InvalidOgg, "not an Ogg Vorbis file");
            defer dec.close();
            self.sounds[slot.index] = .{
                .data = .{ .ogg = try self.allocator.dupe(u8, bytes) },
                .rate = dec.sample_rate,
                .frames = dec.frames,
            };
        } else {
            const d = vorbis.decode(self.allocator, bytes) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidOgg => self.fail(error.InvalidOgg, "not an Ogg Vorbis file"),
            };
            self.sounds[slot.index] = .{
                .data = .{ .pcm = .{ .samples = d.samples, .channels = d.channels, .rate = d.sample_rate, .frames = d.frames } },
                .rate = d.sample_rate,
                .frames = d.frames,
            };
        }
        return Sound.make(slot.index, slot.generation);
    }

    /// Registers interleaved mono or stereo PCM as a sound. The samples are
    /// copied.
    pub fn loadPcm(self: *Engine, samples: []const f32, channels: u8, rate: u32) Error!Sound {
        if (channels < 1 or channels > 2 or samples.len < channels or rate < 1000 or rate > 384000)
            return self.fail(error.InvalidPcm, "PCM needs 1 or 2 channels, samples and a rate");
        const slot = self.sound_slots.alloc() orelse return self.fail(error.TooManySounds, "too many sounds loaded");
        errdefer self.sound_slots.free(slot.index);
        const frames = samples.len / channels;
        const copy = try self.allocator.dupe(f32, samples[0 .. frames * channels]);
        self.sounds[slot.index] = .{
            .data = .{ .pcm = .{ .samples = copy, .channels = channels, .rate = rate, .frames = frames } },
            .rate = rate,
            .frames = frames,
        };
        return Sound.make(slot.index, slot.generation);
    }

    /// Stops the sound's voices (with a short fade) and frees it once they
    /// have ended. The handle is invalid at once.
    pub fn unload(self: *Engine, sound: Sound) void {
        const i = self.resolveSound(sound) orelse return;
        self.sounds[i].unloading = true;
        self.stopOwned(.{ .sound = i }, default_fade);
        if (self.sounds[i].refs == 0) self.freeSound(i);
    }

    pub fn soundDuration(self: *const Engine, sound: Sound) f64 {
        const i = self.resolveSound(sound) orelse return 0;
        return seconds(self.sounds[i].frames, self.sounds[i].rate);
    }

    pub fn isStreamed(self: *const Engine, sound: Sound) bool {
        const i = self.resolveSound(sound) orelse return false;
        return self.sounds[i].data == .ogg;
    }

    fn resolveSound(self: *const Engine, sound: Sound) ?u32 {
        const i = self.sound_slots.resolve(sound.index(), sound.generation()) orelse return null;
        return if (self.sounds[i].unloading) null else i;
    }

    fn freeSoundData(self: *Engine, e: *SoundEntry) void {
        switch (e.data) {
            .pcm => |p| self.allocator.free(p.samples),
            .ogg => |b| self.allocator.free(b),
        }
    }

    fn freeSound(self: *Engine, i: u32) void {
        self.freeSoundData(&self.sounds[i]);
        self.sound_slots.free(i);
    }

    // --- voices --------------------------------------------------------

    /// Plays a sound. Null when no voice is free or the sound is gone; see
    /// `lastError`.
    pub fn play(self: *Engine, sound: Sound, opts: PlayOptions) ?Voice {
        const i = self.resolveSound(sound) orelse {
            self.setError("no such sound");
            return null;
        };
        const e = &self.sounds[i];
        switch (e.data) {
            .pcm => |p| return self.start(.{ .pcm = p }, null, .{ .sound = i }, e.rate, e.frames, opts),
            .ogg => |bytes| {
                var dec = vorbis.Decoder.open(bytes) catch {
                    self.setError("cannot open the Ogg stream");
                    return null;
                };
                const gen = source.Generated.create(self.allocator, .{ .stream = dec }) catch {
                    dec.close();
                    self.setError("out of memory");
                    return null;
                };
                return self.start(.{ .generated = gen }, gen, .{ .sound = i }, e.rate, e.frames, opts);
            },
        }
    }

    /// Rolls fresh params for an sfxr preset. Each call differs.
    pub fn sfxrPreset(self: *Engine, preset: sfxr.Preset) sfxr.Params {
        var p = sfxr.Params{};
        p.apply(preset, self.prng.random());
        return p;
    }

    /// Synthesizes an sfxr sound live; no sound handle is involved.
    pub fn playSfxr(self: *Engine, params: sfxr.Params, opts: PlayOptions) ?Voice {
        const voice = sfxr.Sound.init(params, self.prng.random().int(u64));
        const gen = source.Generated.create(self.allocator, .{ .sfxr = voice }) catch {
            self.setError("out of memory");
            return null;
        };
        return self.start(.{ .generated = gen }, gen, .none, sfxr.native_rate, 0, opts);
    }

    pub fn playSfxrPreset(self: *Engine, preset: sfxr.Preset, opts: PlayOptions) ?Voice {
        return self.playSfxr(self.sfxrPreset(preset), opts);
    }

    fn start(
        self: *Engine,
        src: source.Source,
        gen: ?*source.Generated,
        owner: @FieldType(VoiceEntry, "owner"),
        rate: u32,
        frames: u64,
        opts: PlayOptions,
    ) ?Voice {
        const bus = @backingInt(opts.bus);
        if (bus >= self.bus_count) {
            if (gen) |g| g.destroy(self.allocator);
            self.setError("no such bus");
            return null;
        }
        const slot = self.voice_slots.alloc() orelse {
            if (gen) |g| g.destroy(self.allocator);
            self.setError("all voices are in use");
            return null;
        };
        // Safe to reset before the play command: the mixer leaves the status
        // of an inactive slot alone.
        self.shared.voices[slot.index].ended.store(false, .release);
        self.shared.voices[slot.index].position.store(0, .monotonic);
        const sent = self.send(.{ .play = .{
            .voice = .{ .index = @intCast(slot.index), .generation = slot.generation },
            .source = src,
            .bus = bus,
            .volume = finiteOr(@max(opts.volume, 0), 1),
            .pan = std.math.clamp(finiteOr(opts.pan, 0), -1, 1),
            .pitch = std.math.clamp(finiteOr(opts.pitch, 1), 0.01, 16),
            .loop = opts.loop,
            .paused = opts.paused,
            .fade_in = finiteOr(@max(opts.fade_in, 0), default_fade),
            .position = if (opts.position) |p| finitePoint(p) else null,
            .near = finiteOr(@max(opts.near, 0), 0),
            .far = finiteOr(@max(opts.far, 0), 0),
        } });
        if (!sent) {
            if (gen) |g| g.destroy(self.allocator);
            self.voice_slots.free(slot.index);
            return null;
        }
        self.voices[slot.index] = .{
            .owner = owner,
            .generated = gen,
            .bus = opts.bus,
            .paused = opts.paused,
            .loop = opts.loop,
            .rate = rate,
            .frames = frames,
        };
        switch (owner) {
            .sound => |i| self.sounds[i].refs += 1,
            .song => |i| self.songs[i].refs += 1,
            .none => {},
        }
        return Voice.make(slot.index, slot.generation);
    }

    fn resolveVoice(self: *const Engine, voice: Voice) ?u32 {
        return self.voice_slots.resolve(voice.index(), voice.generation());
    }

    fn ref(voice: Voice) shared.VoiceRef {
        return .{ .index = @intCast(voice.index()), .generation = voice.generation() };
    }

    /// Fades the voice out over `fade` seconds, then ends it.
    pub fn stop(self: *Engine, voice: Voice, fade: f32) void {
        const i = self.resolveVoice(voice) orelse return;
        self.stopIndex(i, fade);
    }

    fn stopIndex(self: *Engine, i: u32, fade: f32) void {
        const e = &self.voices[i];
        if (e.stopping) return;
        const r: shared.VoiceRef = .{ .index = @intCast(i), .generation = self.voice_slots.generations[i] };
        if (self.send(.{ .stop = .{ .voice = r, .fade = fade } })) e.stopping = true;
    }

    fn stopOwned(self: *Engine, owner: @FieldType(VoiceEntry, "owner"), fade: f32) void {
        for (0..shared.max_voices) |i| {
            if (!self.voice_slots.used[i]) continue;
            if (std.meta.eql(self.voices[i].owner, owner)) self.stopIndex(@intCast(i), fade);
        }
    }

    pub fn stopAll(self: *Engine, fade: f32) void {
        for (0..shared.max_voices) |i| {
            if (self.voice_slots.used[i]) self.stopIndex(@intCast(i), fade);
        }
    }

    pub fn stopBus(self: *Engine, bus: Bus, fade: f32) void {
        for (0..shared.max_voices) |i| {
            if (self.voice_slots.used[i] and self.voices[i].bus == bus) self.stopIndex(@intCast(i), fade);
        }
    }

    pub fn pauseVoice(self: *Engine, voice: Voice) void {
        self.setPaused(voice, true);
    }

    pub fn resumeVoice(self: *Engine, voice: Voice) void {
        self.setPaused(voice, false);
    }

    fn setPaused(self: *Engine, voice: Voice, paused: bool) void {
        const i = self.resolveVoice(voice) orelse return;
        const e = &self.voices[i];
        if (e.stopping or e.paused == paused) return;
        if (self.send(.{ .pause = .{ .voice = ref(voice), .paused = paused, .fade = default_fade } })) e.paused = paused;
    }

    pub fn setVolume(self: *Engine, voice: Voice, value: f32) void {
        self.voiceParam(voice, .volume, value);
    }

    pub fn setPan(self: *Engine, voice: Voice, value: f32) void {
        self.voiceParam(voice, .pan, value);
    }

    pub fn setPitch(self: *Engine, voice: Voice, value: f32) void {
        self.voiceParam(voice, .pitch, value);
    }

    fn voiceParam(self: *Engine, voice: Voice, param: shared.VoiceParam, value: f32) void {
        if (self.resolveVoice(voice) == null) return;
        _ = self.send(.{ .voice_param = .{ .voice = ref(voice), .param = param, .value = value } });
    }

    // --- positions -----------------------------------------------------
    //
    // A positional voice is 1 within `near` of the listener, falls to 0 at
    // `far` and pans to its side; `spatial.zig` has the curve. One past
    // `far` keeps running silently, so a looping ambience is still there
    // when the listener comes back.

    /// Where the listener is in the 3D world and which way it faces. It
    /// starts at the origin facing -Z with +Y up (right-handed, so +X is to
    /// its right). A non-finite vector leaves the listener as it was.
    pub fn setListener(self: *Engine, l: ListenerPlacement) void {
        const p = finitePoint(l.position) orelse return;
        const forward = finitePoint(l.forward) orelse return;
        const up = finitePoint(l.up) orelse return;
        _ = self.send(.{ .listener = .{ .position = p, .forward = forward, .up = up } });
    }

    /// The near and far distances of positional voices that set none, in
    /// world units. They start at 1 and 50.
    pub fn setDistances(self: *Engine, near: f32, far: f32) void {
        _ = self.send(.{ .distances = .{ .near = near, .far = far } });
    }

    /// Moves a voice. One that was not positional becomes so, with the
    /// distances it was played with.
    pub fn setPosition(self: *Engine, voice: Voice, point: Vec3) void {
        if (self.resolveVoice(voice) == null) return;
        const p = finitePoint(point) orelse return;
        _ = self.send(.{ .voice_position = .{ .voice = ref(voice), .position = p } });
    }

    /// Moves a sound voice to `secs`. Songs and sfxr voices cannot seek.
    pub fn seek(self: *Engine, voice: Voice, secs: f64) void {
        const i = self.resolveVoice(voice) orelse return;
        if (self.voices[i].owner != .sound or !std.math.isFinite(secs)) return;
        const frame: u64 = @intFromFloat(@max(secs, 0) * @as(f64, @floatFromInt(self.voices[i].rate)));
        _ = self.send(.{ .seek = .{ .voice = ref(voice), .frame = frame } });
    }

    /// Fading out after a stop or an unload; it ends when the fade does.
    pub fn isStopping(self: *const Engine, voice: Voice) bool {
        const i = self.resolveVoice(voice) orelse return false;
        return self.voices[i].stopping;
    }

    /// Audible and moving: not paused, stopping or ended.
    pub fn isPlaying(self: *const Engine, voice: Voice) bool {
        const i = self.resolveVoice(voice) orelse return false;
        const e = &self.voices[i];
        return !e.paused and !e.stopping and !self.shared.voices[i].ended.load(.acquire);
    }

    /// Still holds a voice: playing, paused or fading out.
    pub fn isAlive(self: *const Engine, voice: Voice) bool {
        const i = self.resolveVoice(voice) orelse return false;
        return !self.shared.voices[i].ended.load(.acquire);
    }

    pub fn isPaused(self: *const Engine, voice: Voice) bool {
        const i = self.resolveVoice(voice) orelse return false;
        return self.voices[i].paused;
    }

    /// Seconds into the source; a looping voice wraps.
    pub fn position(self: *const Engine, voice: Voice) f64 {
        const i = self.resolveVoice(voice) orelse return 0;
        const e = &self.voices[i];
        var frames = self.shared.voices[i].position.load(.monotonic);
        if (e.loop and e.frames > 0) frames %= e.frames;
        return seconds(frames, e.rate);
    }

    /// The source's length in seconds; 0 for sfxr.
    pub fn duration(self: *const Engine, voice: Voice) f64 {
        const i = self.resolveVoice(voice) orelse return 0;
        return seconds(self.voices[i].frames, self.voices[i].rate);
    }

    fn releaseVoice(self: *Engine, r: shared.VoiceRef) void {
        const i = self.voice_slots.resolve(r.index, r.generation) orelse return;
        const e = &self.voices[i];
        const owner = e.owner;
        self.freeVoiceResources(e);
        e.* = .{};
        self.voice_slots.free(i);
        switch (owner) {
            .sound => |s| {
                self.sounds[s].refs -= 1;
                if (self.sounds[s].unloading and self.sounds[s].refs == 0) self.freeSound(s);
            },
            .song => |s| self.dropSongRef(s),
            .none => {},
        }
    }

    fn freeVoiceResources(self: *Engine, e: *VoiceEntry) void {
        if (e.generated) |g| g.destroy(self.allocator);
        freeEffectSlots(self.allocator, &e.effects);
    }

    // --- buses ---------------------------------------------------------

    pub fn createBus(self: *Engine) ?Bus {
        if (self.bus_count == shared.max_buses) {
            self.setError("all buses are in use");
            return null;
        }
        self.bus_count += 1;
        return @fromBackingInt(@intCast(self.bus_count - 1));
    }

    pub fn busExists(self: *const Engine, bus: Bus) bool {
        return @backingInt(bus) < self.bus_count;
    }

    pub fn setBusVolume(self: *Engine, bus: Bus, value: f32) void {
        self.busParam(bus, .volume, value);
    }

    pub fn setBusPan(self: *Engine, bus: Bus, value: f32) void {
        self.busParam(bus, .pan, value);
    }

    /// Scales the playback rate of every voice on the bus; on the master,
    /// of every voice.
    pub fn setBusPitch(self: *Engine, bus: Bus, value: f32) void {
        self.busParam(bus, .pitch, value);
    }

    /// Silences the bus; its voices keep playing.
    pub fn setBusMuted(self: *Engine, bus: Bus, muted: bool) void {
        self.busParam(bus, .muted, if (muted) 1 else 0);
    }

    /// Fades the bus out and holds its voices still until resumed. Pausing
    /// the master holds everything.
    pub fn setBusPaused(self: *Engine, bus: Bus, paused: bool) void {
        self.busParam(bus, .paused, if (paused) 1 else 0);
    }

    fn busParam(self: *Engine, bus: Bus, param: shared.BusParam, value: f32) void {
        if (!self.busExists(bus)) return;
        _ = self.send(.{ .bus_param = .{ .bus = @backingInt(bus), .param = param, .value = value } });
    }

    /// The bus's peak level over the last render, after its gain.
    pub fn busPeak(self: *const Engine, bus: Bus) f32 {
        if (!self.busExists(bus)) return 0;
        return self.shared.bus_peak[@backingInt(bus)].load();
    }

    pub fn masterRms(self: *const Engine) f32 {
        return self.shared.master_rms.load();
    }

    // --- effects -------------------------------------------------------

    fn effectSlots(self: *Engine, target: EffectTarget) ?struct { slots: *EffectSlots, target: shared.Target } {
        switch (target) {
            .bus => |b| {
                if (!self.busExists(b)) return null;
                return .{ .slots = &self.bus_effects[@backingInt(b)], .target = .{ .bus = @backingInt(b) } };
            },
            .voice => |v| {
                const i = self.resolveVoice(v) orelse return null;
                return .{ .slots = &self.voices[i].effects, .target = .{ .voice = ref(v) } };
            },
        }
    }

    /// Appends an effect to a bus or voice chain. Returns its slot, or null
    /// when the target is gone or its chain is full.
    pub fn addEffect(self: *Engine, target: EffectTarget, params: effects.Params) ?u8 {
        const t = self.effectSlots(target) orelse {
            self.setError("no such bus or voice");
            return null;
        };
        const slot: u8 = for (t.slots, 0..) |s, i| {
            if (s == null) break @intCast(i);
        } else {
            self.setError("the effect chain is full");
            return null;
        };
        const e = effects.Effect.create(self.allocator, params, self.rate) catch {
            self.setError("out of memory");
            return null;
        };
        if (!self.send(.{ .effect_attach = .{ .target = t.target, .slot = slot, .effect = e } })) {
            e.destroy(self.allocator);
            return null;
        }
        t.slots[slot] = .{ .effect = e, .kind = params };
        return slot;
    }

    /// Changes an effect's parameters live. Its kind cannot change.
    pub fn setEffect(self: *Engine, target: EffectTarget, slot: u8, params: effects.Params) bool {
        const t = self.effectSlots(target) orelse return false;
        if (slot >= t.slots.len) return false;
        const current = t.slots[slot] orelse return false;
        if (current.kind != @as(effects.Kind, params)) {
            self.setError("an effect's kind cannot change; remove it and add another");
            return false;
        }
        return self.send(.{ .effect_params = .{ .target = t.target, .slot = slot, .params = params } });
    }

    pub fn removeEffect(self: *Engine, target: EffectTarget, slot: u8) void {
        const t = self.effectSlots(target) orelse return;
        if (slot >= t.slots.len) return;
        const current = t.slots[slot] orelse return;
        self.garbage.ensureUnusedCapacity(self.allocator, 1) catch return;
        if (!self.send(.{ .effect_attach = .{ .target = t.target, .slot = slot, .effect = null } })) return;
        self.garbage.appendAssumeCapacity(.{ .tag = self.shared.commands.pushed(), .effect = current.effect });
        t.slots[slot] = null;
    }

    pub fn effectKind(self: *Engine, target: EffectTarget, slot: u8) ?effects.Kind {
        const t = self.effectSlots(target) orelse return null;
        if (slot >= t.slots.len) return null;
        return if (t.slots[slot]) |s| s.kind else null;
    }

    // --- Walzer songs --------------------------------------------------

    /// Loads a shared sample bank (a .tunebank) for songs packed with
    /// `--bank`. Its samples are decoded now, once; the bytes are not kept.
    pub fn loadSongBank(self: *Engine, bytes: []const u8) Error!SongBank {
        const bank = SampleBank.create(self.allocator, bytes) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => self.fail(error.InvalidBank, song_bank.errorText(err)),
        };
        const slot = self.bank_slots.alloc() orelse {
            bank.destroy();
            return self.fail(error.TooManyBanks, "too many song banks loaded");
        };
        self.banks[slot.index] = .{ .bank = bank };
        return SongBank.make(slot.index, slot.generation);
    }

    /// Frees the bank once no loaded song uses it. The handle is invalid at
    /// once.
    pub fn unloadSongBank(self: *Engine, bank: SongBank) void {
        const i = self.resolveBank(bank) orelse return;
        self.banks[i].unloading = true;
        if (self.banks[i].refs == 0) self.freeBank(i);
    }

    fn resolveBank(self: *const Engine, bank: SongBank) ?u32 {
        const i = self.bank_slots.resolve(bank.index(), bank.generation()) orelse return null;
        return if (self.banks[i].unloading) null else i;
    }

    fn freeBank(self: *Engine, i: u32) void {
        self.banks[i].bank.destroy();
        self.bank_slots.free(i);
    }

    /// Loads a packed Walzer song (.tune), checking it fully now so playing
    /// it cannot fail on its contents, and preparing its rooms now so playing
    /// it does not have to. `bank` is `.none` for a song that carries its own
    /// samples. The bytes are copied.
    pub fn loadSong(self: *Engine, bytes: []const u8, bank: SongBank) Error!Song {
        const rate = Tune.songSampleRate(bytes) orelse return self.fail(error.InvalidSong, "not a packed song of this version");
        var bank_index: ?u32 = null;
        if (bank != .none) bank_index = self.resolveBank(bank) orelse return self.fail(error.NoSuchBank, "no such song bank");

        const probe = Tune.createIn(self.allocator, rate) orelse return self.fail(error.InvalidSong, "the song's sample rate is out of range");
        defer probe.destroy();
        if (bank_index) |b| probe.setBank(self.banks[b].bank);
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        if (!probe.loadMusic(copy)) return self.fail(error.InvalidSong, probe.errorText());

        const slot = self.song_slots.alloc() orelse return self.fail(error.TooManySongs, "too many songs loaded");
        const looping = probe.isLooping();
        self.songs[slot.index] = .{
            .bytes = copy,
            // The probe made them and has just loaded: they are its own.
            .rooms = probe.releaseRooms().?,
            .bank = bank_index,
            .rate = rate,
            .looping = looping,
            .frames = @as(u64, probe.loopFrames()) + if (looping) 0 else probe.tailFrames(),
        };
        if (bank_index) |b| self.banks[b].refs += 1;
        return Song.make(slot.index, slot.generation);
    }

    /// Stops the song's voices and frees it once they have ended.
    pub fn unloadSong(self: *Engine, song: Song) void {
        const i = self.resolveSong(song) orelse return;
        self.songs[i].unloading = true;
        self.stopOwned(.{ .song = i }, default_fade);
        if (self.songs[i].refs == 0) self.freeSong(i);
    }

    fn resolveSong(self: *const Engine, song: Song) ?u32 {
        const i = self.song_slots.resolve(song.index(), song.generation()) orelse return null;
        return if (self.songs[i].unloading) null else i;
    }

    fn dropSongRef(self: *Engine, i: u32) void {
        self.songs[i].refs -= 1;
        if (self.songs[i].unloading and self.songs[i].refs == 0) self.freeSong(i);
    }

    fn freeSong(self: *Engine, i: u32) void {
        const e = &self.songs[i];
        if (e.bank) |b| {
            self.banks[b].refs -= 1;
            if (self.banks[b].unloading and self.banks[b].refs == 0) self.freeBank(b);
        }
        e.rooms.destroy();
        self.allocator.free(e.bytes);
        self.song_slots.free(i);
    }

    pub fn songDuration(self: *const Engine, song: Song) f64 {
        const i = self.resolveSong(song) orelse return 0;
        return seconds(self.songs[i].frames, self.songs[i].rate);
    }

    pub fn songLooping(self: *const Engine, song: Song) bool {
        const i = self.resolveSong(song) orelse return false;
        return self.songs[i].looping;
    }

    pub fn songRate(self: *const Engine, song: Song) u32 {
        const i = self.resolveSong(song) orelse return 0;
        return self.songs[i].rate;
    }

    /// Plays a song through its own engine instance, resampled to the device
    /// rate. Two voices of one song can crossfade. `opts.bus` defaults to
    /// sfx; pass `.music`.
    pub fn playSong(self: *Engine, song: Song, opts: PlayOptions, intensity: f32) ?Voice {
        const i = self.resolveSong(song) orelse {
            self.setError("no such song");
            return null;
        };
        const e = &self.songs[i];
        const t = Tune.createIn(self.allocator, e.rate) orelse {
            self.setError("out of memory");
            return null;
        };
        if (e.bank) |b| t.setBank(self.banks[b].bank);
        if (!t.loadMusicShared(e.bytes, e.rooms)) {
            self.setError(t.errorText());
            t.destroy();
            return null;
        }
        t.setIntensity(intensity);
        const gen = source.Generated.create(self.allocator, .{ .music = t }) catch {
            t.destroy();
            self.setError("out of memory");
            return null;
        };
        return self.start(.{ .generated = gen }, gen, .{ .song = i }, e.rate, e.frames, opts);
    }

    fn songEngine(self: *const Engine, voice: Voice) ?*Tune {
        const i = self.resolveVoice(voice) orelse return null;
        const g = self.voices[i].generated orelse return null;
        return switch (g.kind) {
            .music => |t| t,
            else => null,
        };
    }

    /// Walzer intensity, 0..1; layers fade in at their thresholds. The song
    /// engine smooths the change.
    pub fn setIntensity(self: *Engine, voice: Voice, value: f32) void {
        if (self.songEngine(voice)) |t| t.setIntensity(value);
    }

    /// The song engine's master low-pass and high-pass. 20 kHz and 0 Hz are
    /// open.
    pub fn setSongFilter(self: *Engine, voice: Voice, lowpass_hz: f32, highpass_hz: f32) void {
        if (self.songEngine(voice)) |t| t.setFilter(lowpass_hz, highpass_hz);
    }

    /// The song engine's sounding voices, for a meter.
    pub fn songVoices(self: *const Engine, voice: Voice) u32 {
        const t = self.songEngine(voice) orelse return 0;
        return @atomicLoad(u32, &t.active, .monotonic);
    }
};

fn freeEffectSlots(allocator: std.mem.Allocator, slots: *EffectSlots) void {
    for (slots) |*s| {
        if (s.*) |r| r.effect.destroy(allocator);
        s.* = null;
    }
}

fn seconds(frames: u64, rate: u32) f64 {
    return @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(@max(rate, 1)));
}

fn finitePoint(p: Vec3) ?Vec3 {
    return if (std.math.isFinite(@reduce(.Add, p * p))) p else null;
}

fn finiteOr(x: f32, default: f32) f32 {
    return if (std.math.isFinite(x)) x else default;
}
