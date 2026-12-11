//! What a voice plays before its envelope, filters and effects: a stack of
//! oscillators, a noise generator or a sample. Each returns one raw frame
//! per call at walzer's level for its wave.
const std = @import("std");
const dsp = @import("dsp.zig");
const format = @import("format.zig");

pub const Frame = [2]f32;

/// The sample tables a source reads: the song's asset records and the two
/// places their PCM can live.
pub const Samples = struct {
    assets: []const u8,
    pcm: []const u8,
    bank_pcm: []const u8,
};

pub const MAX_UNISON = 8;

const Wave = enum { sine, triangle, sawtooth, square, pulse };

/// Up to eight detuned oscillators of one wave, spread across the stereo
/// field, with an optional share of pink noise.
pub const Oscillators = struct {
    wave: Wave = .sine,
    /// Turns per frame at the note's own pitch.
    step: f32 = 0,
    count: u8 = 1,
    stereo: bool = false,
    gain: f32 = 1,
    ratios: [MAX_UNISON]f32 = @splat(1),
    pans: [MAX_UNISON]Frame = @splat(.{ 1, 1 }),
    phases: [MAX_UNISON]f32 = @splat(0),
    /// Walzer's `pw`, and the LFO that sweeps it.
    width: f32 = 0.5,
    width_depth: f32 = 0,
    width_lfo: dsp.Lfo = .{},
    noise: f32 = 0,
    pink: [3]f32 = @splat(0),

    fn init(event: format.Event, sr: f32, rng: *u32) Oscillators {
        var osc: Oscillators = .{
            .wave = switch (event.kind) {
                1 => .triangle,
                2, format.KIND_SUPERSAW => .sawtooth,
                3 => .square,
                format.KIND_PULSE => .pulse,
                else => .sine,
            },
            .step = noteHz(event.note) / sr,
            .count = @min(@max(1, event.unison), MAX_UNISON),
            .width = event.pulse_width,
            .width_depth = event.pulse_sweep,
            .width_lfo = dsp.Lfo.init(event.pulse_rate, sr),
            .noise = event.noise,
        };
        const n = osc.count;
        osc.stereo = n > 1 and event.spread > 0;
        osc.gain = 1 / @sqrt(@as(f32, @floatFromInt(n)));
        for (0..n) |u| {
            // Positions run from -1 to 1; the outer oscillators sit `detune`
            // semitones out and `spread` of the way to the sides.
            const position: f32 = if (n == 1)
                0
            else
                2 * @as(f32, @floatFromInt(u)) / @as(f32, @floatFromInt(n - 1)) - 1;
            osc.ratios[u] = @exp2(position * event.detune / 12);
            const angle = (position * event.spread + 1) * std.math.pi * 0.25;
            osc.pans[u] = .{ @cos(angle), @sin(angle) };
            // Oscillators start at phase 0; only the stack of a supersaw
            // starts at random phases.
            if (event.kind == format.KIND_SUPERSAW and n > 1) osc.phases[u] = dsp.unipolar(rng);
        }
        return osc;
    }

    fn tick(self: *Oscillators, pitch: f32, rng: *u32) Frame {
        const base = self.step * pitch;
        const width = if (self.wave != .pulse)
            0.5
        else if (self.width_depth > 0)
            dsp.duty(self.width + self.width_depth * 0.5 * self.width_lfo.tick())
        else
            dsp.duty(self.width);
        var left: f32 = 0;
        var right: f32 = 0;
        for (0..self.count) |u| {
            const step = base * self.ratios[u];
            const phase = self.phases[u];
            const v = switch (self.wave) {
                .sine => dsp.sine(phase),
                .triangle => dsp.triangle(phase),
                .sawtooth => dsp.saw(phase, step),
                .square => dsp.pulse(phase, step, 0.5),
                .pulse => dsp.pulsePeak(phase, step, width),
            };
            const next = phase + step;
            self.phases[u] = next - @floor(next);
            left += v * self.pans[u][0];
            right += v * self.pans[u][1];
        }
        var out: Frame = if (self.stereo)
            .{ left * self.gain, right * self.gain }
        else
            // A stack that is not spread sums to the center at equal power.
            @splat((left + right) * std.math.sqrt1_2 * self.gain);
        if (self.noise > 0) {
            const noise = dsp.pinkNoise(rng, &self.pink) * self.noise;
            out = .{ out[0] * (1 - self.noise) + noise, out[1] * (1 - self.noise) + noise };
        }
        return out;
    }
};

pub const Noise = struct {
    color: enum { white, pink },
    pink: [3]f32 = @splat(0),

    fn tick(self: *Noise, rng: *u32) Frame {
        return @splat(switch (self.color) {
            .white => dsp.noise(rng),
            .pink => dsp.pinkNoise(rng, &self.pink),
        });
    }
};

/// Plays a region of a sample at any rate, forward or backward, with an
/// optional loop inside the region.
pub const Player = struct {
    asset: format.Asset,
    /// The region, in frames of the recording.
    start: f64,
    end: f64,
    /// Frames played since the start of the region.
    pos: f64 = 0,
    /// Recorded frames per output frame at the note's own pitch.
    rate: f64,
    reverse: bool,
    /// The loop in frames of the recording; none when the end is not after
    /// the start.
    loop_start: f64 = 0,
    loop_end: f64 = 0,
    /// Frames over which a sample that reaches its end fades out.
    fade_frames: f64,

    fn init(event: format.Event, samples: Samples, sr: f32) Player {
        const asset = format.assetAt(samples.assets, event.sample_index);
        var rate = @as(f64, @floatFromInt(asset.sample_rate)) / sr;
        if (event.note >= 0) rate *= @exp2((event.note - event.root) / 12);
        const frames: f64 = @floatFromInt(asset.frames);
        const start = @floor(event.begin * frames);
        var player: Player = .{
            .asset = asset,
            .start = start,
            .end = @max(@floor(event.end * frames), start),
            .rate = rate * @abs(event.speed),
            // A negative speed plays the region backward from its end.
            .reverse = event.speed < 0,
            .fade_frames = @max(event.release * sr, 1),
        };
        // Loop points address the recording; reversed playback does not loop.
        if (!player.reverse) {
            const recorded: f64 = @floatFromInt(asset.sample_rate);
            player.loop_start = event.loop_start * recorded;
            player.loop_end = event.loop_end * recorded;
        }
        return player;
    }

    fn looping(self: *const Player) bool {
        return self.loop_end > self.loop_start;
    }

    // Null when the region has played out.
    fn tick(self: *Player, pitch: f32, samples: Samples) ?Frame {
        const a = self.asset;
        const pcm = if ((a.flags & format.ASSET_IN_BANK) != 0) samples.bank_pcm else samples.pcm;
        const length = self.end - self.start;
        if (length < 2) return null;
        // A loop wraps before the end of the region is checked.
        if (self.looping()) {
            const loop_end = @min(self.loop_end, self.start + length - 1);
            const at = self.start + self.pos;
            if (at >= loop_end and loop_end > self.loop_start) {
                self.pos = self.loop_start +
                    @mod(at - self.loop_start, loop_end - self.loop_start) - self.start;
            }
        }
        if (self.pos >= length - 1) return null;
        const at: f64 = if (self.reverse) self.end - 1 - self.pos else self.start + self.pos;
        const last = a.frames - 1;
        const index: usize = @min(@as(usize, @intFromFloat(@max(at, 0))), last);
        const frac: f32 = @floatCast(at - @as(f64, @floatFromInt(index)));
        // Four neighbors for Hermite interpolation, which keeps the highs of
        // a sample played at another rate.
        const taps = [4]usize{ index -| 1, index, @min(index + 1, last), @min(index + 2, last) };
        const stride: usize = @as(usize, a.channels) * 2;
        const base: usize = a.pcm_offset;
        if (base + taps[3] * stride + stride > pcm.len) return null;

        const rate = self.rate * pitch;
        self.pos += rate;
        // A sample that reaches its end fades out over the release time.
        const edge: f32 = if (self.looping())
            1
        else
            @floatCast(@min((length - 1 - self.pos) / (@max(rate, 1e-9) * self.fade_frames), 1));

        var out: Frame = undefined;
        for (0..a.channels) |channel| {
            const offset = base + channel * 2;
            out[channel] = edge * dsp.hermite(
                format.readSample(pcm, offset + taps[0] * stride),
                format.readSample(pcm, offset + taps[1] * stride),
                format.readSample(pcm, offset + taps[2] * stride),
                format.readSample(pcm, offset + taps[3] * stride),
                frac,
            );
        }
        if (a.channels == 1) out[1] = out[0];
        return out;
    }
};

pub const Source = union(enum) {
    oscillators: Oscillators,
    noise: Noise,
    sample: Player,

    /// The source of an event. `rng` is the voice's random stream.
    pub fn init(event: format.Event, samples: Samples, sr: f32, rng: *u32) Source {
        return switch (event.kind) {
            format.KIND_SAMPLE => .{ .sample = Player.init(event, samples, sr) },
            format.KIND_PINK => .{ .noise = .{ .color = .pink } },
            format.KIND_WHITE => .{ .noise = .{ .color = .white } },
            else => .{ .oscillators = Oscillators.init(event, sr, rng) },
        };
    }

    /// Walzer's level for each wave: band-limited sawtooth, square and
    /// pulse carry a 1.179 Gibbs overshoot and sit that much lower, pink
    /// noise is 6.6 dB below white, and a sample plays as recorded.
    pub fn level(kind: u8) f32 {
        const gibbs = 1.17898;
        return switch (kind) {
            format.KIND_SAMPLE => 1,
            2, 3, format.KIND_PULSE => 0.3 / gibbs,
            format.KIND_PINK => 0.3 * 0.468,
            else => 0.3,
        };
    }

    /// Whether the two channels of a frame differ.
    pub fn stereo(self: *const Source) bool {
        return switch (self.*) {
            .oscillators => |*osc| osc.stereo,
            .noise => false,
            .sample => |*player| player.asset.channels == 2,
        };
    }

    /// The next frame with the pitch scaled by `pitch`, or null when the
    /// source has ended.
    pub fn tick(self: *Source, pitch: f32, samples: Samples, rng: *u32) ?Frame {
        return switch (self.*) {
            .oscillators => |*osc| osc.tick(pitch, rng),
            .noise => |*noise| noise.tick(rng),
            .sample => |*player| player.tick(pitch, samples),
        };
    }
};

/// The frequency of a MIDI note; a source without a note plays MIDI 48.
pub fn noteHz(note: f32) f32 {
    return 440 * @exp2(((if (note >= 0) note else 48) - 69) / 12);
}

const testing = std.testing;
const test_song = @import("test_song.zig");

fn oscillatorEvent(kind: u8) format.Event {
    var song = test_song.TestSong.init(.{});
    song.sine(0, 0, 69, 1, 0, 48000);
    song.event(0)[format.event_field.kind] = kind;
    return format.eventAt(song.event(0), 0);
}

const no_samples: Samples = .{ .assets = &.{}, .pcm = &.{}, .bank_pcm = &.{} };

test "a pulse narrows as pw rises and is silent at 1" {
    var rng: u32 = 1;
    var widths: [3]f32 = undefined;
    for ([_]f32{ 0, 0.5, 1 }, &widths) |pw, *high| {
        var event = oscillatorEvent(format.KIND_PULSE);
        event.pulse_width = pw;
        var source = Source.init(event, no_samples, 48000, &rng);
        var count: f32 = 0;
        var peak: f32 = 0;
        for (0..4800) |_| {
            const x = source.tick(1, no_samples, &rng).?[0];
            if (x > 0) count += 1;
            peak = @max(peak, @abs(x));
        }
        high.* = count / 4800;
        if (pw == 1) try testing.expect(peak < 1e-3);
    }
    // pw 0 is a square: high half the time; pw 0.5 a quarter of the time.
    try testing.expectApproxEqAbs(@as(f32, 0.5), widths[0], 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.25), widths[1], 0.02);
}

test "pwsweep moves the pulse width with its LFO" {
    var rng: u32 = 1;
    var event = oscillatorEvent(format.KIND_PULSE);
    event.pulse_width = 0.5;
    event.pulse_sweep = 0.4;
    event.pulse_rate = 2;
    var source = Source.init(event, no_samples, 48000, &rng);
    // The share of each 20 ms that is high follows the LFO.
    var least: f32 = 1;
    var most: f32 = 0;
    for (0..25) |_| {
        var count: f32 = 0;
        for (0..960) |_| {
            if (source.tick(1, no_samples, &rng).?[0] > 0) count += 1;
        }
        least = @min(least, count / 960);
        most = @max(most, count / 960);
    }
    // duty = (1 - pw) / 2 with pw from 0.3 to 0.7.
    try testing.expectApproxEqAbs(@as(f32, 0.15), least, 0.03);
    try testing.expectApproxEqAbs(@as(f32, 0.35), most, 0.03);
}

test "white noise is louder than pink and neither repeats" {
    var rng: u32 = 7;
    var sums: [2]f64 = .{ 0, 0 };
    for ([_]u8{ format.KIND_WHITE, format.KIND_PINK }, &sums) |kind, *sum| {
        var source = Source.init(oscillatorEvent(kind), no_samples, 48000, &rng);
        var previous: f32 = 0;
        var repeats: usize = 0;
        for (0..48000) |_| {
            const x = source.tick(1, no_samples, &rng).?[0];
            if (x == previous) repeats += 1;
            previous = x;
            sum.* += @as(f64, x) * x * Source.level(kind) * Source.level(kind);
        }
        try testing.expect(repeats < 10);
    }
    const white = @sqrt(sums[0] / 48000);
    const pink = @sqrt(sums[1] / 48000);
    // White noise at 0.3 has an RMS of 0.3 / sqrt(3).
    try testing.expectApproxEqAbs(@as(f64, 0.173), white, 0.01);
    try testing.expect(pink < white * 0.6 and pink > white * 0.1);
}

test "the noise control replaces part of an oscillator with noise" {
    var rng: u32 = 3;
    var event = oscillatorEvent(0);
    event.noise = 1;
    var source = Source.init(event, no_samples, 48000, &rng);
    // All noise: nothing of the 440 Hz sine is left, so the signal does not
    // follow it.
    var dot: f64 = 0;
    var power: f64 = 0;
    for (0..48000) |i| {
        const x = source.tick(1, no_samples, &rng).?[0];
        dot += x * @sin(2 * std.math.pi * 440 * @as(f64, @floatFromInt(i)) / 48000);
        power += @as(f64, x) * x;
    }
    try testing.expect(power > 1);
    try testing.expect(@abs(dot) / 24000 < 0.02);

    event.noise = 0;
    source = Source.init(event, no_samples, 48000, &rng);
    dot = 0;
    for (0..48000) |i| {
        const x = source.tick(1, no_samples, &rng).?[0];
        dot += x * @sin(2 * std.math.pi * 440 * @as(f64, @floatFromInt(i)) / 48000);
    }
    try testing.expectApproxEqAbs(@as(f64, 1), dot / 24000, 0.01);
}

test "the outer oscillators of a stack sit detune semitones out and spread wide" {
    var rng: u32 = 1;
    var event = oscillatorEvent(format.KIND_SUPERSAW);
    event.unison = 3;
    event.detune = 12;
    event.spread = 1;
    const source = Source.init(event, no_samples, 48000, &rng);
    const osc = source.oscillators;
    try testing.expectApproxEqAbs(@as(f32, 0.5), osc.ratios[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), osc.ratios[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 2), osc.ratios[2], 1e-5);
    // Full spread puts the outer oscillators hard left and hard right.
    try testing.expectApproxEqAbs(@as(f32, 1), osc.pans[0][0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), osc.pans[2][1], 1e-5);
    try testing.expect(source.stereo());
    // A supersaw stack starts at seeded phases, not all at 0.
    try testing.expect(osc.phases[0] != osc.phases[1]);
}
