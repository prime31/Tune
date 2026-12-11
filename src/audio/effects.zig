//! Insert effects for voices, buses and the master bus. Every effect works on
//! interleaved stereo. `create` allocates all the memory an effect will ever
//! use, so `process` and `setParams` are safe on the audio thread.

const std = @import("std");

pub const Kind = enum(u8) { lowpass, highpass, delay, reverb, phaser, tremolo };

/// The longest delay a delay effect can be set to without reallocating.
pub const max_delay_seconds: f32 = 2.0;

pub const Params = union(Kind) {
    lowpass: struct { cutoff: f32 = 1000 },
    highpass: struct { cutoff: f32 = 100 },
    delay: struct { time: f32 = 0.3, feedback: f32 = 0.3, wet: f32 = 0.3 },
    reverb: struct { time: f32 = 1.0, damping: f32 = 0.4, wet: f32 = 0.3 },
    phaser: struct { rate: f32 = 0.5, depth: f32 = 0.8, feedback: f32 = 0.3 },
    tremolo: struct { rate: f32 = 4.0, depth: f32 = 0.5 },

    /// Builds params from up to three numbers in field order, as the C and
    /// Goose APIs pass them. Missing or invalid numbers become defaults.
    pub fn fromFloats(kind: Kind, a: f32, b: f32, c: f32) Params {
        const p: Params = switch (kind) {
            .lowpass => .{ .lowpass = .{ .cutoff = a } },
            .highpass => .{ .highpass = .{ .cutoff = a } },
            .delay => .{ .delay = .{ .time = a, .feedback = b, .wet = c } },
            .reverb => .{ .reverb = .{ .time = a, .damping = b, .wet = c } },
            .phaser => .{ .phaser = .{ .rate = a, .depth = b, .feedback = c } },
            .tremolo => .{ .tremolo = .{ .rate = a, .depth = b } },
        };
        return p.sanitized();
    }

    /// Clamps every field into its stable range; a NaN or infinity takes
    /// the field's default.
    pub fn sanitized(self: Params) Params {
        return switch (self) {
            .lowpass => |p| .{ .lowpass = .{ .cutoff = pick(p.cutoff, 1000, 10, 24000) } },
            .highpass => |p| .{ .highpass = .{ .cutoff = pick(p.cutoff, 100, 0, 24000) } },
            .delay => |p| .{ .delay = .{
                .time = pick(p.time, 0.3, 0.001, max_delay_seconds),
                .feedback = pick(p.feedback, 0.3, 0, 0.95),
                .wet = pick(p.wet, 0.3, 0, 1),
            } },
            .reverb => |p| .{ .reverb = .{
                .time = pick(p.time, 1.0, 0.05, 30),
                .damping = pick(p.damping, 0.4, 0, 1),
                .wet = pick(p.wet, 0.3, 0, 1),
            } },
            .phaser => |p| .{ .phaser = .{
                .rate = pick(p.rate, 0.5, 0, 20),
                .depth = pick(p.depth, 0.8, 0, 0.95),
                .feedback = pick(p.feedback, 0.3, -0.95, 0.95),
            } },
            .tremolo => |p| .{ .tremolo = .{
                .rate = pick(p.rate, 4.0, 0, 50),
                .depth = pick(p.depth, 0.5, 0, 1),
            } },
        };
    }
};

fn pick(x: f32, default: f32, lo: f32, hi: f32) f32 {
    if (!std.math.isFinite(x)) return default;
    return std.math.clamp(x, lo, hi);
}

const two_pi: f32 = 2.0 * std.math.pi;

const OnePole = struct {
    a: f32 = 0,
    x: [2]f32 = @splat(0),
    y: [2]f32 = @splat(0),
};

const Delay = struct {
    frames: usize = 1,
    write: usize = 0,
};

/// A feedback comb with a damping low-pass in its loop.
const Comb = struct {
    buf: []f32,
    pos: usize = 0,
    feedback: f32 = 0,
    filter: f32 = 0,

    fn tick(c: *Comb, input: f32, damp: f32) f32 {
        const out = c.buf[c.pos];
        c.filter = out * (1 - damp) + c.filter * damp;
        c.buf[c.pos] = input + c.filter * c.feedback;
        c.pos += 1;
        if (c.pos == c.buf.len) c.pos = 0;
        return out;
    }
};

const Allpass = struct {
    buf: []f32,
    pos: usize = 0,

    fn tick(a: *Allpass, input: f32) f32 {
        const delayed = a.buf[a.pos];
        a.buf[a.pos] = input + delayed * 0.5;
        a.pos += 1;
        if (a.pos == a.buf.len) a.pos = 0;
        return delayed - input;
    }
};

const comb_ms = [4]f32{ 29.7, 37.1, 41.1, 43.7 };
const allpass_ms = [2]f32{ 5.0, 1.7 };
/// Freeverb's stereo spread: the right channel's lines are 23 samples
/// (at 44.1 kHz) longer, which decorrelates the two tails.
const stereo_spread_s: f32 = 23.0 / 44100.0;

/// A Schroeder reverb per channel: four parallel combs into two allpasses.
const Reverb = struct {
    combs: [2][4]Comb,
    allpasses: [2][2]Allpass,

    fn lineFrames(ms: f32, ch: usize, sr: f32) usize {
        const spread: f32 = if (ch == 1) stereo_spread_s else 0;
        return @max(1, @as(usize, @intFromFloat(@ceil((ms * 0.001 + spread) * sr))));
    }

    fn memoryFrames(sr: f32) usize {
        var n: usize = 0;
        for (0..2) |ch| {
            for (comb_ms) |ms| n += lineFrames(ms, ch, sr);
            for (allpass_ms) |ms| n += lineFrames(ms, ch, sr);
        }
        return n;
    }

    fn init(memory: []f32, sr: f32) Reverb {
        var r: Reverb = undefined;
        var at: usize = 0;
        for (0..2) |ch| {
            for (comb_ms, 0..) |ms, i| {
                const n = lineFrames(ms, ch, sr);
                r.combs[ch][i] = .{ .buf = memory[at..][0..n] };
                at += n;
            }
            for (allpass_ms, 0..) |ms, i| {
                const n = lineFrames(ms, ch, sr);
                r.allpasses[ch][i] = .{ .buf = memory[at..][0..n] };
                at += n;
            }
        }
        return r;
    }
};

const Phaser = struct {
    xn1: [4][2]f32 = @splat(@splat(0)),
    yn1: [4][2]f32 = @splat(@splat(0)),
    prev: [2]f32 = @splat(0),
    lfo: f32 = 0,
};

const Lfo = struct { phase: f32 = 0 };

const State = union(Kind) {
    lowpass: OnePole,
    highpass: OnePole,
    delay: Delay,
    reverb: Reverb,
    phaser: Phaser,
    tremolo: Lfo,
};

pub const Effect = struct {
    params: Params,
    sample_rate: f32,
    state: State,
    /// Delay lines for delay and reverb; empty for the others.
    memory: []f32,

    pub fn create(allocator: std.mem.Allocator, params: Params, sample_rate: u32) !*Effect {
        const sr: f32 = @floatFromInt(sample_rate);
        const p = params.sanitized();
        const frames: usize = switch (p) {
            .delay => @as(usize, @intFromFloat(@ceil(max_delay_seconds * sr))) + 1,
            .reverb => Reverb.memoryFrames(sr),
            else => 0,
        };
        // A delay is stereo-interleaved; a reverb's lines are mono each.
        const samples = if (p == .delay) frames * 2 else frames;
        const memory = try allocator.alloc(f32, samples);
        errdefer allocator.free(memory);
        @memset(memory, 0);

        const self = try allocator.create(Effect);
        self.* = .{
            .params = p,
            .sample_rate = sr,
            .memory = memory,
            .state = switch (p) {
                .lowpass => .{ .lowpass = .{} },
                .highpass => .{ .highpass = .{} },
                .delay => .{ .delay = .{} },
                .reverb => .{ .reverb = Reverb.init(memory, sr) },
                .phaser => .{ .phaser = .{} },
                .tremolo => .{ .tremolo = .{} },
            },
        };
        self.updateCoefficients();
        return self;
    }

    pub fn destroy(self: *Effect, allocator: std.mem.Allocator) void {
        allocator.free(self.memory);
        allocator.destroy(self);
    }

    pub fn kind(self: *const Effect) Kind {
        return self.params;
    }

    /// Changes the parameters in place. The kind cannot change; returns
    /// false if it differs.
    pub fn setParams(self: *Effect, params: Params) bool {
        if (@as(Kind, params) != self.kind()) return false;
        self.params = params.sanitized();
        self.updateCoefficients();
        return true;
    }

    fn updateCoefficients(self: *Effect) void {
        const sr = self.sample_rate;
        const nyquist_safe = sr * 0.49;
        switch (self.params) {
            .lowpass => |p| self.state.lowpass.a = 1 - @exp(-two_pi * @min(p.cutoff, nyquist_safe) / sr),
            .highpass => |p| self.state.highpass.a = @exp(-two_pi * @min(p.cutoff, nyquist_safe) / sr),
            .delay => |p| {
                const capacity = self.memory.len / 2;
                const frames: usize = @intFromFloat(@round(p.time * sr));
                self.state.delay.frames = std.math.clamp(frames, 1, capacity - 1);
            },
            .reverb => |p| {
                for (&self.state.reverb.combs) |*channel| {
                    for (channel) |*c| {
                        const seconds = @as(f32, @floatFromInt(c.buf.len)) / sr;
                        // Each pass round the loop loses 60 dB over `time`.
                        c.feedback = std.math.pow(f32, 10, -3 * seconds / p.time);
                    }
                }
            },
            .phaser, .tremolo => {},
        }
    }

    /// Processes interleaved stereo in place.
    pub fn process(self: *Effect, buf: []f32) void {
        const frames = buf.len / 2;
        const sr = self.sample_rate;
        switch (self.params) {
            .lowpass => {
                const s = &self.state.lowpass;
                for (0..frames) |i| {
                    for (0..2) |c| {
                        s.y[c] += s.a * (buf[i * 2 + c] - s.y[c]);
                        buf[i * 2 + c] = s.y[c];
                    }
                }
            },
            .highpass => {
                const s = &self.state.highpass;
                for (0..frames) |i| {
                    for (0..2) |c| {
                        const x = buf[i * 2 + c];
                        const y = s.a * (s.y[c] + x - s.x[c]);
                        s.x[c] = x;
                        s.y[c] = y;
                        buf[i * 2 + c] = y;
                    }
                }
            },
            .delay => |p| {
                const s = &self.state.delay;
                const capacity = self.memory.len / 2;
                for (0..frames) |i| {
                    const read = (s.write + capacity - s.frames) % capacity;
                    for (0..2) |c| {
                        const x = buf[i * 2 + c];
                        const delayed = self.memory[read * 2 + c];
                        self.memory[s.write * 2 + c] = x + delayed * p.feedback;
                        buf[i * 2 + c] = x * (1 - p.wet) + delayed * p.wet;
                    }
                    s.write += 1;
                    if (s.write == capacity) s.write = 0;
                }
            },
            .reverb => |p| {
                const s = &self.state.reverb;
                for (0..frames) |i| {
                    for (0..2) |c| {
                        const x = buf[i * 2 + c];
                        var sum: f32 = 0;
                        for (&s.combs[c]) |*comb| sum += comb.tick(x, p.damping);
                        var out = sum * 0.25;
                        for (&s.allpasses[c]) |*ap| out = ap.tick(out);
                        buf[i * 2 + c] = x * (1 - p.wet) + out * p.wet;
                    }
                }
            },
            .phaser => |p| {
                const s = &self.state.phaser;
                const step = two_pi * p.rate / sr;
                for (0..frames) |i| {
                    s.lfo += step;
                    if (s.lfo >= two_pi) s.lfo -= two_pi;
                    const a = p.depth * @sin(s.lfo);
                    for (0..2) |c| {
                        var x = buf[i * 2 + c] + p.feedback * s.prev[c];
                        for (0..4) |k| {
                            const y = a * x + s.xn1[k][c] - a * s.yn1[k][c];
                            s.xn1[k][c] = x;
                            s.yn1[k][c] = y;
                            x = y;
                        }
                        s.prev[c] = x;
                        buf[i * 2 + c] = x;
                    }
                }
            },
            .tremolo => |p| {
                const s = &self.state.tremolo;
                const step = two_pi * p.rate / sr;
                for (0..frames) |i| {
                    const g = 1 - p.depth * (0.5 + 0.5 * @sin(s.phase));
                    s.phase += step;
                    if (s.phase >= two_pi) s.phase -= two_pi;
                    buf[i * 2] *= g;
                    buf[i * 2 + 1] *= g;
                }
            },
        }
    }
};

/// The effect slots of one voice or bus, run in slot order. A slot holds a
/// borrowed effect; the engine owns and frees it.
pub const max_chain = 4;

pub const Chain = struct {
    slots: [max_chain]?*Effect = @splat(null),

    pub fn process(self: *Chain, buf: []f32) void {
        for (self.slots) |slot| if (slot) |e| e.process(buf);
    }
};

const testing = std.testing;

fn makeEffect(params: Params) !*Effect {
    return Effect.create(testing.allocator, params, 48000);
}

test "lowpass smooths alternating samples" {
    const e = try makeEffect(.{ .lowpass = .{ .cutoff = 100 } });
    defer e.destroy(testing.allocator);
    var buf = [_]f32{ 1, -1 };
    e.process(&buf);
    try testing.expect(@abs(buf[0]) < 1 and @abs(buf[1]) < 1);
}

test "highpass removes a constant offset" {
    const e = try makeEffect(.{ .highpass = .{ .cutoff = 200 } });
    defer e.destroy(testing.allocator);
    var buf: [4800 * 2]f32 = @splat(0.5);
    e.process(&buf);
    try testing.expect(@abs(buf[buf.len - 1]) < 0.01);
}

test "delay repeats the input after its time" {
    const e = try makeEffect(.{ .delay = .{ .time = 0.01, .feedback = 0, .wet = 1 } });
    defer e.destroy(testing.allocator);
    var buf: [960 * 2]f32 = @splat(0);
    buf[0] = 1;
    buf[1] = 0.5;
    e.process(&buf);
    try testing.expectEqual(@as(f32, 0), buf[0]);
    try testing.expectEqual(@as(f32, 1), buf[480 * 2]);
    try testing.expectEqual(@as(f32, 0.5), buf[480 * 2 + 1]);
}

test "delay time changes without reallocating and clamps to its buffer" {
    const e = try makeEffect(.{ .delay = .{} });
    defer e.destroy(testing.allocator);
    try testing.expect(e.setParams(.{ .delay = .{ .time = 1.5 } }));
    try testing.expectEqual(@as(usize, 72000), e.state.delay.frames);
    try testing.expect(e.setParams(.{ .delay = .{ .time = 99 } }));
    try testing.expect(e.state.delay.frames < e.memory.len / 2);
    try testing.expect(!e.setParams(.{ .lowpass = .{} }));
}

test "reverb passes the dry signal before its tail develops, then rings" {
    const e = try makeEffect(.{ .reverb = .{ .time = 0.5, .wet = 0.5 } });
    defer e.destroy(testing.allocator);
    var buf: [4800 * 2]f32 = @splat(0);
    buf[0] = 1;
    buf[1] = 0.5;
    e.process(&buf);
    try testing.expectApproxEqAbs(@as(f32, 0.5), buf[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.25), buf[1], 0.001);
    var tail: f32 = 0;
    for (buf[2000..]) |s| tail = @max(tail, @abs(s));
    try testing.expect(tail > 0.001);
    // With identical lines the left tail would be exactly twice the right;
    // the spread lines make the reverb stereo.
    var differs = false;
    for (1000..4800) |i| {
        if (@abs(buf[i * 2] - 2 * buf[i * 2 + 1]) > 1e-4) differs = true;
    }
    try testing.expect(differs);
}

test "phaser stays bounded under sustained input" {
    const e = try makeEffect(.{ .phaser = .{ .rate = 1, .depth = 0.8, .feedback = 0.5 } });
    defer e.destroy(testing.allocator);
    var buf: [2]f32 = undefined;
    for (0..48000) |_| {
        buf = .{ 1, -1 };
        e.process(&buf);
        try testing.expect(std.math.isFinite(buf[0]) and @abs(buf[0]) < 10);
    }
}

test "tremolo modulates amplitude at zero phase" {
    const e = try makeEffect(.{ .tremolo = .{ .rate = 0, .depth = 0.5 } });
    defer e.destroy(testing.allocator);
    var buf = [_]f32{ 1, 1 };
    e.process(&buf);
    try testing.expectApproxEqAbs(@as(f32, 0.75), buf[0], 0.0001);
}

test "params from floats clamp and replace invalid values" {
    const p = Params.fromFloats(.delay, std.math.nan(f32), 5, -1);
    try testing.expectEqual(@as(f32, 0.3), p.delay.time);
    try testing.expectEqual(@as(f32, 0.95), p.delay.feedback);
    try testing.expectEqual(@as(f32, 0), p.delay.wet);
}
