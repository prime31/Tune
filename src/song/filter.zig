//! A voice's filter, after walzer's: a two-pole state-variable low- or
//! high-pass, or a four-pole ladder low-pass, with the cutoff swept by an
//! envelope and a sine LFO. The voice calls `update` on its control grid and
//! `tick` for every frame of every channel.
const std = @import("std");
const dsp = @import("dsp.zig");

pub const Mode = enum { low, high };

pub const Settings = struct {
    mode: Mode,
    /// A ladder instead of the two-pole filter. Low-pass only.
    ladder: bool = false,
    hz: f32,
    /// Resonance in dB.
    resonance: f32 = 1,
    /// Saturation of the ladder's input.
    drive: f32 = 0,
    env: dsp.Envelope = .{},
    /// How far the envelope moves the cutoff, in octaves. A negative depth
    /// sweeps the same range the other way.
    env_octaves: f32 = 0,
    lfo_hz: f32 = 0,
    lfo_octaves: f32 = 0,
};

pub const Filter = struct {
    settings: Settings,
    lfo: dsp.Lfo = .{},
    /// Whether the cutoff moves, so the voice must call `update`.
    modulated: bool = false,
    svf: dsp.SvfCoef = .{},
    svf_state: [2][2]f32 = @splat(@splat(0)),
    ladder: dsp.LadderCoef = .{},
    ladder_state: [2]dsp.Ladder = @splat(.{}),

    /// `control` is how many frames pass between two calls of `update`.
    pub fn init(settings: Settings, control: f32, sr: f32) Filter {
        const lfo_on = settings.lfo_hz > 0 and settings.lfo_octaves != 0;
        var filter: Filter = .{
            .settings = settings,
            .lfo = dsp.Lfo.init(if (lfo_on) settings.lfo_hz * control else 0, sr),
            .modulated = settings.env_octaves != 0 or lfo_on,
        };
        filter.settings.ladder = settings.ladder and settings.mode == .low;
        filter.settings.lfo_octaves = if (lfo_on) settings.lfo_octaves else 0;
        filter.update(0, std.math.inf(f32), sr);
        return filter;
    }

    /// Moves the cutoff to where it is `t` seconds into a note whose gate
    /// closes after `gate` seconds.
    pub fn update(self: *Filter, t: f32, gate: f32, sr: f32) void {
        const s = &self.settings;
        var hz = @max(s.hz, 1);
        if (s.env_octaves != 0) {
            const env = s.env.level(t, gate);
            const shape = if (s.env_octaves < 0) 1 - env else env;
            hz *= @exp2(@abs(s.env_octaves) * shape);
        }
        if (s.lfo_octaves != 0) {
            // The LFO swings the cutoff half its depth each way.
            hz *= @exp2(s.lfo_octaves * 0.5 * self.lfo.tick());
        }
        hz = dsp.clamp(hz, 10, sr * 0.48);
        if (s.ladder) {
            self.ladder = dsp.ladderCoef(hz, s.resonance, sr);
        } else {
            self.svf = dsp.svfCoef(hz, dsp.resonanceQ(s.resonance), sr);
        }
    }

    pub fn tick(self: *Filter, channel: usize, x: f32) f32 {
        if (self.settings.ladder) {
            return dsp.ladderTick(&self.ladder_state[channel], self.ladder, x, self.settings.drive);
        }
        return switch (self.settings.mode) {
            .low => dsp.svfLow(self.svf, &self.svf_state[channel], x),
            .high => dsp.svfHigh(self.svf, &self.svf_state[channel], x),
        };
    }
};

const testing = std.testing;

// The peak of a filtered sine once the filter has settled.
fn gainAt(filter: *Filter, hz: f32) f32 {
    const sr: f32 = 48000;
    var peak: f32 = 0;
    for (0..48000) |i| {
        const x = @sin(2 * std.math.pi * hz * @as(f32, @floatFromInt(i)) / sr);
        const y = filter.tick(0, x);
        if (i > 24000) peak = @max(peak, @abs(y));
    }
    return peak;
}

test "resonance raises the peak at the cutoff" {
    var flat = Filter.init(.{ .mode = .low, .hz = 1000, .resonance = 0 }, 16, 48000);
    var resonant = Filter.init(.{ .mode = .low, .hz = 1000, .resonance = 12 }, 16, 48000);
    // 0 dB of resonance is 0 dB at the cutoff; 12 dB is four times that.
    try testing.expectApproxEqAbs(@as(f32, 1), gainAt(&flat, 1000), 0.02);
    try testing.expectApproxEqAbs(@as(f32, 3.98), gainAt(&resonant, 1000), 0.1);
    try testing.expect(!flat.modulated);
}

test "the envelope opens the cutoff and a negative depth closes it" {
    const env: dsp.Envelope = .{ .attack = 0.1, .decay = 0.1, .sustain = 1, .release = 0.1 };
    var up = Filter.init(.{ .mode = .low, .hz = 500, .env = env, .env_octaves = 2 }, 16, 48000);
    var down = Filter.init(.{ .mode = .low, .hz = 500, .env = env, .env_octaves = -2 }, 16, 48000);
    try testing.expect(up.modulated and down.modulated);
    // At the top of the attack the first sits two octaves up, the second at its base.
    up.update(0.1, 1, 48000);
    down.update(0.1, 1, 48000);
    try testing.expect(gainAt(&up, 2000) > 0.6);
    try testing.expect(gainAt(&down, 2000) < 0.1);
}

test "the cutoff LFO swings half its depth each way" {
    // One LFO cycle takes 4 updates: 0, +1, 0, -1.
    var filter = Filter.init(.{ .mode = .low, .hz = 1000, .lfo_hz = 750, .lfo_octaves = 2 }, 16, 48000);
    try testing.expect(filter.modulated);
    // init made the first update; the next is the top of the swing: 2 kHz.
    filter.update(0, 1, 48000);
    const top = dsp.svfCoef(2000, dsp.resonanceQ(1), 48000);
    try testing.expectApproxEqAbs(top.a1, filter.svf.a1, 1e-4);
    filter.update(0, 1, 48000);
    filter.update(0, 1, 48000);
    const bottom = dsp.svfCoef(500, dsp.resonanceQ(1), 48000);
    try testing.expectApproxEqAbs(bottom.a1, filter.svf.a1, 1e-4);
}

test "only a low-pass can be a ladder" {
    const high = Filter.init(.{ .mode = .high, .ladder = true, .hz = 200 }, 16, 48000);
    try testing.expect(!high.settings.ladder);
}
