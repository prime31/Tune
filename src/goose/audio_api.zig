//! The Goose ABI of the audio engine, bound by tune.goose. There is one
//! engine per process, because sokol_audio has one device. `init` opens the
//! device and renders on its thread; `init_offline` has no device, and the
//! caller renders with `render`.
//!
//! Handles are u64 and 0 is null. Buses are small integers (0 is the
//! master) and -1 means failure. Failures leave a message in `error_copy`.
//! Options structs cross by value; each mirror below has the fields of the
//! tune.goose struct of the same name, in the same order.

const std = @import("std");
const abi = @import("abi.zig");
const audio = @import("../audio/audio.zig");

const Engine = audio.Engine;
const Bus = audio.Bus;
const Voice = audio.Voice;
const allocator = std.heap.c_allocator;

var engine: ?*Engine = null;
var cues: ?*audio.Cues = null;
var music: ?audio.Music = null;
var with_device = false;
var init_error: []const u8 = "";

fn start(sample_rate: i64, voices: i64) bool {
    if (sample_rate < 8000 or sample_rate > 192000) {
        init_error = "the sample rate must be 8000-192000";
        return false;
    }
    const e = Engine.create(allocator, .{
        .sample_rate = @intCast(sample_rate),
        .voices = @intCast(std.math.clamp(voices, 1, audio.engine.max_voices)),
    }) catch {
        init_error = "cannot create the audio engine";
        return false;
    };
    const c = audio.Cues.create(allocator, e, 0xc0e5) catch {
        e.destroy();
        init_error = "cannot create the cue layer";
        return false;
    };
    engine = e;
    cues = c;
    music = .init(e);
    init_error = "";
    return true;
}

export fn tune_audio_init(sample_rate: i64, voices: i64) callconv(.c) bool {
    if (engine != null) return true;
    const rate = audio.device.open(.{ .sample_rate = @intCast(std.math.clamp(sample_rate, 8000, 192000)) }) catch |err| {
        init_error = switch (err) {
            error.NoDevice => "cannot open the audio device",
            error.AlreadyOpen => "the audio device is already open",
            error.LayoutMismatch => "sokol_audio's saudio_desc does not match device.zig",
            error.NotStereo => "the audio device is not stereo",
        };
        return false;
    };
    if (!start(rate, voices)) {
        audio.device.close();
        return false;
    }
    with_device = true;
    audio.device.attach(engine);
    return true;
}

export fn tune_audio_init_offline(sample_rate: i64, voices: i64) callconv(.c) bool {
    if (engine != null) return true;
    with_device = false;
    return start(sample_rate, voices);
}

export fn tune_audio_shutdown() callconv(.c) void {
    if (with_device) audio.device.close();
    with_device = false;
    if (cues) |c| c.destroy();
    if (engine) |e| e.destroy();
    music = null;
    cues = null;
    engine = null;
}

/// Offline only: with a device, its thread is the one renderer.
export fn tune_audio_render(out: abi.F32Slice) callconv(.c) bool {
    const e = engine orelse return false;
    if (with_device) return false;
    const buf = out.floats() orelse return false;
    e.render(buf[0 .. buf.len / 2 * 2]);
    return true;
}

export fn tune_audio_update() callconv(.c) void {
    if (engine) |e| e.update();
}

export fn tune_audio_error_copy(out: abi.U8Slice) callconv(.c) i64 {
    const e = engine orelse return abi.copyText(out, if (init_error.len > 0) init_error else "audio is not initialized");
    return abi.copyText(out, e.lastError());
}

/// For failures the Goose side finds itself, such as a file it cannot read,
/// so that `error_copy` stays the one place to ask.
export fn tune_audio_set_error(text: abi.U8Slice) callconv(.c) void {
    if (engine) |e| e.setError(text.bytes() orelse "");
}

export fn tune_audio_sample_rate() callconv(.c) i64 {
    return if (engine) |e| e.sampleRate() else 0;
}

export fn tune_audio_time() callconv(.c) f64 {
    return if (engine) |e| e.time() else 0;
}

export fn tune_audio_active_voices() callconv(.c) i64 {
    return if (engine) |e| e.activeVoices() else 0;
}

export fn tune_audio_master_rms() callconv(.c) f32 {
    return if (engine) |e| e.masterRms() else 0;
}

// --- sounds ------------------------------------------------------------

export fn tune_audio_load_ogg(bytes: abi.U8Slice, streamed: bool) callconv(.c) u64 {
    const e = engine orelse return 0;
    const b = bytes.bytes() orelse return 0;
    const s = e.loadOgg(b, .{ .streamed = streamed }) catch return 0;
    return @backingInt(s);
}

export fn tune_audio_load_pcm(samples: abi.F32Slice, channels: i64, rate: i64) callconv(.c) u64 {
    const e = engine orelse return 0;
    const s = samples.floats() orelse return 0;
    if (channels < 1 or channels > 2 or rate < 1 or rate > 384000) return 0;
    const sound = e.loadPcm(s, @intCast(channels), @intCast(rate)) catch return 0;
    return @backingInt(sound);
}

export fn tune_audio_unload(sound: u64) callconv(.c) void {
    if (engine) |e| e.unload(@fromBackingInt(@intCast(sound)));
}

export fn tune_audio_sound_duration(sound: u64) callconv(.c) f64 {
    return if (engine) |e| e.soundDuration(@fromBackingInt(@intCast(sound))) else 0;
}

// --- voices ------------------------------------------------------------

fn busOf(bus: i64) Bus {
    return if (bus >= 0 and bus < 255) @fromBackingInt(@intCast(bus)) else @fromBackingInt(@intCast(255));
}

fn voiceId(v: ?Voice) u64 {
    return if (v) |x| @backingInt(x) else 0;
}

const PlayOptions = extern struct {
    bus: i64 align(1),
    volume: f32 align(1),
    pan: f32 align(1),
    pitch: f32 align(1),
    looping: bool,
    paused: bool,
    fade_in: f32 align(1),
    near: f32 align(1),
    far: f32 align(1),

    fn at(o: PlayOptions, position: ?audio.Vec3) audio.PlayOptions {
        return .{
            .bus = busOf(o.bus),
            .volume = o.volume,
            .pan = o.pan,
            .pitch = o.pitch,
            .loop = o.looping,
            .paused = o.paused,
            .fade_in = o.fade_in,
            .position = position,
            .near = o.near,
            .far = o.far,
        };
    }

    /// An sfxr voice takes no loop, pause or fade-in.
    fn sfxrAt(o: PlayOptions, position: ?audio.Vec3) audio.PlayOptions {
        var opts = o.at(position);
        opts.loop = false;
        opts.paused = false;
        opts.fade_in = audio.engine.default_fade;
        return opts;
    }
};

comptime {
    abi.checkByValue(PlayOptions, 34);
}

fn play(sound: u64, opts: audio.PlayOptions) u64 {
    const e = engine orelse return 0;
    return voiceId(e.play(@fromBackingInt(@intCast(sound)), opts));
}

export fn tune_audio_play(sound: u64, o: PlayOptions) callconv(.c) u64 {
    return play(sound, o.at(null));
}

// Points cross as three f32s: Goose's packed 12-byte `float3` is too small to
// pass by value the same way on every C ABI (see `abi.checkByValue`).
export fn tune_audio_play_at(sound: u64, x: f32, y: f32, z: f32, o: PlayOptions) callconv(.c) u64 {
    return play(sound, o.at(.{ x, y, z }));
}

fn presetOf(preset: i64) ?audio.sfxr.Preset {
    const tags = std.meta.tags(audio.sfxr.Preset);
    if (preset < 0 or preset >= tags.len) return null;
    return tags[@intCast(preset)];
}

fn playSfxr(preset: i64, opts: audio.PlayOptions) u64 {
    const e = engine orelse return 0;
    const p = presetOf(preset) orelse {
        e.setError("no such sfxr preset");
        return 0;
    };
    return voiceId(e.playSfxrPreset(p, opts));
}

export fn tune_audio_play_sfxr(preset: i64, o: PlayOptions) callconv(.c) u64 {
    return playSfxr(preset, o.sfxrAt(null));
}

export fn tune_audio_play_sfxr_at(preset: i64, x: f32, y: f32, z: f32, o: PlayOptions) callconv(.c) u64 {
    return playSfxr(preset, o.sfxrAt(.{ x, y, z }));
}

// --- positions ---------------------------------------------------------

export fn tune_audio_set_listener(
    x: f32,
    y: f32,
    z: f32,
    forward_x: f32,
    forward_y: f32,
    forward_z: f32,
    up_x: f32,
    up_y: f32,
    up_z: f32,
) callconv(.c) void {
    if (engine) |e| e.setListener(.{
        .position = .{ x, y, z },
        .forward = .{ forward_x, forward_y, forward_z },
        .up = .{ up_x, up_y, up_z },
    });
}

export fn tune_audio_set_distances(near: f32, far: f32) callconv(.c) void {
    if (engine) |e| e.setDistances(near, far);
}

export fn tune_audio_set_position(voice: u64, x: f32, y: f32, z: f32) callconv(.c) void {
    if (engine) |e| e.setPosition(@fromBackingInt(@intCast(voice)), .{ x, y, z });
}

export fn tune_audio_stop(voice: u64, fade: f32) callconv(.c) void {
    if (engine) |e| e.stop(@fromBackingInt(@intCast(voice)), fade);
}

export fn tune_audio_pause(voice: u64) callconv(.c) void {
    if (engine) |e| e.pauseVoice(@fromBackingInt(@intCast(voice)));
}

export fn tune_audio_resume(voice: u64) callconv(.c) void {
    if (engine) |e| e.resumeVoice(@fromBackingInt(@intCast(voice)));
}

export fn tune_audio_set_volume(voice: u64, value: f32) callconv(.c) void {
    if (engine) |e| e.setVolume(@fromBackingInt(@intCast(voice)), value);
}

export fn tune_audio_set_pan(voice: u64, value: f32) callconv(.c) void {
    if (engine) |e| e.setPan(@fromBackingInt(@intCast(voice)), value);
}

export fn tune_audio_set_pitch(voice: u64, value: f32) callconv(.c) void {
    if (engine) |e| e.setPitch(@fromBackingInt(@intCast(voice)), value);
}

export fn tune_audio_seek(voice: u64, seconds: f64) callconv(.c) void {
    if (engine) |e| e.seek(@fromBackingInt(@intCast(voice)), seconds);
}

export fn tune_audio_playing(voice: u64) callconv(.c) bool {
    return if (engine) |e| e.isPlaying(@fromBackingInt(@intCast(voice))) else false;
}

export fn tune_audio_alive(voice: u64) callconv(.c) bool {
    return if (engine) |e| e.isAlive(@fromBackingInt(@intCast(voice))) else false;
}

export fn tune_audio_paused(voice: u64) callconv(.c) bool {
    return if (engine) |e| e.isPaused(@fromBackingInt(@intCast(voice))) else false;
}

export fn tune_audio_position(voice: u64) callconv(.c) f64 {
    return if (engine) |e| e.position(@fromBackingInt(@intCast(voice))) else 0;
}

export fn tune_audio_duration(voice: u64) callconv(.c) f64 {
    return if (engine) |e| e.duration(@fromBackingInt(@intCast(voice))) else 0;
}

export fn tune_audio_stop_all(fade: f32) callconv(.c) void {
    if (engine) |e| e.stopAll(fade);
}

export fn tune_audio_stop_bus(bus: i64, fade: f32) callconv(.c) void {
    if (engine) |e| e.stopBus(busOf(bus), fade);
}

// --- buses -------------------------------------------------------------

export fn tune_audio_bus_create() callconv(.c) i64 {
    const e = engine orelse return -1;
    return if (e.createBus()) |b| @backingInt(b) else -1;
}

export fn tune_audio_bus_set_volume(bus: i64, value: f32) callconv(.c) void {
    if (engine) |e| e.setBusVolume(busOf(bus), value);
}

export fn tune_audio_bus_set_pan(bus: i64, value: f32) callconv(.c) void {
    if (engine) |e| e.setBusPan(busOf(bus), value);
}

export fn tune_audio_bus_set_pitch(bus: i64, value: f32) callconv(.c) void {
    if (engine) |e| e.setBusPitch(busOf(bus), value);
}

export fn tune_audio_bus_set_muted(bus: i64, muted: bool) callconv(.c) void {
    if (engine) |e| e.setBusMuted(busOf(bus), muted);
}

export fn tune_audio_bus_set_paused(bus: i64, paused: bool) callconv(.c) void {
    if (engine) |e| e.setBusPaused(busOf(bus), paused);
}

export fn tune_audio_bus_peak(bus: i64) callconv(.c) f32 {
    return if (engine) |e| e.busPeak(busOf(bus)) else 0;
}

// --- effects -----------------------------------------------------------

fn kindOf(kind: i64) ?audio.effects.Kind {
    const tags = std.meta.tags(audio.effects.Kind);
    if (kind < 0 or kind >= tags.len) return null;
    return tags[@intCast(kind)];
}

const Effect = extern struct {
    kind: i64 align(1),
    a: f32 align(1),
    b: f32 align(1),
    c: f32 align(1),

    fn params(fx: Effect) ?audio.effects.Params {
        const k = kindOf(fx.kind) orelse return null;
        return .fromFloats(k, fx.a, fx.b, fx.c);
    }
};

comptime {
    abi.checkByValue(Effect, 20);
}

fn addEffect(target: audio.engine.EffectTarget, fx: Effect) i64 {
    const e = engine orelse return -1;
    const params = fx.params() orelse {
        e.setError("no such effect kind");
        return -1;
    };
    return if (e.addEffect(target, params)) |slot| slot else -1;
}

fn setEffect(target: audio.engine.EffectTarget, slot: i64, fx: Effect) bool {
    const e = engine orelse return false;
    const params = fx.params() orelse return false;
    if (slot < 0 or slot >= audio.effects.max_chain) return false;
    return e.setEffect(target, @intCast(slot), params);
}

fn removeEffect(target: audio.engine.EffectTarget, slot: i64) void {
    const e = engine orelse return;
    if (slot < 0 or slot >= audio.effects.max_chain) return;
    e.removeEffect(target, @intCast(slot));
}

export fn tune_audio_bus_add_effect(bus: i64, fx: Effect) callconv(.c) i64 {
    return addEffect(.{ .bus = busOf(bus) }, fx);
}

export fn tune_audio_bus_set_effect(bus: i64, slot: i64, fx: Effect) callconv(.c) bool {
    return setEffect(.{ .bus = busOf(bus) }, slot, fx);
}

export fn tune_audio_bus_remove_effect(bus: i64, slot: i64) callconv(.c) void {
    removeEffect(.{ .bus = busOf(bus) }, slot);
}

export fn tune_audio_voice_add_effect(voice: u64, fx: Effect) callconv(.c) i64 {
    return addEffect(.{ .voice = @fromBackingInt(@intCast(voice)) }, fx);
}

export fn tune_audio_voice_set_effect(voice: u64, slot: i64, fx: Effect) callconv(.c) bool {
    return setEffect(.{ .voice = @fromBackingInt(@intCast(voice)) }, slot, fx);
}

export fn tune_audio_voice_remove_effect(voice: u64, slot: i64) callconv(.c) void {
    removeEffect(.{ .voice = @fromBackingInt(@intCast(voice)) }, slot);
}

// --- Walzer songs ------------------------------------------------------

export fn tune_audio_load_song_bank(bytes: abi.U8Slice) callconv(.c) u64 {
    const e = engine orelse return 0;
    const b = bytes.bytes() orelse return 0;
    const bank = e.loadSongBank(b) catch return 0;
    return @backingInt(bank);
}

export fn tune_audio_unload_song_bank(bank: u64) callconv(.c) void {
    if (engine) |e| e.unloadSongBank(@fromBackingInt(@intCast(bank)));
}

export fn tune_audio_load_song(bytes: abi.U8Slice, bank: u64) callconv(.c) u64 {
    const e = engine orelse return 0;
    const b = bytes.bytes() orelse return 0;
    const song = e.loadSong(b, @fromBackingInt(@intCast(bank))) catch return 0;
    return @backingInt(song);
}

export fn tune_audio_unload_song(song: u64) callconv(.c) void {
    if (engine) |e| e.unloadSong(@fromBackingInt(@intCast(song)));
}

const SongOptions = extern struct {
    bus: i64 align(1),
    volume: f32 align(1),
    fade_in: f32 align(1),
    intensity: f32 align(1),
    paused: bool,
};

comptime {
    abi.checkByValue(SongOptions, 21);
}

export fn tune_audio_play_song(song: u64, o: SongOptions) callconv(.c) u64 {
    const e = engine orelse return 0;
    return voiceId(e.playSong(@fromBackingInt(@intCast(song)), .{
        .bus = busOf(o.bus),
        .volume = o.volume,
        .fade_in = o.fade_in,
        .paused = o.paused,
    }, o.intensity));
}

export fn tune_audio_set_intensity(voice: u64, value: f32) callconv(.c) void {
    if (engine) |e| e.setIntensity(@fromBackingInt(@intCast(voice)), value);
}

export fn tune_audio_set_song_filter(voice: u64, lowpass_hz: f32, highpass_hz: f32) callconv(.c) void {
    if (engine) |e| e.setSongFilter(@fromBackingInt(@intCast(voice)), lowpass_hz, highpass_hz);
}

export fn tune_audio_song_voices(voice: u64) callconv(.c) i64 {
    return if (engine) |e| e.songVoices(@fromBackingInt(@intCast(voice))) else 0;
}

export fn tune_audio_song_duration(song: u64) callconv(.c) f64 {
    return if (engine) |e| e.songDuration(@fromBackingInt(@intCast(song))) else 0;
}

export fn tune_audio_song_looping(song: u64) callconv(.c) bool {
    return if (engine) |e| e.songLooping(@fromBackingInt(@intCast(song))) else false;
}

export fn tune_audio_song_rate(song: u64) callconv(.c) i64 {
    return if (engine) |e| e.songRate(@fromBackingInt(@intCast(song))) else 0;
}

// --- cues --------------------------------------------------------------

export fn tune_audio_cue_set_create() callconv(.c) u64 {
    const c = cues orelse return 0;
    return if (c.createSet()) |s| @backingInt(s) else 0;
}

export fn tune_audio_cue_set_destroy(set: u64) callconv(.c) void {
    if (cues) |c| c.destroySet(@fromBackingInt(@intCast(set)));
}

export fn tune_audio_cue_set_load_ogg(set: u64, bytes: abi.U8Slice, streamed: bool) callconv(.c) u64 {
    const c = cues orelse return 0;
    const b = bytes.bytes() orelse return 0;
    const sound = c.loadOgg(@fromBackingInt(@intCast(set)), b, .{ .streamed = streamed }) catch return 0;
    return @backingInt(sound);
}

const CueOptions = extern struct {
    bus: i64 align(1),
    volume_min: f32 align(1),
    volume_max: f32 align(1),
    pitch_min: f32 align(1),
    pitch_max: f32 align(1),
    pan_min: f32 align(1),
    pan_max: f32 align(1),
    cooldown: f32 align(1),
    max_voices: i64 align(1),
    steal_oldest: bool,
    looping: bool,
    near: f32 align(1),
    far: f32 align(1),

    fn from(o: audio.cues.CueOptions) CueOptions {
        return .{
            .bus = @backingInt(o.bus),
            .volume_min = o.volume.min,
            .volume_max = o.volume.max,
            .pitch_min = o.pitch.min,
            .pitch_max = o.pitch.max,
            .pan_min = o.pan.min,
            .pan_max = o.pan.max,
            .cooldown = o.cooldown,
            .max_voices = o.max_voices,
            .steal_oldest = o.steal == .oldest,
            .looping = o.loop,
            .near = o.near,
            .far = o.far,
        };
    }

    fn options(o: CueOptions) audio.cues.CueOptions {
        return .{
            .bus = busOf(o.bus),
            .volume = .{ .min = o.volume_min, .max = o.volume_max },
            .pitch = .{ .min = o.pitch_min, .max = o.pitch_max },
            .pan = .{ .min = o.pan_min, .max = o.pan_max },
            .cooldown = if (std.math.isFinite(o.cooldown)) @max(o.cooldown, 0) else 0,
            .max_voices = @intCast(std.math.clamp(o.max_voices, 0, std.math.maxInt(u16))),
            .steal = if (o.steal_oldest) .oldest else .reject,
            .loop = o.looping,
            .near = o.near,
            .far = o.far,
        };
    }
};

comptime {
    abi.checkByValue(CueOptions, 54);
}

export fn tune_audio_cue_create(set: u64, o: CueOptions) callconv(.c) u64 {
    const c = cues orelse return 0;
    return if (c.createCue(@fromBackingInt(@intCast(set)), o.options())) |cue| @backingInt(cue) else 0;
}

/// The defaults for a cue that is gone.
export fn tune_audio_cue_options(cue: u64) callconv(.c) CueOptions {
    const c = cues orelse return .from(.{});
    const o = c.options(@fromBackingInt(@intCast(cue))) orelse return .from(.{});
    return .from(o.*);
}

export fn tune_audio_cue_configure(cue: u64, o: CueOptions) callconv(.c) bool {
    const c = cues orelse return false;
    const current = c.options(@fromBackingInt(@intCast(cue))) orelse return false;
    current.* = o.options();
    return true;
}

export fn tune_audio_cue_destroy(cue: u64) callconv(.c) void {
    if (cues) |c| c.destroyCue(@fromBackingInt(@intCast(cue)));
}

export fn tune_audio_cue_add_sound(cue: u64, sound: u64) callconv(.c) bool {
    const c = cues orelse return false;
    return c.addVariant(@fromBackingInt(@intCast(cue)), .{ .sound = @fromBackingInt(@intCast(sound)) });
}

export fn tune_audio_cue_add_sfxr(cue: u64, preset: i64) callconv(.c) bool {
    const c = cues orelse return false;
    const p = presetOf(preset) orelse return false;
    return c.addVariant(@fromBackingInt(@intCast(cue)), .{ .sfxr = p });
}

export fn tune_audio_cue_add_ogg(cue: u64, bytes: abi.U8Slice, streamed: bool) callconv(.c) u64 {
    const c = cues orelse return 0;
    const b = bytes.bytes() orelse return 0;
    const sound = c.addOgg(@fromBackingInt(@intCast(cue)), b, .{ .streamed = streamed }) catch return 0;
    return @backingInt(sound);
}

export fn tune_audio_cue_play(cue: u64) callconv(.c) u64 {
    const c = cues orelse return 0;
    return voiceId(c.play(@fromBackingInt(@intCast(cue))));
}

export fn tune_audio_cue_play_at(cue: u64, x: f32, y: f32, z: f32) callconv(.c) u64 {
    const c = cues orelse return 0;
    return voiceId(c.playAt(@fromBackingInt(@intCast(cue)), .{ x, y, z }));
}

export fn tune_audio_cue_stop(cue: u64, fade: f32) callconv(.c) void {
    if (cues) |c| c.stop(@fromBackingInt(@intCast(cue)), fade);
}

export fn tune_audio_cue_live_voices(cue: u64) callconv(.c) i64 {
    const c = cues orelse return 0;
    return @intCast(c.liveVoices(@fromBackingInt(@intCast(cue))));
}

// --- the music slot ----------------------------------------------------

const MusicOptions = extern struct {
    crossfade: f32 align(1),
    intensity: f32 align(1),
    volume: f32 align(1),
    bus: i64 align(1),
};

comptime {
    abi.checkByValue(MusicOptions, 20);
}

export fn tune_audio_music_play(song: u64, o: MusicOptions) callconv(.c) u64 {
    const m = if (music) |*m| m else return 0;
    return voiceId(m.play(@fromBackingInt(@intCast(song)), .{
        .crossfade = if (std.math.isFinite(o.crossfade)) o.crossfade else 0,
        .intensity = o.intensity,
        .volume = o.volume,
        .bus = busOf(o.bus),
    }));
}

export fn tune_audio_music_stop(fade: f32) callconv(.c) void {
    if (music) |*m| m.stop(fade);
}

export fn tune_audio_music_set_intensity(value: f32) callconv(.c) void {
    if (music) |*m| m.setIntensity(value);
}

export fn tune_audio_music_voice() callconv(.c) u64 {
    return if (music) |*m| voiceId(m.current()) else 0;
}
