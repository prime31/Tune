//! A real FFT of a power-of-two size, for the room convolution. It is a
//! radix-2 complex FFT of half the size with the usual pre- and post-pass,
//! on split real and imaginary arrays so the butterflies vectorize.
//!
//! A `Plan` holds the tables of one size. Making one allocates; a transform
//! allocates nothing, needs no scratch memory and gives the same result for
//! the same input on every run.
const std = @import("std");

/// Floats per vector. The butterflies do the same arithmetic on every
/// element whatever this is, so the result does not depend on it.
pub const lanes = @min(std.simd.suggestVectorLength(f32) orelse 4, 16);
pub const Vector = @Vector(lanes, f32);

pub const min_size = 16;
pub const max_size = 1 << 16;

/// The spectrum of a real signal of `size` samples: bins 0 to `size / 2`
/// inclusive.
pub const Spectrum = struct {
    re: []f32,
    im: []f32,

    /// Floats a spectrum takes for a transform of `size`.
    pub fn floats(size: usize) usize {
        return size + 2;
    }

    /// The spectrum stored in `memory`, which holds `floats(size)` values:
    /// the real parts, then the imaginary parts.
    pub fn of(memory: []f32) Spectrum {
        const bins = memory.len / 2;
        return .{ .re = memory[0..bins], .im = memory[bins..] };
    }
};

pub const Plan = struct {
    size: usize,
    /// Where each element of the half-size complex FFT goes before the
    /// butterflies.
    reversed: []const u16,
    /// The twiddles of every butterfly stage, one stage after another: the
    /// stage whose groups are `2 * m` wide has `m` of them, from `m - 1`.
    stage_re: []const f32,
    stage_im: []const f32,
    /// e^(-2 pi i k / size) for k below a quarter of the size.
    turn_re: []const f32,
    turn_im: []const f32,

    /// An upper bound of the bytes `init` takes for a plan of `size`.
    pub fn bytes(size: usize) usize {
        const half = size / 2;
        return half * @sizeOf(u16) + (2 * (half - 1) + 2 * (half / 2)) * @sizeOf(f32) + 64;
    }

    /// `size` is a power of two from `min_size` to `max_size`.
    pub fn init(arena: std.mem.Allocator, size: usize) error{OutOfMemory}!Plan {
        std.debug.assert(std.math.isPowerOfTwo(size) and size >= min_size and size <= max_size);
        const half = size / 2;
        const reversed = try arena.alloc(u16, half);
        const stage_re = try arena.alloc(f32, half - 1);
        const stage_im = try arena.alloc(f32, half - 1);
        const turn_re = try arena.alloc(f32, half / 2);
        const turn_im = try arena.alloc(f32, half / 2);

        const bits = std.math.log2_int(usize, half);
        for (reversed, 0..) |*r, i| {
            r.* = @bitReverse(@as(u16, @intCast(i))) >> @intCast(16 - @as(usize, bits));
        }
        var m: usize = 1;
        while (m < half) : (m *= 2) {
            for (0..m) |j| {
                const angle = -std.math.pi * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(m));
                stage_re[m - 1 + j] = @floatCast(@cos(angle));
                stage_im[m - 1 + j] = @floatCast(@sin(angle));
            }
        }
        for (turn_re, turn_im, 0..) |*re, *im, k| {
            const angle = -2 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(size));
            re.* = @floatCast(@cos(angle));
            im.* = @floatCast(@sin(angle));
        }
        return .{
            .size = size,
            .reversed = reversed,
            .stage_re = stage_re,
            .stage_im = stage_im,
            .turn_re = turn_re,
            .turn_im = turn_im,
        };
    }

    /// The spectrum of `time`, which holds `size` samples.
    pub fn forward(self: *const Plan, time: []const f32, spectrum: Spectrum) void {
        const half = self.size / 2;
        self.load(time[0..half], time[half..], spectrum);
        self.forwardLoaded(spectrum);
    }

    /// Copies a signal, given as its first and second half, into `spectrum`
    /// for `forwardLoaded`. The copy is cheap; the transform is the work.
    pub fn load(self: *const Plan, first: []const f32, second: []const f32, spectrum: Spectrum) void {
        const quarter = self.size / 4;
        std.debug.assert(first.len == 2 * quarter and second.len == 2 * quarter);
        for (self.reversed[0..quarter], 0..) |at, n| {
            spectrum.re[at] = first[2 * n];
            spectrum.im[at] = first[2 * n + 1];
        }
        for (self.reversed[quarter..], 0..) |at, n| {
            spectrum.re[at] = second[2 * n];
            spectrum.im[at] = second[2 * n + 1];
        }
    }

    /// Turns the signal that `load` copied into its spectrum, in place.
    pub fn forwardLoaded(self: *const Plan, spectrum: Spectrum) void {
        const half = self.size / 2;
        const re = spectrum.re;
        const im = spectrum.im;
        self.butterflies(re.ptr, im.ptr);
        // Z holds the even samples' spectrum E plus i times the odd
        // samples' spectrum O. X[k] = E[k] + w^k O[k], and the bin mirrored
        // at a quarter of the size comes from the same two values.
        const zr = re[0];
        const zi = im[0];
        re[0] = zr + zi;
        im[0] = 0;
        re[half] = zr - zi;
        im[half] = 0;
        im[half / 2] = -im[half / 2];
        for (1..half / 2) |k| {
            const j = half - k;
            const er = 0.5 * (re[k] + re[j]);
            const ei = 0.5 * (im[k] - im[j]);
            const or_ = 0.5 * (im[k] + im[j]);
            const oi = -0.5 * (re[k] - re[j]);
            const pr = self.turn_re[k] * or_ - self.turn_im[k] * oi;
            const pi = self.turn_re[k] * oi + self.turn_im[k] * or_;
            re[k] = er + pr;
            im[k] = ei + pi;
            re[j] = er - pr;
            im[j] = pi - ei;
        }
    }

    /// The signal of `spectrum` times `size`, into `time`. The spectrum is
    /// used as scratch and does not survive.
    pub fn inverse(self: *const Plan, spectrum: Spectrum, time: []f32) void {
        const half = self.size / 2;
        self.inverseInPlace(spectrum);
        for (0..half) |n| {
            time[2 * n] = spectrum.re[n];
            time[2 * n + 1] = spectrum.im[n];
        }
    }

    /// As `inverse`, for the second half of the signal alone: the part an
    /// overlap-save convolution keeps.
    pub fn inverseSecondHalf(self: *const Plan, spectrum: Spectrum, time: []f32) void {
        const quarter = self.size / 4;
        std.debug.assert(time.len == 2 * quarter);
        self.inverseInPlace(spectrum);
        for (0..quarter) |n| {
            time[2 * n] = spectrum.re[quarter + n];
            time[2 * n + 1] = spectrum.im[quarter + n];
        }
    }

    // Leaves sample 2n in re[n] and sample 2n + 1 in im[n], times the size.
    fn inverseInPlace(self: *const Plan, spectrum: Spectrum) void {
        const half = self.size / 2;
        const re = spectrum.re;
        const im = spectrum.im;
        // Back to Z = E + iO, twice over; the halves are left out here and
        // in the unscaled FFT, which is where the factor `size` comes from.
        const x0 = re[0];
        const xh = re[half];
        re[0] = x0 + xh;
        im[0] = x0 - xh;
        re[half / 2] = 2 * re[half / 2];
        im[half / 2] = -2 * im[half / 2];
        for (1..half / 2) |k| {
            const j = half - k;
            const er = re[k] + re[j];
            const ei = im[k] - im[j];
            const pr = re[k] - re[j];
            const pi = im[k] + im[j];
            // O = P / w^k.
            const or_ = pr * self.turn_re[k] + pi * self.turn_im[k];
            const oi = pi * self.turn_re[k] - pr * self.turn_im[k];
            re[k] = er - oi;
            im[k] = ei + or_;
            re[j] = er + oi;
            im[j] = or_ - ei;
        }
        for (self.reversed, 0..) |at, n| {
            if (n < at) {
                std.mem.swap(f32, &re[n], &re[at]);
                std.mem.swap(f32, &im[n], &im[at]);
            }
        }
        // An inverse FFT is a forward one with the parts exchanged.
        self.butterflies(im.ptr, re.ptr);
    }

    // The complex FFT of half the size, on input in bit-reversed order.
    fn butterflies(self: *const Plan, re: [*]f32, im: [*]f32) void {
        const half = self.size / 2;
        var m: usize = 1;
        while (m < lanes and m < half) : (m *= 2) {
            const wr = self.stage_re[m - 1 ..];
            const wi = self.stage_im[m - 1 ..];
            var group: usize = 0;
            while (group < half) : (group += 2 * m) {
                for (0..m) |j| {
                    const a = group + j;
                    const b = a + m;
                    const tr = wr[j] * re[b] - wi[j] * im[b];
                    const ti = wr[j] * im[b] + wi[j] * re[b];
                    re[b] = re[a] - tr;
                    im[b] = im[a] - ti;
                    re[a] += tr;
                    im[a] += ti;
                }
            }
        }
        while (m < half) : (m *= 2) {
            const wr = self.stage_re[m - 1 ..];
            const wi = self.stage_im[m - 1 ..];
            var group: usize = 0;
            while (group < half) : (group += 2 * m) {
                var j: usize = 0;
                while (j < m) : (j += lanes) {
                    const a = group + j;
                    const b = a + m;
                    const w_re: Vector = wr[j..][0..lanes].*;
                    const w_im: Vector = wi[j..][0..lanes].*;
                    const a_re: Vector = re[a..][0..lanes].*;
                    const a_im: Vector = im[a..][0..lanes].*;
                    const b_re: Vector = re[b..][0..lanes].*;
                    const b_im: Vector = im[b..][0..lanes].*;
                    const tr = w_re * b_re - w_im * b_im;
                    const ti = w_re * b_im + w_im * b_re;
                    re[b..][0..lanes].* = a_re - tr;
                    im[b..][0..lanes].* = a_im - ti;
                    re[a..][0..lanes].* = a_re + tr;
                    im[a..][0..lanes].* = a_im + ti;
                }
            }
        }
    }
};

const testing = std.testing;

fn testSignal(time: []f32, seed: u64) void {
    var random = std.Random.DefaultPrng.init(seed);
    for (time) |*x| x.* = random.random().float(f32) * 2 - 1;
}

test "a transform matches the sum it stands for" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const size = 64;
    const plan = try Plan.init(arena.allocator(), size);
    var time: [size]f32 = undefined;
    testSignal(&time, 1);
    var memory: [size + 2]f32 = undefined;
    const spectrum = Spectrum.of(&memory);
    plan.forward(&time, spectrum);
    for (0..size / 2 + 1) |k| {
        var re: f64 = 0;
        var im: f64 = 0;
        for (time, 0..) |x, n| {
            const angle = -2 * std.math.pi * @as(f64, @floatFromInt(k * n)) / size;
            re += x * @cos(angle);
            im += x * @sin(angle);
        }
        try testing.expectApproxEqAbs(@as(f32, @floatCast(re)), spectrum.re[k], 1e-4);
        try testing.expectApproxEqAbs(@as(f32, @floatCast(im)), spectrum.im[k], 1e-4);
    }
}

test "an impulse is flat and a cosine is one bin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const size = 256;
    const plan = try Plan.init(arena.allocator(), size);
    var memory: [size + 2]f32 = undefined;
    const spectrum = Spectrum.of(&memory);

    var time: [size]f32 = @splat(0);
    time[0] = 1;
    plan.forward(&time, spectrum);
    for (spectrum.re, spectrum.im) |re, im| {
        try testing.expectApproxEqAbs(@as(f32, 1), re, 1e-6);
        try testing.expectApproxEqAbs(@as(f32, 0), im, 1e-6);
    }

    for (&time, 0..) |*x, n| x.* = @floatCast(@cos(2 * std.math.pi * 5 * @as(f64, @floatFromInt(n)) / size));
    plan.forward(&time, spectrum);
    for (spectrum.re, spectrum.im, 0..) |re, im, k| {
        try testing.expectApproxEqAbs(@as(f32, if (k == 5) size / 2 else 0), re, 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 0), im, 1e-3);
    }
}

test "forward then inverse returns the signal times its size" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]usize{ 16, 256, 4096, 8192 }) |size| {
        const plan = try Plan.init(arena.allocator(), size);
        const time = try arena.allocator().alloc(f32, size);
        const back = try arena.allocator().alloc(f32, size);
        const spectrum = Spectrum.of(try arena.allocator().alloc(f32, Spectrum.floats(size)));
        testSignal(time, size);
        plan.forward(time, spectrum);
        plan.inverse(spectrum, back);
        const scale = 1 / @as(f32, @floatFromInt(size));
        for (time, back) |x, y| try testing.expectApproxEqAbs(x, y * scale, 2e-5);

        // The second half alone is the same samples.
        plan.forward(time, spectrum);
        plan.inverseSecondHalf(spectrum, back[0 .. size / 2]);
        for (time[size / 2 ..], back[0 .. size / 2]) |x, y| try testing.expectApproxEqAbs(x, y * scale, 2e-5);
    }
}

test "a plan takes no more than its planned bytes, and a transform is repeatable" {
    const size = 4096;
    const memory = try testing.allocator.alloc(u8, Plan.bytes(size));
    defer testing.allocator.free(memory);
    var fixed = std.heap.FixedBufferAllocator.init(memory);
    const plan = try Plan.init(fixed.allocator(), size);

    var time: [size]f32 = undefined;
    testSignal(&time, 9);
    var a: [size + 2]f32 = undefined;
    var b: [size + 2]f32 = undefined;
    plan.forward(&time, Spectrum.of(&a));
    plan.forward(&time, Spectrum.of(&b));
    try testing.expectEqualSlices(f32, &a, &b);
}
