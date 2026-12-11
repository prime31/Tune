//! Offline tests of the whole engine: they render without a device and
//! check what comes out. `std.testing.allocator` fails any test that leaks,
//! which covers the deferred-free paths.

const std = @import("std");
const testing = std.testing;
const audio = @import("audio.zig");
const format = @import("../song/format.zig");
const test_song = @import("../song/test_song.zig");

const Engine = audio.Engine;

const gunshot_ogg = @embedFile("fixture_gunshot_ogg"); // 24 kHz stereo, 1.056 s
const drips_ogg = @embedFile("fixture_drips_ogg"); // 48 kHz mono, 21.48 s
const smoke_tune = @embedFile("fixture_smoke_tune"); // 48 kHz loop
// The same song packed with --bank, and its Vorbis sample bank.
const banked_tune = @embedFile("fixture_bank_tune");
const smoke_tunebank = @embedFile("fixture_bank_tunebank");

const rate = 48000;

fn makeEngine() !*Engine {
    return Engine.create(testing.allocator, .{ .sample_rate = rate });
}

const Capture = struct {
    peak: f32 = 0,
    sumsq: f64 = 0,
    samples: usize = 0,
    max_step: f32 = 0,
    /// The last sample; the first one has nothing to step from.
    last: ?f32 = null,
    /// The same for the right channel, where a test looks at both sides.
    right_max_step: f32 = 0,
    right_last: ?f32 = null,

    fn rms(self: Capture) f32 {
        if (self.samples == 0) return 0;
        return @floatCast(@sqrt(self.sumsq / @as(f64, @floatFromInt(self.samples))));
    }
};

/// Renders `secs` in device-sized blocks, updating between them like a game
/// frame loop, and measures the left channel (and the right one's steps).
fn run(engine: *Engine, secs: f32) Capture {
    var cap: Capture = .{};
    var buf: [480 * 2]f32 = undefined;
    var left: usize = @intFromFloat(secs * rate);
    while (left > 0) {
        const n: usize = @min(left, 480);
        engine.render(buf[0 .. n * 2]);
        engine.update();
        for (0..n) |i| {
            const s = buf[i * 2];
            cap.peak = @max(cap.peak, @abs(s));
            cap.sumsq += @as(f64, s) * s;
            if (cap.last) |prev| cap.max_step = @max(cap.max_step, @abs(s - prev));
            cap.last = s;
            const r = buf[i * 2 + 1];
            if (cap.right_last) |prev| cap.right_max_step = @max(cap.right_max_step, @abs(r - prev));
            cap.right_last = r;
            cap.samples += 1;
        }
        left -= n;
    }
    return cap;
}

/// A constant 0.5 signal: any step in the output is the engine's doing.
fn dcSound(engine: *Engine, secs: f32) !audio.Sound {
    const n: usize = @intFromFloat(secs * rate);
    const samples = try testing.allocator.alloc(f32, n);
    defer testing.allocator.free(samples);
    @memset(samples, 0.5);
    return engine.loadPcm(samples, 1, rate);
}

test "starting and stopping a voice ramps instead of stepping" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 1);
    const voice = engine.play(sound, .{ .pan = -1 }).?;
    const start = run(engine, 0.1);
    // A 5 ms fade over 0.5 moves at most 0.5/240 per frame; a click is 0.5.
    try testing.expect(start.max_step < 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.5), start.last.?, 0.001);
    engine.stop(voice, 0.005);
    const stop = run(engine, 0.05);
    try testing.expect(stop.max_step < 0.01);
    try testing.expectEqual(@as(f32, 0), stop.last.?);
    try testing.expect(!engine.isAlive(voice));
}

test "a volume change ramps across a block" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 1);
    const voice = engine.play(sound, .{ .pan = -1, .fade_in = 0 }).?;
    _ = run(engine, 0.05);
    engine.setVolume(voice, 0);
    const cap = run(engine, 0.05);
    try testing.expect(cap.max_step < 0.01);
    try testing.expectEqual(@as(f32, 0), cap.last.?);
}

test "a muted bus is silent while its voices keep moving" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 2);
    const voice = engine.play(sound, .{ .bus = .ambience }).?;
    engine.setBusMuted(.ambience, true);
    _ = run(engine, 0.02);
    const muted = run(engine, 0.2);
    try testing.expectEqual(@as(f32, 0), muted.peak);
    try testing.expect(engine.position(voice) > 0.2);
}

test "a paused bus fades out and holds its voices still" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 2);
    const voice = engine.play(sound, .{ .bus = .sfx }).?;
    _ = run(engine, 0.1);
    engine.setBusPaused(.sfx, true);
    _ = run(engine, 0.02);
    const held = engine.position(voice);
    const paused = run(engine, 0.2);
    try testing.expectEqual(@as(f32, 0), paused.peak);
    try testing.expectEqual(held, engine.position(voice));
    engine.setBusPaused(.sfx, false);
    const resumed = run(engine, 0.1);
    try testing.expect(resumed.max_step < 0.01);
    try testing.expect(engine.position(voice) > held);
}

test "a paused voice resumes where it stopped" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 2);
    const voice = engine.play(sound, .{}).?;
    _ = run(engine, 0.1);
    engine.pauseVoice(voice);
    _ = run(engine, 0.02);
    const held = engine.position(voice);
    try testing.expect(!engine.isPlaying(voice) and engine.isAlive(voice));
    _ = run(engine, 0.1);
    try testing.expectEqual(held, engine.position(voice));
    engine.resumeVoice(voice);
    _ = run(engine, 0.1);
    try testing.expect(engine.isPlaying(voice));
    try testing.expect(engine.position(voice) > held);
}

test "a decoded Ogg plays for its duration at another rate" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try engine.loadOgg(gunshot_ogg, .{});
    try testing.expectApproxEqAbs(@as(f64, 1.056), engine.soundDuration(sound), 0.01);
    const voice = engine.play(sound, .{}).?;
    const cap = run(engine, 1.0);
    try testing.expect(cap.peak > 0.05);
    try testing.expect(engine.isAlive(voice));
    _ = run(engine, 0.1);
    try testing.expect(!engine.isAlive(voice));
}

test "a streamed Ogg sounds like the decoded one and may overlap itself" {
    const engine = try makeEngine();
    defer engine.destroy();
    const decoded = try engine.loadOgg(drips_ogg, .{});
    const streamed = try engine.loadOgg(drips_ogg, .{ .streamed = true });
    try testing.expect(engine.isStreamed(streamed));

    _ = engine.play(decoded, .{ .fade_in = 0 }).?;
    const a = run(engine, 1);
    engine.stopAll(0);
    _ = run(engine, 0.05);

    const first = engine.play(streamed, .{ .fade_in = 0 }).?;
    const second = engine.play(streamed, .{ .fade_in = 0 }).?;
    engine.setVolume(second, 0);
    const b = run(engine, 1);
    try testing.expect(engine.isAlive(first) and engine.isAlive(second));
    try testing.expectApproxEqRel(a.rms(), b.rms(), 0.01);
}

test "a looping streamed sound wraps its position" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try engine.loadOgg(gunshot_ogg, .{ .streamed = true });
    const voice = engine.play(sound, .{ .loop = true }).?;
    _ = run(engine, 1.5);
    try testing.expect(engine.isAlive(voice));
    try testing.expect(engine.position(voice) < 1.0);
}

test "sfxr follows the voice and bus pitch" {
    const engine = try makeEngine();
    defer engine.destroy();
    var params = audio.sfxr.Params{};
    var prng = std.Random.DefaultPrng.init(1);
    params.apply(.tone, prng.random()); // a 1 s tone
    engine.setBusPitch(.ui, 2);
    const voice = engine.playSfxr(params, .{ .bus = .ui }).?;
    _ = run(engine, 0.45);
    try testing.expect(engine.isAlive(voice));
    _ = run(engine, 0.1);
    try testing.expect(!engine.isAlive(voice));
}

test "unloading a playing sound fades it out, then frees it" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 2);
    const voice = engine.play(sound, .{}).?;
    _ = run(engine, 0.05);
    engine.unload(sound);
    try testing.expect(engine.play(sound, .{}) == null);
    const cap = run(engine, 0.05);
    try testing.expect(cap.max_step < 0.01);
    try testing.expect(!engine.isAlive(voice));
}

test "a removed effect is freed only after the mixer lets go of it" {
    const engine = try makeEngine();
    defer engine.destroy();
    const slot = engine.addEffect(.{ .bus = .sfx }, .{ .reverb = .{} }).?;
    _ = engine.addEffect(.{ .bus = .master }, .{ .lowpass = .{ .cutoff = 2000 } }).?;
    _ = run(engine, 0.01);
    try testing.expect(engine.setEffect(.{ .bus = .sfx }, slot, .{ .reverb = .{ .wet = 0.8 } }));
    try testing.expect(!engine.setEffect(.{ .bus = .sfx }, slot, .{ .delay = .{} }));
    engine.removeEffect(.{ .bus = .sfx }, slot);
    // Not freed before a render applies the detach.
    engine.update();
    try testing.expectEqual(@as(usize, 1), engine.garbage.items.len);
    _ = run(engine, 0.01);
    try testing.expectEqual(@as(usize, 0), engine.garbage.items.len);
}

test "a bus reverb keeps ringing after its voice ends" {
    const engine = try makeEngine();
    defer engine.destroy();
    _ = engine.addEffect(.{ .bus = .sfx }, .{ .reverb = .{ .time = 2, .wet = 0.5 } }).?;
    const sound = try dcSound(engine, 0.05);
    const voice = engine.play(sound, .{}).?;
    _ = run(engine, 0.1);
    try testing.expect(!engine.isAlive(voice));
    const tail = run(engine, 0.2);
    try testing.expect(tail.peak > 0.001);
}

test "a voice effect is freed with its voice" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 0.05);
    const voice = engine.play(sound, .{}).?;
    _ = engine.addEffect(.{ .voice = voice }, .{ .delay = .{} }).?;
    _ = run(engine, 0.2);
    try testing.expect(!engine.isAlive(voice));
}

test "a cue caps its voices by stealing the oldest, or rejects" {
    const engine = try makeEngine();
    defer engine.destroy();
    const cues = try audio.Cues.create(testing.allocator, engine, 1);
    defer cues.destroy();
    const set = cues.createSet().?;
    const sound = try cues.loadOgg(set, gunshot_ogg, .{});
    const cue = cues.createCue(set, .{ .max_voices = 3, .pitch = .{ .min = 0.9, .max = 1.1 } }).?;
    try testing.expect(cues.addVariant(cue, .{ .sound = sound }));

    var first: ?audio.Voice = null;
    for (0..10) |i| {
        const v = cues.play(cue).?;
        if (i == 0) first = v;
        try testing.expect(cues.liveVoices(cue) <= 3);
    }
    _ = run(engine, 0.02);
    try testing.expect(!engine.isAlive(first.?));

    cues.options(cue).?.steal = .reject;
    try testing.expect(cues.play(cue) == null);
    try testing.expectEqualStrings("the cue is at its voice cap", engine.lastError());
}

test "a cue cools down in audio time" {
    const engine = try makeEngine();
    defer engine.destroy();
    const cues = try audio.Cues.create(testing.allocator, engine, 1);
    defer cues.destroy();
    const set = cues.createSet().?;
    const cue = cues.createCue(set, .{ .cooldown = 0.1 }).?;
    try testing.expect(cues.addVariant(cue, .{ .sfxr = .blip_select }));
    try testing.expect(cues.play(cue) != null);
    try testing.expect(cues.play(cue) == null);
    _ = run(engine, 0.11);
    try testing.expect(cues.play(cue) != null);
}

test "destroying a cue set with live voices stops and frees everything" {
    const engine = try makeEngine();
    defer engine.destroy();
    const cues = try audio.Cues.create(testing.allocator, engine, 1);
    defer cues.destroy();
    const set = cues.createSet().?;
    const sound = try cues.loadOgg(set, gunshot_ogg, .{});
    const ambience = try cues.loadOgg(set, drips_ogg, .{ .streamed = true });
    const shot = cues.createCue(set, .{}).?;
    _ = cues.addVariant(shot, .{ .sound = sound });
    _ = cues.addVariant(shot, .{ .sfxr = .explosion });
    const amb = cues.createCue(set, .{ .bus = .ambience, .loop = true }).?;
    _ = cues.addVariant(amb, .{ .sound = ambience });
    for (0..4) |_| _ = cues.play(shot).?;
    const loop = cues.play(amb).?;
    _ = run(engine, 0.1);

    cues.destroySet(set);
    try testing.expect(cues.play(shot) == null);
    // Noise content steps freely, so check the fade lands on silence.
    const after = run(engine, 0.05);
    try testing.expectEqual(@as(f32, 0), after.last.?);
    try testing.expect(!engine.isAlive(loop));
    try testing.expectEqual(@as(u32, 0), engine.activeVoices());
}

test "a cue adds an Ogg file to its own set as a variant" {
    const engine = try makeEngine();
    defer engine.destroy();
    const cues = try audio.Cues.create(testing.allocator, engine, 1);
    defer cues.destroy();
    const set = cues.createSet().?;
    const cue = cues.createCue(set, .{}).?;
    const sound = try cues.addOgg(cue, gunshot_ogg, .{});
    try testing.expect(engine.soundDuration(sound) > 1);
    const voice = cues.play(cue).?;
    try testing.expect(run(engine, 0.1).peak > 0);
    try testing.expectError(error.InvalidOgg, cues.addOgg(cue, "nope", .{}));

    // The set owns the sound: destroying it unloads it.
    cues.destroySet(set);
    _ = run(engine, 0.05);
    try testing.expect(!engine.isAlive(voice));
    try testing.expectEqual(@as(f64, 0), engine.soundDuration(sound));
}

// --- positions -----------------------------------------------------------
//
// The DC sound is mono, so at the centre each side gets 0.5 * cos(45°), and
// hard to one side that side gets the full 0.5 times the distance gain.

const centre: f32 = 0.5 * @sqrt(0.5);

test "a positional voice fades with its distance and pans to its side" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 2);
    const voice = engine.play(sound, .{ .position = .{ 0, 0, 0 }, .fade_in = 0 }).?;
    const at_listener = run(engine, 0.05);
    try testing.expectApproxEqAbs(centre, at_listener.last.?, 1e-4);
    try testing.expectApproxEqAbs(centre, at_listener.right_last.?, 1e-4);

    // Halfway from near (1) to far (50), to the right: a quarter, all right.
    engine.setPosition(voice, .{ 25.5, 0, 0 });
    const right = run(engine, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 0), right.last.?, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.125), right.right_last.?, 1e-4);

    engine.setPosition(voice, .{ -25.5, 0, 0 });
    const left = run(engine, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 0.125), left.last.?, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), left.right_last.?, 1e-4);

    // Straight ahead it is centred again, and at far it is silent.
    engine.setPosition(voice, .{ 0, 0, 25.5 });
    const ahead = run(engine, 0.05);
    try testing.expectApproxEqAbs(ahead.last.?, ahead.right_last.?, 1e-6);
    engine.setPosition(voice, .{ 0, 0, 50 });
    try testing.expectEqual(@as(f32, 0), run(engine, 0.05).last.?);
}

test "a voice's own pan and distances join its position" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 1);
    // Hard left by its position, pulled back to the centre by its pan.
    _ = engine.play(sound, .{ .position = .{ -0.5, 0, 0 }, .near = 0.5, .far = 2, .pan = 1, .fade_in = 0 }).?;
    const pulled = run(engine, 0.05);
    try testing.expectApproxEqAbs(centre, pulled.last.?, 1e-4);
    try testing.expectApproxEqAbs(centre, pulled.right_last.?, 1e-4);

    // Its far is 2, so 3 away is silent though the engine's far is 50.
    engine.stopAll(0);
    _ = run(engine, 0.05);
    _ = engine.play(sound, .{ .position = .{ 0, 0, 3 }, .far = 2, .fade_in = 0 }).?;
    try testing.expectEqual(@as(f32, 0), run(engine, 0.05).peak);
    engine.setDistances(1, 5);
    try testing.expectEqual(@as(f32, 0), run(engine, 0.05).peak);
}

test "moving the listener or a voice ramps the gains" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 2);
    const voice = engine.play(sound, .{ .position = .{ 0, 0, 0 }, .fade_in = 0 }).?;
    _ = run(engine, 0.05);

    // The listener jumps: the voice is now hard left and a quarter as loud.
    engine.setListener(.{ .position = .{ 25.5, 0, 0 } });
    const listener = run(engine, 0.05);
    try testing.expect(listener.max_step < 0.01 and listener.right_max_step < 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.125), listener.last.?, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), listener.right_last.?, 1e-4);

    // The voice jumps onto the listener: back to the centre at full level.
    engine.setPosition(voice, .{ 25.5, 0, 0 });
    const moved = run(engine, 0.05);
    try testing.expect(moved.max_step < 0.01 and moved.right_max_step < 0.01);
    try testing.expectApproxEqAbs(centre, moved.last.?, 1e-4);

    // New default distances reach a playing voice too.
    engine.setPosition(voice, .{ 25.5, 0, 3 });
    engine.setDistances(1, 5);
    const nearer = run(engine, 0.05);
    try testing.expect(nearer.max_step < 0.01);
    try testing.expectApproxEqAbs(centre * 0.25, nearer.last.?, 1e-4);
}

test "turning the listener swaps the sides, and height is distance" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 2);
    // Halfway to far, on +X: the listener's right while it faces -Z.
    _ = engine.play(sound, .{ .position = .{ 25.5, 0, 0 }, .fade_in = 0 }).?;
    const facing_away = run(engine, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 0.125), facing_away.right_last.?, 1e-4);

    // Turned to face +Z, the same voice is on the left, without a step.
    engine.setListener(.{ .forward = .{ 0, 0, 1 } });
    const turned = run(engine, 0.05);
    try testing.expect(turned.max_step < 0.01 and turned.right_max_step < 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.125), turned.last.?, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), turned.right_last.?, 1e-4);

    // Straight overhead it is centred, and as quiet as at the same distance
    // to the side.
    engine.stopAll(0);
    _ = run(engine, 0.05);
    _ = engine.play(sound, .{ .position = .{ 0, 25.5, 0 }, .fade_in = 0 }).?;
    const above = run(engine, 0.05);
    try testing.expectApproxEqAbs(centre * 0.25, above.last.?, 1e-4);
    try testing.expectApproxEqAbs(above.last.?, above.right_last.?, 1e-6);
}

test "a voice becomes positional when it is moved" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 1);
    const voice = engine.play(sound, .{ .fade_in = 0 }).?;
    engine.setListener(.{ .position = .{ 100, 0, 100 } });
    try testing.expectApproxEqAbs(centre, run(engine, 0.05).last.?, 1e-4);
    engine.setPosition(voice, .{ 0, 0, 0 });
    try testing.expectEqual(@as(f32, 0), run(engine, 0.05).last.?);
}

test "a voice past far keeps running silently" {
    const engine = try makeEngine();
    defer engine.destroy();
    const sound = try dcSound(engine, 0.1);
    const voice = engine.play(sound, .{ .loop = true, .position = .{ 1000, 0, 0 } }).?;
    const far = run(engine, 0.5);
    try testing.expectEqual(@as(f32, 0), far.peak);
    try testing.expect(engine.isPlaying(voice));
    try testing.expectEqual(@as(u32, 1), engine.activeVoices());

    engine.setListener(.{ .position = .{ 1000, 0, 0 } });
    try testing.expectApproxEqAbs(centre, run(engine, 0.05).last.?, 1e-4);
}

test "a song voice and an sfxr voice can be positional" {
    const engine = try makeEngine();
    defer engine.destroy();
    const song = try engine.loadSong(smoke_tune, .none);
    const music = engine.playSong(song, .{ .bus = .music, .position = .{ 60, 0, 0 } }, 1).?;
    _ = engine.playSfxrPreset(.explosion, .{ .position = .{ 0, 0, -60 } }).?;
    try testing.expectEqual(@as(f32, 0), run(engine, 0.3).peak);
    engine.setPosition(music, .{ 0, 0, 0 });
    try testing.expect(run(engine, 0.3).peak > 0);
}

test "a cue plays at a position with its own distances" {
    const engine = try makeEngine();
    defer engine.destroy();
    const cues = try audio.Cues.create(testing.allocator, engine, 1);
    defer cues.destroy();
    const set = cues.createSet().?;
    const sound = try dcSound(engine, 1);
    defer engine.unload(sound);
    const cue = cues.createCue(set, .{ .near = 1, .far = 10 }).?;
    try testing.expect(cues.addVariant(cue, .{ .sound = sound }));

    // 5.5 is halfway from 1 to 10: a quarter as loud, all on the right.
    _ = cues.playAt(cue, .{ 5.5, 0, 0 }).?;
    const heard = run(engine, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 0), heard.last.?, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.125), heard.right_last.?, 1e-4);

    // Past the cue's far it is silent, though within the engine's.
    cues.stop(cue, 0);
    _ = run(engine, 0.05);
    const distant = cues.playAt(cue, .{ 0, 0, 12 }).?;
    try testing.expectEqual(@as(f32, 0), run(engine, 0.05).peak);
    try testing.expect(engine.isPlaying(distant));

    // A plain trigger is not positional.
    cues.stop(cue, 0);
    engine.setListener(.{ .position = .{ 500, 0, 500 } });
    _ = run(engine, 0.05);
    _ = cues.play(cue).?;
    try testing.expectApproxEqAbs(centre, run(engine, 0.05).last.?, 1e-3);
}

// --- the music slot ------------------------------------------------------

test "changing the music crossfades and leaves only the new voice" {
    const engine = try makeEngine();
    defer engine.destroy();
    const bank = try engine.loadSongBank(smoke_tunebank);
    const a = try engine.loadSong(smoke_tune, .none);
    const b = try engine.loadSong(banked_tune, bank);
    var music = audio.Music.init(engine);
    try testing.expect(music.current() == null);

    // Into an empty slot the crossfade is only a fade-in; skip it, so the
    // first song is at full level when the second one comes.
    const first = music.play(a, .{ .crossfade = 0 }).?;
    _ = run(engine, 0.3);
    try testing.expectEqual(first, music.current().?);

    const second = music.play(b, .{ .crossfade = 0.2 }).?;
    try testing.expect(second != first);
    try testing.expectEqual(second, music.current().?);
    // Halfway through, both sound.
    _ = run(engine, 0.1);
    try testing.expect(engine.isAlive(first) and engine.isAlive(second));
    try testing.expectEqual(@as(u32, 2), engine.activeVoices());

    const after = run(engine, 0.2);
    try testing.expect(!engine.isAlive(first));
    try testing.expect(engine.isPlaying(second));
    try testing.expectEqual(@as(u32, 1), engine.activeVoices());
    try testing.expect(after.peak > 0);
}

test "playing the current music again does not restart it" {
    const engine = try makeEngine();
    defer engine.destroy();
    const song = try engine.loadSong(smoke_tune, .none);
    var music = audio.Music.init(engine);
    const voice = music.play(song, .{ .intensity = 0 }).?;
    _ = run(engine, 0.5);
    const at = engine.position(voice);
    const quiet = run(engine, 2);

    try testing.expectEqual(voice, music.play(song, .{ .intensity = 1 }).?);
    try testing.expectEqual(@as(u32, 1), engine.activeVoices());
    _ = run(engine, 0.5);
    try testing.expect(engine.position(voice) > at);
    // It took the new intensity.
    try testing.expect(run(engine, 2).rms() > quiet.rms());
    music.setIntensity(0);
    _ = run(engine, 0.5);
    try testing.expect(run(engine, 2).rms() < quiet.rms() * 1.5);
}

test "stopping the music fades it out and empties the slot" {
    const engine = try makeEngine();
    defer engine.destroy();
    const song = try engine.loadSong(smoke_tune, .none);
    var music = audio.Music.init(engine);
    const voice = music.play(song, .{ .crossfade = 0 }).?;
    _ = run(engine, 0.3);

    music.stop(0.2);
    try testing.expect(music.current() == null);
    // Still fading halfway through, gone after.
    _ = run(engine, 0.1);
    try testing.expect(engine.isAlive(voice));
    const after = run(engine, 0.15);
    try testing.expect(!engine.isAlive(voice));
    try testing.expectEqual(@as(f32, 0), after.last.?);

    // The same song starts afresh from an empty slot.
    const again = music.play(song, .{}).?;
    try testing.expect(again != voice);
}

test "the music slot survives its song being unloaded" {
    const engine = try makeEngine();
    defer engine.destroy();
    const a = try engine.loadSong(smoke_tune, .none);
    const b = try engine.loadSong(smoke_tune, .none);
    var music = audio.Music.init(engine);
    const voice = music.play(a, .{}).?;
    _ = run(engine, 0.1);

    engine.unloadSong(a);
    try testing.expect(music.current() == null);
    try testing.expect(music.play(a, .{}) == null);
    try testing.expectEqualStrings("no such song", engine.lastError());
    music.setIntensity(1);
    _ = run(engine, 0.05);
    try testing.expect(!engine.isAlive(voice));

    // A song that cannot start leaves the current music playing.
    const next = music.play(b, .{}).?;
    try testing.expect(music.play(a, .{}) == null);
    try testing.expectEqual(next, music.current().?);
}

test "a Walzer song plays on the music bus and follows intensity" {
    const engine = try makeEngine();
    defer engine.destroy();
    const song = try engine.loadSong(smoke_tune, .none);
    try testing.expect(engine.songLooping(song));
    const low = engine.playSong(song, .{ .bus = .music }, 0.0).?;
    _ = run(engine, 0.5);
    const quiet = run(engine, 2);
    engine.stop(low, 0.05);
    _ = run(engine, 0.1);

    const high = engine.playSong(song, .{ .bus = .music }, 1.0).?;
    _ = run(engine, 0.5);
    const loud = run(engine, 2);
    try testing.expect(engine.songVoices(high) > 0);
    try testing.expect(quiet.rms() > 0.01);
    try testing.expect(loud.rms() > quiet.rms());

    // Unloading the song stops its voice and frees it once that ends.
    engine.unloadSong(song);
    _ = run(engine, 0.05);
    try testing.expect(!engine.isAlive(high));
}

test "songs share one decoded sample bank" {
    const engine = try makeEngine();
    defer engine.destroy();
    try testing.expectError(error.InvalidSong, engine.loadSong(banked_tune, .none));
    try testing.expect(std.mem.indexOf(u8, engine.lastError(), "sample bank") != null);

    const bank = try engine.loadSongBank(smoke_tunebank);
    const song = try engine.loadSong(banked_tune, bank);
    const first = engine.playSong(song, .{ .bus = .music }, 1.0).?;
    const second = engine.playSong(song, .{ .bus = .music }, 1.0).?;
    try testing.expect(run(engine, 1).rms() > 0.01);

    // The bank outlives its handle while a song still uses it.
    engine.unloadSongBank(bank);
    try testing.expectError(error.NoSuchBank, engine.loadSong(banked_tune, bank));
    try testing.expect(run(engine, 0.5).rms() > 0.01);
    try testing.expect(engine.isAlive(first) and engine.isAlive(second));
    engine.unloadSong(song);
    _ = run(engine, 0.05);
    try testing.expect(!engine.isAlive(first) and !engine.isAlive(second));
}

test "the voices of a song share the rooms its load prepared" {
    var packed_song = test_song.TestSong.init(.{});
    packed_song.sine(0, 0, 57, 0.4, 0, 24000);
    test_song.putF32(packed_song.event(0), format.event_field.room_send, 1);

    const engine = try makeEngine();
    defer engine.destroy();
    const song = try engine.loadSong(packed_song.blob(), .none);
    const rooms = engine.songs[song.index()].rooms;
    try testing.expectEqual(@as(usize, 1), rooms.count);
    // As in a music crossfade: two voices of the song at once.
    for (0..2) |_| {
        const voice = engine.playSong(song, .{ .bus = .music }, 1.0).?;
        const tune = engine.voices[voice.index()].generated.?.kind.music;
        try testing.expectEqual(rooms, tune.rooms.?);
        try testing.expect(!tune.owns_rooms);
        try testing.expectEqual(@as(usize, 1), tune.buses[0].rooms.len);
    }
    try testing.expect(run(engine, 0.5).rms() > 0.01);
}

test "a decoded bank sounds like the song's own PCM" {
    const engine = try makeEngine();
    defer engine.destroy();
    const bank = try engine.loadSongBank(smoke_tunebank);
    var level: [2]f32 = undefined;
    for ([_]audio.Song{ try engine.loadSong(smoke_tune, .none), try engine.loadSong(banked_tune, bank) }, &level) |song, *rms| {
        const voice = engine.playSong(song, .{ .bus = .music }, 1.0).?;
        rms.* = run(engine, 2).rms();
        engine.stop(voice, 0);
        _ = run(engine, 0.05);
    }
    try testing.expectApproxEqRel(level[0], level[1], 0.02);
}

test "a bank that is not a tunebank is rejected with a reason" {
    const engine = try makeEngine();
    defer engine.destroy();
    try testing.expectError(error.InvalidBank, engine.loadSongBank("nope"));
    try testing.expect(std.mem.indexOf(u8, engine.lastError(), "sample bank") != null);
}

test "a song that is not a tune is rejected with a reason" {
    const engine = try makeEngine();
    defer engine.destroy();
    try testing.expectError(error.InvalidSong, engine.loadSong("nope", .none));
    try testing.expect(engine.lastError().len > 0);
}

test "voices run out cleanly and come back" {
    const engine = try Engine.create(testing.allocator, .{ .sample_rate = rate, .voices = 4 });
    defer engine.destroy();
    const sound = try dcSound(engine, 0.05);
    for (0..4) |_| _ = engine.play(sound, .{}).?;
    try testing.expect(engine.play(sound, .{}) == null);
    try testing.expectEqualStrings("all voices are in use", engine.lastError());
    _ = run(engine, 0.1);
    try testing.expect(engine.play(sound, .{}) != null);
}
