//! Signal building blocks of the song core: envelopes, oscillators, filters,
//! shapers and noise. Pure functions and small state structs; nothing here
//! knows about voices, buses or the file format.
const std = @import("std");

// Walzer's exponential envelope segment: 1 - e^(-5x), normalized to 1.
pub fn bend(x: f32) f32 {
    const scale: f32 = 1.0 / (1.0 - @exp(-5.0));
    return (1.0 - @exp(-5.0 * x)) * scale;
}

// The level while the gate is open.
fn held(t: f32, attack: f32, decay: f32, sustain: f32, curved: bool) f32 {
    if (t < attack) {
        const x = t / @max(attack, 0.0001);
        return if (curved) bend(x) else x;
    }
    if (t < attack + decay) {
        const x = (t - attack) / @max(decay, 0.0001);
        const k = if (curved) bend(x) else x;
        return 1 + (sustain - 1) * k;
    }
    return sustain;
}

/// Walzer's envelope with optionally bent segments. The release starts from
/// the level reached when the gate ends, so a note released during its
/// attack or decay does not jump.
pub fn adsrCurved(
    t: f32,
    gate: f32,
    attack: f32,
    decay: f32,
    sustain: f32,
    release: f32,
    curved: bool,
) f32 {
    if (t < gate) return held(t, attack, decay, sustain, curved);
    const x = (t - gate) / @max(release, 0.0001);
    if (x >= 1) return 0;
    const k = if (curved) bend(x) else x;
    return held(gate, attack, decay, sustain, curved) * (1 - k);
}

pub fn adsr(t: f32, gate: f32, attack: f32, decay: f32, sustain: f32, release: f32) f32 {
    return adsrCurved(t, gate, attack, decay, sustain, release, false);
}

/// One envelope's settings. Times in seconds; `gate` may be infinite for a
/// note that is never released.
pub const Envelope = struct {
    attack: f32 = 0,
    decay: f32 = 0,
    sustain: f32 = 1,
    release: f32 = 0,
    curved: bool = false,

    pub fn level(self: Envelope, t: f32, gate: f32) f32 {
        return adsrCurved(t, gate, self.attack, self.decay, self.sustain, self.release, self.curved);
    }
};

/// A sine low-frequency oscillator, as walzer's default LFO shape.
pub const Lfo = struct {
    phase: f32 = 0,
    step: f32 = 0,

    pub fn init(hz: f32, sr: f32) Lfo {
        return .{ .step = hz / sr };
    }

    /// The value in -1..1, then one step on.
    pub fn tick(self: *Lfo) f32 {
        const value = @sin(2 * std.math.pi * self.phase);
        self.phase += self.step;
        self.phase -= @floor(self.phase);
        return value;
    }
};

pub fn sine(phase: f32) f32 {
    return @sin(phase * 2 * std.math.pi);
}

/// A triangle that starts at 0 and rises, like a sine.
pub fn triangle(phase: f32) f32 {
    const q = phase - 0.25;
    return 1 - 4 * @abs(q - @round(q));
}

/// A rising sawtooth from -1 to 1, band-limited.
pub fn saw(phase: f32, step: f32) f32 {
    return 2 * phase - 1 - polyBlep(phase, step);
}

/// High for the first `width` of the cycle and low for the rest, without DC
/// and band-limited. A width of 0.5 is a square; a width of 0 is silent.
pub fn pulse(phase: f32, step: f32, width: f32) f32 {
    const naive: f32 = if (phase < width) 1 else -1;
    const fall = phase - width;
    return naive + polyBlep(phase, step) - polyBlep(fall - @floor(fall), step) + 1 - 2 * width;
}

/// A pulse scaled to a peak of 1, as walzer's `pulse` wave is.
pub fn pulsePeak(phase: f32, step: f32, width: f32) f32 {
    return pulse(phase, step, width) / @max(2 - 2 * width, 1);
}

/// Walzer's `pw` as a duty cycle: 0 is a square, 0.5 a 25% pulse, 1 silent.
pub fn duty(pw: f32) f32 {
    return clamp((1 - pw) * 0.5, 0, 0.5);
}

pub fn polyBlep(phase: f32, step: f32) f32 {
    const dt = @max(@abs(step), 0.000001);
    if (phase < dt) {
        const x = phase / dt;
        return x + x - x * x - 1;
    }
    if (phase > 1 - dt) {
        const x = (phase - 1) / dt;
        return x * x + x + x + 1;
    }
    return 0;
}

pub fn onePole(cutoff: f32, sr: f32) f32 {
    const c = clamp(cutoff, 20, sr * 0.45);
    return 1 - @exp(-2 * std.math.pi * c / sr);
}

// Walzer's voice filters: low- and high-pass Q is 1 dB of resonance (10^(1/20)),
// and their coefficients update every 16 frames.
pub const FILTER_Q: f32 = 1.1220185;

/// Walzer's low- and high-pass `q` controls are a resonance in dB.
pub fn resonanceQ(db: f32) f32 {
    return std.math.pow(f32, 10, db / 20);
}
pub const FILTER_CONTROL: u8 = 16;

// Walzer's ladder filter: four one-pole low-passes in a loop, solved without
// a unit delay. Servus-neon asks for it on its pad and chimes.
pub const LadderCoef = struct {
    g: f32 = 0,
    beta: f32 = 0,
    k: f32 = 0,
};

pub const Ladder = struct {
    s: [4]f32 = .{ 0, 0, 0, 0 },
};

pub fn ladderCoef(hz: f32, resonance: f32, sr: f32) LadderCoef {
    const g = std.math.tan(std.math.pi * clamp(hz / sr, 1e-6, 0.49));
    return .{
        .g = g / (1 + g),
        .beta = 1 / (1 + g),
        .k = 3.95 * (1 - @exp(-@max(resonance, 0) / 8)),
    };
}

/// One frame of the ladder. `drive` above 0 saturates the input stage.
pub fn ladderTick(l: *Ladder, c: LadderCoef, x: f32, drive: f32) f32 {
    const g = c.g;
    const g2 = g * g;
    const sigma = c.beta * (g2 * g * l.s[0] + g2 * l.s[1] + g * l.s[2] + l.s[3]);
    const y4 = (g2 * g2 * x + sigma) / (1 + c.k * g2 * g2);
    var u = x - c.k * y4;
    if (drive > 0) {
        const d = 1 + drive;
        u = std.math.tanh(u * d) / @max(std.math.tanh(d), 1e-6);
    }
    for (&l.s) |*s| {
        const v = (u - s.*) * g;
        const y = v + s.*;
        s.* = y + v;
        u = y;
    }
    // Resonance thins the low end; this restores roughly the passband level.
    return u * (1 + 0.5 * c.k);
}

pub const SvfCoef = struct {
    a1: f32 = 0,
    a2: f32 = 0,
    a3: f32 = 0,
    k: f32 = 1,
};

pub fn svfCoef(hz: f32, q: f32, sr: f32) SvfCoef {
    const g = std.math.tan(std.math.pi * clamp(hz / sr, 1e-6, 0.49));
    const k = 1 / @max(q, 0.01);
    const a1 = 1 / (1 + g * (g + k));
    const a2 = g * a1;
    return .{ .a1 = a1, .a2 = a2, .a3 = g * a2, .k = k };
}

pub fn svfLow(c: SvfCoef, s: *[2]f32, x: f32) f32 {
    const v3 = x - s[1];
    const v1 = c.a1 * s[0] + c.a2 * v3;
    const v2 = s[1] + c.a2 * s[0] + c.a3 * v3;
    s[0] = 2 * v1 - s[0];
    s[1] = 2 * v2 - s[1];
    return v2;
}

pub fn hermite(a: f32, b: f32, c: f32, d: f32, t: f32) f32 {
    const c1 = 0.5 * (c - a);
    const c2 = a - 2.5 * b + 2.0 * c - 0.5 * d;
    const c3 = 0.5 * (d - a) + 1.5 * (b - c);
    return ((c3 * t + c2) * t + c1) * t + b;
}

/// Walzer's seed mixer: two words into a well-spread, non-zero seed.
pub fn hash(a: u32, b: u32) u32 {
    var h = a ^ (b *% 0x9e3779b9);
    h ^= h >> 16;
    h *%= 0x85ebca6b;
    h ^= h >> 13;
    h *%= 0xc2b2ae35;
    h ^= h >> 16;
    return @max(h, 1);
}

// xorshift32, the only random number generator. The state must not be 0.
fn nextU32(state: *u32) u32 {
    var x = state.*;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state.* = x;
    return x;
}

/// Uniform in 0..1.
pub fn unipolar(state: *u32) f32 {
    return @as(f32, @floatFromInt(nextU32(state) >> 8)) / 16777216.0;
}

/// Uniform in -1..1.
pub fn noise(state: *u32) f32 {
    return @as(f32, @floatFromInt(nextU32(state) >> 8)) / 8388608.0 - 1;
}

// Walzer's pink noise: three one-pole filters over white noise.
pub fn pinkNoise(rng: *u32, pink: *[3]f32) f32 {
    const white = noise(rng);
    pink[0] = 0.99765 * pink[0] + white * 0.099046;
    pink[1] = 0.963 * pink[1] + white * 0.2965164;
    pink[2] = 0.57 * pink[2] + white * 1.0526913;
    return (pink[0] + pink[1] + pink[2] + white * 0.1848) * 0.25;
}

// Walzer's soft shaper: unity at amount 0, more drive and harder knees as it rises.
pub fn shapeDrive(amount: f32, x: f32) f32 {
    const a = @min(amount, 0.999);
    const k = 2 * a / (1 - a);
    return (1 + k) * x / (1 + k * @abs(x));
}

pub const PhaserState = struct {
    x: [4]f32 = .{ 0, 0, 0, 0 },
    y: [4]f32 = .{ 0, 0, 0, 0 },
};

pub fn phaserCoef(hz: f32, sr: f32) f32 {
    const t = std.math.tan(std.math.pi * clamp(hz / sr, 1e-5, 0.49));
    return (1 - t) / (1 + t);
}

pub fn phaserTick(s: *PhaserState, a: f32, depth: f32, input: f32) f32 {
    var v = input;
    for (0..4) |i| {
        const y = -a * v + s.x[i] + a * s.y[i];
        s.x[i] = v;
        s.y[i] = y;
        v = y;
    }
    return (input + depth * v) / (1 + depth);
}

pub fn svfHigh(c: SvfCoef, s: *[2]f32, x: f32) f32 {
    const v3 = x - s[1];
    const v1 = c.a1 * s[0] + c.a2 * v3;
    const v2 = s[1] + c.a2 * s[0] + c.a3 * v3;
    s[0] = 2 * v1 - s[0];
    s[1] = 2 * v2 - s[1];
    return x - c.k * v1 - v2;
}

// Tube-like asymmetric saturation, the same curve as walzer's triode.
pub fn triodeShape(amount: f32, x: f32) f32 {
    const g = 1 + 4 * amount;
    const y = if (x > 0) std.math.tanh(g * x) else g * x / (1 + g * 0.5 * @abs(x));
    return y / @max(@sqrt(g), 1);
}

/// Walzer's `distorttype` curves, by index.
pub const Curve = enum(u8) {
    scurve,
    soft,
    hard,
    cubic,
    diode,
    asym,
    fold,
    sinefold,
    chebyshev,

    pub const count = std.enums.values(Curve).len;
};

// Folds x back into -1..1 like a triangle wave.
fn foldBack(x: f32) f32 {
    var y = (x + 1) * 0.25;
    y -= @floor(y);
    return if (y < 0.5) 4 * y - 1 else 3 - 4 * y;
}

/// Walzer's `distort`: an amount of 0 passes the signal through.
pub fn distort(curve: Curve, amount: f32, x: f32) f32 {
    const g = 1 + amount;
    switch (curve) {
        .scurve => {
            const k = std.math.expm1(amount);
            return x * (1 + k) / (1 + k * @abs(x));
        },
        .soft => return std.math.tanh(g * x),
        .hard => return clamp(g * x, -1, 1),
        .cubic => {
            const z = clamp(g * x, -1, 1);
            return 1.5 * z - 0.5 * z * z * z;
        },
        .diode => {
            const z = g * x;
            return if (z > 0) 1 - @exp(-z) else 0.25 * (@exp(z) - 1);
        },
        .asym => {
            const bias = 0.3 * @min(amount, 3) / 3;
            return std.math.tanh(g * x + bias) - std.math.tanh(bias);
        },
        .fold => return foldBack(g * x),
        .sinefold => return @sin(0.5 * std.math.pi * g * x),
        .chebyshev => {
            // cos(n acos x) for a fractional order n, odd so silence stays silent.
            const z = clamp(x, -1, 1);
            const rest = @cos(g * std.math.pi * 0.5);
            const sign: f32 = if (z > 0) 1 else if (z < 0) -1 else 0;
            return 0.5 * sign * (@cos(g * std.math.acos(@abs(z))) - rest);
        },
    }
}

/// The coefficient of a one-pole follower: e^(-2 pi hz / sr).
pub fn followerCoef(hz: f32, sr: f32) f32 {
    return @exp(-2 * std.math.pi * hz / sr);
}

/// Walzer's transient shaper: a fast and a slow envelope follower; where
/// the fast one leads, the signal is an attack.
pub const Transient = struct {
    fast: f32 = 0,
    slow: f32 = 0,

    pub const Coefs = struct {
        fast: f32,
        slow: f32,

        pub fn init(sr: f32) Coefs {
            return .{ .fast = followerCoef(200, sr), .slow = followerCoef(8, sr) };
        }
    };

    /// `attack` and `sustain` in -1..1 raise or lower each part.
    pub fn tick(self: *Transient, attack: f32, sustain: f32, c: Coefs, x: f32) f32 {
        const level = @abs(x);
        self.fast = level + c.fast * (self.fast - level);
        self.slow = level + c.slow * (self.slow - level);
        const edge = clamp((self.fast - self.slow) / (self.fast + 1e-6), 0, 1);
        const gain = 1 + attack * 2 * edge + sustain * (1 - edge);
        return x * @max(gain, 0);
    }
};

/// The value `delay` frames before `write` in a circular buffer whose
/// length is a power of two, between frames by linear interpolation.
pub fn tap(memory: []const f32, write: usize, delay: f32) f32 {
    const n = memory.len;
    const d = clamp(delay, 1, @floatFromInt(n - 2));
    const back: usize = @intFromFloat(d);
    const frac = d - @as(f32, @floatFromInt(back));
    const mask = n - 1;
    const first = (write + n - back) & mask;
    const second = (first + n - 1) & mask;
    return memory[first] * (1 - frac) + memory[second] * frac;
}

pub fn clamp(x: f32, lo: f32, hi: f32) f32 {
    return @min(@max(x, lo), hi);
}

test "the voice high-pass matches walzer's two-pole response" {
    const sr: f32 = 48000;
    const c = svfCoef(175, FILTER_Q, sr);
    const freqs = [_]f32{ 100, 200 };
    const want = [_]f32{ 0.387, 1.228 };
    for (freqs, want) |hz, expected| {
        var state = [2]f32{ 0, 0 };
        var phase: f32 = 0;
        var sum: f64 = 0;
        var count: usize = 0;
        for (0..48_000) |i| {
            const x = @sin(2 * std.math.pi * phase);
            phase += hz / sr;
            phase -= @floor(phase);
            const y = svfHigh(c, &state, x);
            if (i >= 24_000) {
                sum += @as(f64, y) * @as(f64, y);
                count += 1;
            }
        }
        const gain = @sqrt(sum / @as(f64, @floatFromInt(count))) * @sqrt(@as(f64, 2));
        try std.testing.expectApproxEqAbs(@as(f64, expected), gain, 0.02);
    }
}

test "ADSR uses seconds" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), adsr(0.5, 1, 1, 0.1, 0.8, 0.2), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), adsr(1.05, 1, 0.1, 0.1, 0.8, 0.2), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), adsr(1.2, 1, 0.1, 0.1, 0.8, 0.2), 0.0001);
}

test "the ladder filter is stable" {
    var l: Ladder = .{};
    const c = ladderCoef(1000, 1, 48000);
    var peak: f32 = 0;
    for (0..48000) |i| {
        const y = ladderTick(&l, c, if (i < 48) 1 else 0, 0);
        peak = @max(peak, @abs(y));
    }
    try std.testing.expect(std.math.isFinite(peak));
    try std.testing.expect(peak < 2);
}

test "the curved pitch envelope bends its segments" {
    const linear = adsr(0.5, 2, 0, 1, 0, 1);
    const curved = adsrCurved(0.5, 2, 0, 1, 0, 1, true);
    try std.testing.expect(curved < linear * 0.2);
}

test "a gate that ends in the decay releases from the level it reached" {
    // Decay 1 s to a sustain of 0.2, gate closed at 0.25 s, release 0.5 s.
    for ([_]bool{ false, true }) |curved| {
        const at_gate = adsrCurved(0.2499, 0.25, 0, 1, 0.2, 0.5, curved);
        const after = adsrCurved(0.2501, 0.25, 0, 1, 0.2, 0.5, curved);
        try std.testing.expect(at_gate > 0.3);
        // No jump to the sustain level, and no jump at all.
        try std.testing.expectApproxEqAbs(at_gate, after, 0.01);
        // Half-way through a straight release the level is half of it.
        if (!curved) {
            try std.testing.expectApproxEqAbs(at_gate * 0.5, adsrCurved(0.5, 0.25, 0, 1, 0.2, 0.5, false), 0.01);
        }
        try std.testing.expectEqual(@as(f32, 0), adsrCurved(0.75, 0.25, 0, 1, 0.2, 0.5, curved));
    }
    // A gate that ends in the attack releases from the attack level.
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), adsrCurved(0.1, 0.05, 0.1, 1, 1, 0.1, false), 0.001);
}

test "the triode curve boosts quiet signals and saturates loud ones" {
    try std.testing.expect(triodeShape(4, 0.5) < 0.3);
    try std.testing.expect(triodeShape(4, 0.001) > 0.003);
}

test "the seed mixer is deterministic and never zero" {
    try std.testing.expectEqual(hash(1, 7), hash(1, 7));
    try std.testing.expect(hash(1, 7) != hash(1, 8));
    try std.testing.expect(hash(0, 0) != 0);
    var seed = hash(1, 1);
    for (0..64) |_| {
        const u = unipolar(&seed);
        try std.testing.expect(u >= 0 and u < 1);
    }
}

test "a pulse has no DC, peaks at 1 and is silent at zero width" {
    var mean: f32 = 0;
    for (0..1000) |i| {
        const phase = @as(f32, @floatFromInt(i)) / 1000;
        mean += pulse(phase, 0, 0.25);
        try std.testing.expect(@abs(pulsePeak(phase, 0.001, 0.3)) <= 1.0001);
    }
    try std.testing.expect(@abs(mean / 1000) < 1e-3);
    try std.testing.expect(@abs(pulse(0.3, 0, 0)) < 1e-6);
    try std.testing.expectEqual(@as(f32, 0.5), duty(0));
    try std.testing.expectEqual(@as(f32, 0.25), duty(0.5));
    try std.testing.expectEqual(@as(f32, 0), duty(1));
}

test "every distortion curve passes silence and stays bounded" {
    for (0..Curve.count) |i| {
        const curve: Curve = @fromBackingInt(@intCast(i));
        try std.testing.expect(@abs(distort(curve, 3, 0)) < 1e-5);
        for ([_]f32{ -1, -0.3, 0.4, 1 }) |x| {
            try std.testing.expect(@abs(distort(curve, 3, x)) <= 1.5);
        }
    }
    // The hard curve clips; the default curve only bends.
    try std.testing.expectEqual(@as(f32, 1), distort(.hard, 3, 0.5));
    try std.testing.expect(distort(.scurve, 3, 0.5) < 1 and distort(.scurve, 3, 0.5) > 0.9);
}

test "drive saturates the ladder's input" {
    const c = ladderCoef(8000, 0, 48000);
    var clean: Ladder = .{};
    var driven: Ladder = .{};
    var clean_peak: f32 = 0;
    var driven_peak: f32 = 0;
    for (0..4800) |i| {
        const x = 0.2 * @sin(2 * std.math.pi * 100 * @as(f32, @floatFromInt(i)) / 48000);
        clean_peak = @max(clean_peak, @abs(ladderTick(&clean, c, x, 0)));
        driven_peak = @max(driven_peak, @abs(ladderTick(&driven, c, x, 4)));
    }
    // tanh(0.2 * 5) / tanh(5) = 0.76: a quiet signal comes out louder.
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), clean_peak, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.76), driven_peak, 0.02);
}

test "the transient shaper lifts an attack and leaves a steady tone" {
    const c = Transient.Coefs.init(48000);
    var shaper: Transient = .{};
    var first: f32 = 0;
    var last: f32 = 0;
    for (0..48000) |i| {
        const y = shaper.tick(0.5, 0, c, 0.5);
        if (i == 100) first = y;
        last = y;
    }
    try std.testing.expect(first > 0.7);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), last, 0.01);
}

test "a tap reads between frames of a circular buffer" {
    var memory: [8]f32 = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
    try std.testing.expectEqual(@as(f32, 3), tap(&memory, 5, 2));
    try std.testing.expectEqual(@as(f32, 2.5), tap(&memory, 5, 2.5));
    // Before the start of the buffer it wraps to the end.
    try std.testing.expectEqual(@as(f32, 7), tap(&memory, 1, 2));
}
