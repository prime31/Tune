//! Stereo convolution with a long impulse response, with no added latency
//! and no work that depends on how the caller blocks its frames.
//!
//! The response is cut in three:
//!
//! - its first `head_block` frames are convolved directly, a dot product per
//!   frame, so the output starts in the frame the input arrives;
//! - the frames up to two tail blocks go through an FFT of `2 * head_block`
//!   each time `head_block` frames have come in;
//! - the rest goes through an FFT of two tail blocks. A tail block's result
//!   is not due until a whole tail block later, so its work is cut in steps
//!   and one step runs with each head block. No frame pays for a whole tail
//!   block.
//!
//! An `Impulse` is a response prepared for this: its spectra, immutable and
//! shared by every `Convolver` that plays it. A `Convolver` holds the state
//! of one stream. Preparing allocates; `Convolver.tick` allocates nothing.
const std = @import("std");
const layout = @import("layout.zig");
const fft = @import("fft.zig");

pub const Frame = [2]f32;

/// Frames convolved directly, and per head FFT.
pub const head_block = 128;
const head_size = 2 * head_block;
const short_tail = 2048;
const long_tail = 4096;
/// A response longer than this uses the long tail block. Per frame and
/// channel, the tail costs about `frames / tail` spectrum products and the
/// head, which reaches to two tail blocks, `2 * tail / head_block`. Measured,
/// the two tail sizes cost the same at this length (4 s); the short one has
/// the smaller steps.
const long_tail_frames = 192000;

const lanes = fft.lanes;
const Vector = fft.Vector;

/// How a response of some length is cut up.
pub const Geometry = struct {
    frames: usize,
    tail_block: usize,
    head_partitions: usize,
    tail_partitions: usize,

    pub fn of(frames: usize) Geometry {
        return cut(frames, if (frames > long_tail_frames) long_tail else short_tail);
    }

    fn cut(frames: usize, tail_block: usize) Geometry {
        const head_end = @min(frames, 2 * tail_block);
        return .{
            .frames = frames,
            .tail_block = tail_block,
            .head_partitions = if (head_end > head_block)
                std.math.divCeil(usize, head_end - head_block, head_block) catch unreachable
            else
                0,
            .tail_partitions = if (frames > 2 * tail_block)
                std.math.divCeil(usize, frames - 2 * tail_block, tail_block) catch unreachable
            else
                0,
        };
    }

    fn headFloats(self: Geometry) usize {
        return self.head_partitions * fft.Spectrum.floats(head_size);
    }

    fn tailFloats(self: Geometry) usize {
        return self.tail_partitions * fft.Spectrum.floats(2 * self.tail_block);
    }

    /// Steps the work of one tail block is cut into: one per head block.
    fn tailSteps(self: Geometry) usize {
        return self.tail_block / head_block;
    }

    /// An upper bound of the bytes `Impulse.init` takes.
    pub fn impulseBytes(self: Geometry) usize {
        return 2 * (layout.bytes(f32, head_block) + layout.bytes(f32, self.headFloats()) +
            layout.bytes(f32, self.tailFloats()));
    }

    /// An upper bound of the bytes `Convolver.init` takes.
    pub fn stateBytes(self: Geometry) usize {
        var total = 2 * (layout.bytes(f32, head_size) + layout.bytes(f32, head_block) +
            layout.bytes(f32, self.headFloats())) + layout.bytes(f32, fft.Spectrum.floats(head_size));
        if (self.tail_partitions != 0) {
            const tail = self.tail_block;
            total += 2 * (layout.bytes(f32, 2 * tail) + layout.bytes(f32, self.tailFloats()) +
                layout.bytes(f32, fft.Spectrum.floats(2 * tail)) + 2 * layout.bytes(f32, tail));
        }
        return total;
    }

    /// Frames of silent input after which a convolver puts out exact zeros
    /// and holds nothing but zeros.
    pub fn ring(self: Geometry) usize {
        if (self.tail_partitions != 0) return (self.tail_partitions + 5) * self.tail_block;
        return (self.head_partitions + 4) * head_block;
    }
};

/// The FFT tables the impulses of one owner share.
pub const Plans = struct {
    head: fft.Plan,
    short: ?fft.Plan = null,
    long: ?fft.Plan = null,

    /// Which tail sizes a set of responses uses.
    pub const Needs = struct {
        short: bool = false,
        long: bool = false,

        pub fn add(self: *Needs, geometry: Geometry) void {
            if (geometry.tail_partitions == 0) return;
            if (geometry.tail_block == short_tail) self.short = true else self.long = true;
        }
    };

    pub fn bytes(needs: Needs) usize {
        return fft.Plan.bytes(head_size) +
            (if (needs.short) fft.Plan.bytes(2 * short_tail) else 0) +
            (if (needs.long) fft.Plan.bytes(2 * long_tail) else 0);
    }

    pub fn init(arena: std.mem.Allocator, needs: Needs) error{OutOfMemory}!Plans {
        return .{
            .head = try fft.Plan.init(arena, head_size),
            .short = if (needs.short) try fft.Plan.init(arena, 2 * short_tail) else null,
            .long = if (needs.long) try fft.Plan.init(arena, 2 * long_tail) else null,
        };
    }

    fn tail(self: *const Plans, tail_block: usize) *const fft.Plan {
        return if (tail_block == short_tail) &self.short.? else &self.long.?;
    }
};

/// A stereo response, prepared. Immutable once made.
pub const Impulse = struct {
    geometry: Geometry,
    plans: *const Plans,
    /// The first `head_block` frames of each channel, last frame first.
    direct: [2]*const [head_block]f32,
    /// One spectrum per partition, already divided by the FFT size the
    /// inverse transform leaves in.
    head: [2][]const f32,
    tail: [2][]const f32,

    /// Prepares `response`, two channels of equal length. `plans` must cover
    /// its geometry and outlive the impulse.
    pub fn init(arena: std.mem.Allocator, plans: *const Plans, response: [2][]const f32) error{OutOfMemory}!Impulse {
        return initCut(arena, plans, response, Geometry.of(response[0].len));
    }

    fn initCut(
        arena: std.mem.Allocator,
        plans: *const Plans,
        response: [2][]const f32,
        geometry: Geometry,
    ) error{OutOfMemory}!Impulse {
        std.debug.assert(response[0].len == response[1].len);
        var impulse: Impulse = .{
            .geometry = geometry,
            .plans = plans,
            .direct = undefined,
            .head = undefined,
            .tail = undefined,
        };
        var time: [2 * long_tail]f32 = undefined;
        for (response, 0..) |channel, ch| {
            const direct = try arena.create([head_block]f32);
            for (direct, 0..) |*tap, i| {
                const at = head_block - 1 - i;
                tap.* = if (at < channel.len) channel[at] else 0;
            }
            impulse.direct[ch] = direct;
            impulse.head[ch] = try spectra(arena, &plans.head, channel, head_block, geometry.head_partitions, &time);
            impulse.tail[ch] = if (geometry.tail_partitions == 0)
                &.{}
            else
                try spectra(
                    arena,
                    plans.tail(geometry.tail_block),
                    channel,
                    2 * geometry.tail_block,
                    geometry.tail_partitions,
                    &time,
                );
        }
        return impulse;
    }

    // The spectra of `count` partitions of half the plan's size, from
    // `start` of the response, each zero-padded to the plan's size.
    fn spectra(
        arena: std.mem.Allocator,
        plan: *const fft.Plan,
        response: []const f32,
        start: usize,
        count: usize,
        scratch: []f32,
    ) error{OutOfMemory}![]const f32 {
        const part = plan.size / 2;
        const floats = fft.Spectrum.floats(plan.size);
        const out = try arena.alloc(f32, count * floats);
        const time = scratch[0..plan.size];
        const scale = 1 / @as(f32, @floatFromInt(plan.size));
        for (0..count) |p| {
            const from = @min(start + p * part, response.len);
            const to = @min(from + part, response.len);
            @memset(time, 0);
            @memcpy(time[0 .. to - from], response[from..to]);
            const spectrum = out[p * floats ..][0..floats];
            plan.forward(time, fft.Spectrum.of(spectrum));
            for (spectrum) |*x| x.* *= scale;
        }
        return out;
    }
};

/// The state of one stream through an `Impulse`.
pub const Convolver = struct {
    impulse: *const Impulse,
    /// Frames of the head block that have come in.
    pos: usize = 0,
    /// Per channel: the last head block, then the one coming in. The direct
    /// part reads the last `head_block` frames; the head FFT takes it whole.
    window: [2]*[head_size]f32,
    /// What the head partitions add to the block coming in.
    head_out: [2]*[head_block]f32,
    /// The spectra of the last windows, one per head partition, in a ring.
    head_spectra: [2][]f32,
    head_slot: usize = 0,
    head_sum: []f32,

    /// Per channel: two tail blocks of input, the one filling and the one
    /// before it.
    tail_in: [2][]f32 = @splat(&.{}),
    tail_filling: usize = 0,
    tail_fill: usize = 0,
    tail_spectra: [2][]f32 = @splat(&.{}),
    tail_slot: usize = 0,
    tail_sum: [2][]f32 = @splat(&.{}),
    /// Steps done of the tail block in work; all of them when none is.
    tail_step: usize,
    /// Two results per channel: the one being played, and the one the block
    /// in work writes.
    tail_out: [2][2][]f32 = @splat(@splat(&.{})),
    tail_playing: usize = 0,
    tail_read: usize = 0,

    /// Takes at most `impulse.geometry.stateBytes()` from `arena`. The
    /// impulse must outlive the convolver.
    pub fn init(arena: std.mem.Allocator, impulse: *const Impulse) error{OutOfMemory}!Convolver {
        const g = impulse.geometry;
        var self: Convolver = .{
            .impulse = impulse,
            .window = undefined,
            .head_out = undefined,
            .head_spectra = undefined,
            .head_sum = try zeroed(arena, fft.Spectrum.floats(head_size)),
            .tail_step = g.tailSteps(),
        };
        for (0..2) |ch| {
            self.window[ch] = (try zeroed(arena, head_size))[0..head_size];
            self.head_out[ch] = (try zeroed(arena, head_block))[0..head_block];
            self.head_spectra[ch] = try zeroed(arena, g.headFloats());
        }
        if (g.tail_partitions != 0) {
            for (0..2) |ch| {
                self.tail_in[ch] = try zeroed(arena, 2 * g.tail_block);
                self.tail_spectra[ch] = try zeroed(arena, g.tailFloats());
                self.tail_sum[ch] = try zeroed(arena, fft.Spectrum.floats(2 * g.tail_block));
                for (0..2) |i| self.tail_out[i][ch] = try zeroed(arena, g.tail_block);
            }
        }
        return self;
    }

    /// Feed one frame; returns the frame convolved with the response.
    pub fn tick(self: *Convolver, input: Frame) Frame {
        const pos = self.pos;
        var out: Frame = undefined;
        inline for (0..2) |ch| {
            const window = self.window[ch];
            window[head_block + pos] = input[ch];
            out[ch] = dot(self.impulse.direct[ch], window[pos + 1 ..][0..head_block]) + self.head_out[ch][pos];
        }
        if (self.tail_in[0].len != 0) {
            inline for (0..2) |ch| out[ch] += self.tail_out[self.tail_playing][ch][self.tail_read];
            self.tail_read += 1;
        }
        self.pos = pos + 1;
        if (self.pos == head_block) self.finishBlock();
        return out;
    }

    // A head block is complete: its head partitions, which the next frame
    // needs, and one step of the tail.
    fn finishBlock(self: *Convolver) void {
        const g = self.impulse.geometry;
        if (g.head_partitions != 0) self.runHead();
        if (g.tail_partitions != 0) self.runTail();
        for (self.window) |window| @memcpy(window[0..head_block], window[head_block..]);
        self.pos = 0;
    }

    fn runHead(self: *Convolver) void {
        const impulse = self.impulse;
        const plan = &impulse.plans.head;
        const count = impulse.geometry.head_partitions;
        const floats = fft.Spectrum.floats(head_size);
        for (0..2) |ch| {
            const spectra = self.head_spectra[ch];
            plan.forward(self.window[ch], fft.Spectrum.of(spectra[self.head_slot * floats ..][0..floats]));
            @memset(self.head_sum, 0);
            sumProducts(self.head_sum, spectra, impulse.head[ch], floats, self.head_slot, 0, count);
            plan.inverseSecondHalf(fft.Spectrum.of(self.head_sum), self.head_out[ch]);
        }
        self.head_slot = (self.head_slot + 1) % count;
    }

    fn runTail(self: *Convolver) void {
        const g = self.impulse.geometry;
        const tail = g.tail_block;
        for (0..2) |ch| {
            @memcpy(
                self.tail_in[ch][self.tail_filling * tail + self.tail_fill ..][0..head_block],
                self.window[ch][head_block..],
            );
        }
        self.tail_fill += head_block;
        if (self.tail_fill == tail) self.startTailBlock();
        if (self.tail_step < g.tailSteps()) {
            self.runTailStep(self.tail_step);
            self.tail_step += 1;
        }
    }

    // A tail block is complete. The block before it has finished its steps:
    // its result plays from here. This one starts on its own.
    fn startTailBlock(self: *Convolver) void {
        const g = self.impulse.geometry;
        const tail = g.tail_block;
        const plan = self.impulse.plans.tail(tail);
        const floats = fft.Spectrum.floats(2 * tail);
        self.tail_playing ^= 1;
        self.tail_read = 0;
        self.tail_slot = (self.tail_slot + 1) % g.tail_partitions;
        const newer = self.tail_filling;
        for (0..2) |ch| {
            const in = self.tail_in[ch];
            plan.load(
                in[(newer ^ 1) * tail ..][0..tail],
                in[newer * tail ..][0..tail],
                fft.Spectrum.of(self.tail_spectra[ch][self.tail_slot * floats ..][0..floats]),
            );
            @memset(self.tail_sum[ch], 0);
        }
        self.tail_filling = newer ^ 1;
        self.tail_fill = 0;
        self.tail_step = 0;
    }

    // The steps of a tail block: a forward FFT per channel, the products
    // with the response's spectra in equal shares, an inverse FFT per
    // channel.
    fn runTailStep(self: *Convolver, step: usize) void {
        const impulse = self.impulse;
        const g = impulse.geometry;
        const plan = impulse.plans.tail(g.tail_block);
        const floats = fft.Spectrum.floats(2 * g.tail_block);
        const steps = g.tailSteps();
        if (step < 2) {
            plan.forwardLoaded(fft.Spectrum.of(self.tail_spectra[step][self.tail_slot * floats ..][0..floats]));
        } else if (step >= steps - 2) {
            const ch = step - (steps - 2);
            plan.inverseSecondHalf(fft.Spectrum.of(self.tail_sum[ch]), self.tail_out[self.tail_playing ^ 1][ch]);
        } else {
            const shares = steps - 4;
            const from = (step - 2) * g.tail_partitions / shares;
            const to = (step - 1) * g.tail_partitions / shares;
            for (0..2) |ch| {
                sumProducts(self.tail_sum[ch], self.tail_spectra[ch], impulse.tail[ch], floats, self.tail_slot, from, to);
            }
        }
    }
};

// Adds to `sum` the products of partitions `from` to `to` of a response with
// the input spectra that are that many blocks old. `newest` is the ring slot
// of the latest input spectrum.
fn sumProducts(
    sum: []f32,
    input: []const f32,
    response: []const f32,
    floats: usize,
    newest: usize,
    from: usize,
    to: usize,
) void {
    const count = input.len / floats;
    for (from..to) |p| {
        const slot = (newest + count - p) % count;
        addProduct(sum, input[slot * floats ..][0..floats], response[p * floats ..][0..floats]);
    }
}

// sum += x * h, bin by bin.
fn addProduct(sum: []f32, x: []const f32, h: []const f32) void {
    const bins = sum.len / 2;
    const sum_re = sum[0..bins];
    const sum_im = sum[bins..];
    const x_re = x[0..bins];
    const x_im = x[bins..];
    const h_re = h[0..bins];
    const h_im = h[bins..];
    var k: usize = 0;
    while (k + lanes <= bins) : (k += lanes) {
        const xr: Vector = x_re[k..][0..lanes].*;
        const xi: Vector = x_im[k..][0..lanes].*;
        const hr: Vector = h_re[k..][0..lanes].*;
        const hi: Vector = h_im[k..][0..lanes].*;
        sum_re[k..][0..lanes].* = @as(Vector, sum_re[k..][0..lanes].*) + (xr * hr - xi * hi);
        sum_im[k..][0..lanes].* = @as(Vector, sum_im[k..][0..lanes].*) + (xr * hi + xi * hr);
    }
    while (k < bins) : (k += 1) {
        sum_re[k] += x_re[k] * h_re[k] - x_im[k] * h_im[k];
        sum_im[k] += x_re[k] * h_im[k] + x_im[k] * h_re[k];
    }
}

fn dot(a: *const [head_block]f32, b: *const [head_block]f32) f32 {
    // Four running sums, so the additions do not wait on each other.
    const step = 4 * lanes;
    comptime std.debug.assert(head_block % step == 0);
    var sums: [4]Vector = @splat(@splat(0));
    var i: usize = 0;
    while (i < head_block) : (i += step) {
        inline for (&sums, 0..) |*sum, n| {
            const at = i + n * lanes;
            sum.* += @as(Vector, a[at..][0..lanes].*) * @as(Vector, b[at..][0..lanes].*);
        }
    }
    return @reduce(.Add, (sums[0] + sums[1]) + (sums[2] + sums[3]));
}

fn zeroed(arena: std.mem.Allocator, count: usize) error{OutOfMemory}![]f32 {
    const buffer = try arena.alloc(f32, count);
    @memset(buffer, 0);
    return buffer;
}

const testing = std.testing;

const all_plans: Plans.Needs = .{ .short = true, .long = true };

// A decaying noise response of `frames`, each channel its own.
fn testResponse(arena: std.mem.Allocator, frames: usize) ![2][]const f32 {
    var random = std.Random.DefaultPrng.init(frames);
    var out: [2][]f32 = undefined;
    for (&out) |*channel| {
        channel.* = try arena.alloc(f32, frames);
        for (channel.*, 0..) |*x, i| {
            const decay = @exp(-3 * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(frames)));
            x.* = (random.random().float(f32) * 2 - 1) * decay;
        }
    }
    return .{ out[0], out[1] };
}

// Sparse input: a burst at the start, then single frames at odd places.
fn testInput(arena: std.mem.Allocator, frames: usize) ![]Frame {
    var random = std.Random.DefaultPrng.init(7);
    const input = try arena.alloc(Frame, frames);
    @memset(input, .{ 0, 0 });
    for (input[0..40]) |*frame| frame.* = .{ random.random().float(f32) - 0.5, random.random().float(f32) - 0.5 };
    for (0..60) |_| {
        const at = random.random().uintLessThan(usize, frames);
        input[at] = .{ random.random().float(f32) - 0.5, random.random().float(f32) - 0.5 };
    }
    return input;
}

// The convolution worked out in the time domain.
fn directConvolution(arena: std.mem.Allocator, input: []const Frame, response: [2][]const f32) ![]Frame {
    const out = try arena.alloc([2]f64, input.len);
    @memset(out, .{ 0, 0 });
    for (input, 0..) |frame, at| {
        for (0..2) |ch| {
            if (frame[ch] == 0) continue;
            const reach = @min(response[ch].len, input.len - at);
            for (response[ch][0..reach], out[at..][0..reach]) |h, *o| o[ch] += @as(f64, frame[ch]) * h;
        }
    }
    const frames = try arena.alloc(Frame, input.len);
    for (frames, out) |*frame, o| frame.* = .{ @floatCast(o[0]), @floatCast(o[1]) };
    return frames;
}

fn expectMatchesDirect(geometry: Geometry, run_frames: usize) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plans = try Plans.init(arena, all_plans);
    const response = try testResponse(arena, geometry.frames);
    const impulse = try Impulse.initCut(arena, &plans, response, geometry);
    var convolver = try Convolver.init(arena, &impulse);
    const input = try testInput(arena, run_frames);
    const expected = try directConvolution(arena, input, response);
    for (input, expected, 0..) |frame, want, i| {
        const got = convolver.tick(frame);
        for (0..2) |ch| {
            if (@abs(got[ch] - want[ch]) > 2e-5) {
                std.debug.print("frame {d} channel {d}: {d} is not {d}\n", .{ i, ch, got[ch], want[ch] });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "a response shorter than a block is convolved exactly" {
    const geometry = Geometry.of(50);
    try testing.expectEqual(@as(usize, 0), geometry.head_partitions + geometry.tail_partitions);
    try expectMatchesDirect(geometry, 1000);
}

test "a response across head and tail partitions equals direct convolution" {
    // 31 head partitions and five tail partitions, the last one part full.
    const geometry = Geometry.of(2 * short_tail + 4 * short_tail + 77);
    try testing.expectEqual(@as(usize, 31), geometry.head_partitions);
    try testing.expectEqual(@as(usize, 5), geometry.tail_partitions);
    // Long enough for the tail ring to wrap twice.
    try expectMatchesDirect(geometry, 12 * short_tail + 333);
    // A response that ends inside the head.
    try expectMatchesDirect(Geometry.of(1000), 3000);
}

test "the long tail block convolves the same" {
    try testing.expectEqual(@as(usize, short_tail), Geometry.of(long_tail_frames).tail_block);
    try testing.expectEqual(@as(usize, long_tail), Geometry.of(long_tail_frames + 1).tail_block);
    const geometry = Geometry.cut(2 * long_tail + 2 * long_tail + 500, long_tail);
    try testing.expectEqual(@as(usize, 63), geometry.head_partitions);
    try testing.expectEqual(@as(usize, 3), geometry.tail_partitions);
    try expectMatchesDirect(geometry, 8 * long_tail + 100);
}

test "an impulse and a convolver take no more than their planned bytes" {
    for ([_]usize{ 10, 3000, 20000 }) |frames| {
        const geometry = Geometry.of(frames);
        var needs: Plans.Needs = .{};
        needs.add(geometry);
        const total = Plans.bytes(needs) + geometry.impulseBytes() + geometry.stateBytes();
        const memory = try testing.allocator.alignedAlloc(u8, .fromByteUnits(layout.alignment), total);
        defer testing.allocator.free(memory);
        var fixed = std.heap.FixedBufferAllocator.init(memory);
        const plans = try Plans.init(fixed.allocator(), needs);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const impulse = try Impulse.init(fixed.allocator(), &plans, try testResponse(arena.allocator(), frames));
        _ = try Convolver.init(fixed.allocator(), &impulse);
    }
}

test "after its ring a silent convolver holds only zeros" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plans = try Plans.init(arena, all_plans);
    for ([_]usize{ 90, 1500, 3 * short_tail + 2 * short_tail + 9 }) |frames| {
        const geometry = Geometry.of(frames);
        const impulse = try Impulse.init(arena, &plans, try testResponse(arena, frames));
        const memory = try arena.alignedAlloc(u8, .fromByteUnits(layout.alignment), geometry.stateBytes());
        var fixed = std.heap.FixedBufferAllocator.init(memory);
        var convolver = try Convolver.init(fixed.allocator(), &impulse);
        // Noise that stops at an odd frame.
        var random = std.Random.DefaultPrng.init(3);
        for (0..5000 + 77) |_| _ = convolver.tick(.{ random.random().float(f32), -random.random().float(f32) });
        for (0..geometry.ring()) |_| _ = convolver.tick(.{ 0, 0 });
        for (0..3 * geometry.tail_block) |_| try testing.expectEqual(Frame{ 0, 0 }, convolver.tick(.{ 0, 0 }));
        // All the convolver allocated is its float buffers.
        const state: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, memory[0..fixed.end_index]));
        for (state) |x| try testing.expectEqual(@as(f32, 0), x);
    }
}
