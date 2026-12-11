//! A song's rooms, after walzer's: each is a generated stereo impulse
//! response that the room send is convolved with.
//!
//! `synthesize` makes the response of a room setting. A `RoomSet` holds the
//! responses of one song, prepared for convolution; it is made once, when
//! the song loads, and every engine that plays the song reads it. A `Room`
//! is one bus's stream through one of them: its pre-delay and the state of
//! its convolution, in the song's own memory.
//!
//! Making a `RoomSet` allocates and takes milliseconds: it belongs to the
//! control thread. `Room.tick` allocates nothing.
const std = @import("std");
const layout = @import("layout.zig");
const convolver = @import("convolver.zig");
const format = @import("format.zig");

const Frame = convolver.Frame;
const silence: Frame = .{ 0, 0 };

/// Walzer's budget for the distinct rooms of one song.
pub const max_rooms = 16;
pub const max_seconds: f32 = 40;

/// SplitMix64 (Steele, Lea, Flood 2014; public domain), as walzer draws its
/// noise.
const SplitMix64 = struct {
    state: u64,

    fn next(self: *SplitMix64) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    // Uniform in [0, 1), from the top 53 bits.
    fn unit(self: *SplitMix64) f64 {
        return @as(f64, @floatFromInt(self.next() >> 11)) * (1.0 / @as(f64, 1 << 53));
    }

    // Triangular in [-1, 1].
    fn triangular(self: *SplitMix64) f64 {
        const a = self.unit();
        return a - self.unit();
    }
};

const seed_domains = [2]u64{ 0x243f6a8885a308d3, 0x13198a2e03707344 };

/// Frames of the response of a room setting at `rate`.
pub fn impulseFrames(config: format.RoomConfig, rate: f64) usize {
    const size = @max(@as(f64, config.size), 1e-6);
    const fade = @max(@as(f64, config.fade), 0);
    return @intFromFloat(@max(@round(@max(size * 1.25, fade + 0.05) * rate), 1));
}

/// Walzer's `reverb_impulse`: per channel, triangular noise from its own
/// seeded stream through two one-pole low-passes whose cutoff slides from
/// `lowpass` towards `damping`; a decay of 60 dB over `size` seconds, an
/// optional raised-cosine fade-in and a raised-cosine end over the last 5%;
/// all scaled to an energy of `0.32 * sqrt(size)` per channel. Each channel
/// holds `impulseFrames` frames.
pub fn synthesize(config: format.RoomConfig, rate: f64, channels: [2][]f32) void {
    const size = @max(@as(f64, config.size), 1e-6);
    const fade = @max(@as(f64, config.fade), 0);
    const max_cutoff = @max(rate * 0.45, 20);
    const lowpass = std.math.clamp(@as(f64, config.lowpass), 20, max_cutoff);
    const damping = std.math.clamp(@as(f64, config.damping), 20, max_cutoff);

    const frames = impulseFrames(config, rate);
    std.debug.assert(channels[0].len == frames and channels[1].len == frames);
    const tail_out = @min(@max(frames / 20, 16), frames);
    const tail_start = frames - tail_out;
    const ln_1000 = @log(@as(f64, 1000));
    const damp_ratio = damping / lowpass;

    var streams: [2]SplitMix64 = undefined;
    for (&streams, seed_domains) |*stream, domain| stream.* = .{ .state = @as(u64, config.seed) ^ domain };
    var stages: [2][2]f64 = @splat(@splat(0));
    var energy: f64 = 0;

    for (0..frames) |i| {
        const t = @as(f64, @floatFromInt(i)) / rate;
        const fade_in = if (fade > 0 and t < fade) 0.5 * (1 - @cos(std.math.pi * t / fade)) else 1;
        const decay = @exp(-ln_1000 * t / size);
        const tail = if (frames > 1 and i >= tail_start) end: {
            const pos = @as(f64, @floatFromInt(i - tail_start)) / @as(f64, @floatFromInt(tail_out - 1));
            break :end 0.5 * (1 + @cos(std.math.pi * pos));
        } else 1;
        const envelope = fade_in * decay * tail;

        const mix = 1 - @exp(-2 * t / size);
        const cutoff = std.math.clamp(lowpass * std.math.pow(f64, damp_ratio, mix), 20, max_cutoff);
        const a = @exp(-std.math.tau * cutoff / rate);
        const b = 1 - a;
        for (&streams, &stages, channels) |*stream, *stage, channel| {
            stage[0] = b * stream.triangular() + a * stage[0];
            stage[1] = b * stage[0] + a * stage[1];
            const out: f32 = @floatCast(stage[1] * envelope);
            energy += @as(f64, out) * out;
            channel[i] = out;
        }
    }

    const norm = @sqrt(0.5 * energy);
    if (!(norm > 1e-12) or !std.math.isFinite(norm)) return;
    const scale = 0.32 * @sqrt(size) / norm;
    for (channels) |channel| {
        for (channel) |*sample| sample.* = @floatCast(@as(f64, sample.*) * scale);
    }
}

/// The rooms of one song, prepared: one impulse per distinct room setting.
/// Immutable once made, so any number of engines may read it, on any thread.
pub const RoomSet = struct {
    allocator: std.mem.Allocator,
    /// This struct, then the FFT tables, then the impulses' spectra.
    memory: []align(layout.alignment) u8,
    sample_rate: u32,
    plans: convolver.Plans,
    configs: [max_rooms]format.RoomConfig = undefined,
    impulses: [max_rooms]convolver.Impulse = undefined,
    count: usize = 0,

    pub const Error = error{ OutOfMemory, TooManyRooms };

    /// Synthesizes and prepares the response of every distinct setting in
    /// `configs`. Fails with `TooManyRooms` past walzer's budget: 16 rooms,
    /// or 40 seconds of room size in total.
    pub fn create(allocator: std.mem.Allocator, configs: []const format.RoomConfig, sample_rate: u32) Error!*RoomSet {
        const rate: f64 = @floatFromInt(sample_rate);
        var distinct: [max_rooms]format.RoomConfig = undefined;
        var count: usize = 0;
        var seconds: f32 = 0;
        var needs: convolver.Plans.Needs = .{};
        var spectra_bytes: usize = 0;
        var longest: usize = 0;
        for (configs) |config| {
            if (indexOf(distinct[0..count], config) != null) continue;
            if (count == max_rooms) return error.TooManyRooms;
            distinct[count] = config;
            count += 1;
            seconds += config.size;
            const geometry = convolver.Geometry.of(impulseFrames(config, rate));
            needs.add(geometry);
            spectra_bytes += geometry.impulseBytes();
            longest = @max(longest, geometry.frames);
        }
        if (seconds > max_seconds) return error.TooManyRooms;

        const response = try allocator.alloc(f32, 2 * longest);
        defer allocator.free(response);
        const header = layout.bytes(RoomSet, 1);
        const memory = try allocator.alignedAlloc(
            u8,
            .fromByteUnits(layout.alignment),
            header + convolver.Plans.bytes(needs) + spectra_bytes,
        );
        errdefer allocator.free(memory);
        var fixed = std.heap.FixedBufferAllocator.init(memory[header..]);
        const self: *RoomSet = @ptrCast(memory.ptr);
        self.* = .{
            .allocator = allocator,
            .memory = memory,
            .sample_rate = sample_rate,
            .plans = try convolver.Plans.init(fixed.allocator(), needs),
        };
        for (distinct[0..count]) |config| {
            const frames = impulseFrames(config, rate);
            const channels: [2][]f32 = .{ response[0..frames], response[longest..][0..frames] };
            synthesize(config, rate, channels);
            self.configs[self.count] = config;
            self.impulses[self.count] = try convolver.Impulse.init(fixed.allocator(), &self.plans, channels);
            self.count += 1;
        }
        return self;
    }

    pub fn destroy(self: *const RoomSet) void {
        // The struct is inside the block it frees.
        const allocator = self.allocator;
        const memory = self.memory;
        allocator.free(memory);
    }

    /// The prepared impulse of a setting, or null if the set was made
    /// without it.
    pub fn find(self: *const RoomSet, config: format.RoomConfig) ?*const convolver.Impulse {
        const i = indexOf(self.configs[0..self.count], config) orelse return null;
        return &self.impulses[i];
    }

    /// Bytes held: the tables and every impulse's spectra.
    pub fn size(self: *const RoomSet) usize {
        return self.memory.len;
    }
};

pub fn indexOf(configs: []const format.RoomConfig, config: format.RoomConfig) ?usize {
    for (configs, 0..) |c, i| if (c.eql(config)) return i;
    return null;
}

/// One bus's stream through one room: the pre-delay, then the convolution.
pub const Room = struct {
    config: format.RoomConfig,
    convolver: convolver.Convolver,
    predelay: []Frame,
    predelay_at: usize = 0,
    /// Frames of silent input after which the room holds only zeros.
    ring: usize,
    /// Frames since the input was last not silent. A new room is silent.
    idle: usize,

    fn predelayFrames(config: format.RoomConfig, sr: f32) usize {
        return @intFromFloat(@round(config.predelay * sr));
    }

    /// An upper bound of the bytes `init` takes.
    pub fn bytes(config: format.RoomConfig, sr: f32) usize {
        return layout.bytes(Frame, predelayFrames(config, sr)) +
            convolver.Geometry.of(impulseFrames(config, sr)).stateBytes();
    }

    /// `impulse` is the prepared response of `config` at `sr`, and must
    /// outlive the room.
    pub fn init(
        arena: std.mem.Allocator,
        config: format.RoomConfig,
        impulse: *const convolver.Impulse,
        sr: f32,
    ) error{OutOfMemory}!Room {
        const predelay = try arena.alloc(Frame, predelayFrames(config, sr));
        @memset(predelay, silence);
        const ring = impulse.geometry.ring() + predelay.len;
        return .{
            .config = config,
            .convolver = try convolver.Convolver.init(arena, impulse),
            .predelay = predelay,
            .ring = ring,
            .idle = ring + 1,
        };
    }

    /// Feed one frame of room send; returns the wet signal.
    pub fn tick(self: *Room, input: Frame) Frame {
        if (input[0] == 0 and input[1] == 0) {
            // Rung out: the output is exactly zero and so is everything the
            // room holds, so it can stand still until the next signal.
            if (self.idle > self.ring) return silence;
            self.idle += 1;
        } else {
            self.idle = 0;
        }
        var in = input;
        if (self.predelay.len != 0) {
            in = self.predelay[self.predelay_at];
            self.predelay[self.predelay_at] = input;
            self.predelay_at = (self.predelay_at + 1) % self.predelay.len;
        }
        return self.convolver.tick(in);
    }
};

const testing = std.testing;

const test_config: format.RoomConfig = .{
    .size = 0.3,
    .lowpass = 9000,
    .damping = 1200,
    .predelay = 0.002,
    .fade = 0,
    .seed = 5,
};

fn readF32(bytes: []const u8, at: usize) f32 {
    return @bitCast(std.mem.readInt(u32, bytes[at..][0..4], .little));
}

// tests/fixtures/room_impulses.bin holds five responses of walzer's
// `reverb_impulse`, written by a Rust test against vendor/walzer: per case
// size, fade, lowpass, damping (f32), seed, rate, frames (u32), the energy of
// both channels (f64), then 512 frames of the left and of the right channel
// from the start, from the middle and from the end.
test "a synthesized impulse is walzer's" {
    const fixture = @embedFile("fixture_room_impulses");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = std.mem.readInt(u32, fixture[0..4], .little);
    try testing.expectEqual(@as(u32, 5), cases);
    var at: usize = 4;
    for (0..cases) |_| {
        const config: format.RoomConfig = .{
            .size = readF32(fixture, at),
            .fade = readF32(fixture, at + 4),
            .lowpass = readF32(fixture, at + 8),
            .damping = readF32(fixture, at + 12),
            .predelay = 0,
            .seed = std.mem.readInt(u32, fixture[at + 16 ..][0..4], .little),
        };
        const rate: f64 = @floatFromInt(std.mem.readInt(u32, fixture[at + 20 ..][0..4], .little));
        const frames = std.mem.readInt(u32, fixture[at + 24 ..][0..4], .little);
        const energy: f64 = @bitCast(std.mem.readInt(u64, fixture[at + 28 ..][0..8], .little));
        at += 36;

        try testing.expectEqual(@as(usize, frames), impulseFrames(config, rate));
        const channels: [2][]f32 = .{ try arena.allocator().alloc(f32, frames), try arena.allocator().alloc(f32, frames) };
        synthesize(config, rate, channels);
        var ours: f64 = 0;
        var peak: f32 = 0;
        for (channels) |channel| {
            for (channel) |x| {
                ours += @as(f64, x) * x;
                peak = @max(peak, @abs(x));
            }
        }
        try testing.expectApproxEqRel(energy, ours, 1e-6);
        // Walzer's settings are f64 and ours f32, so the samples differ in
        // their last digits.
        for ([_]usize{ 0, frames / 2, frames - 512 }) |start| {
            for (channels) |channel| {
                for (channel[start..][0..512], 0..) |x, i| {
                    try testing.expectApproxEqAbs(readF32(fixture, at + i * 4), x, peak * 2e-5);
                }
                at += 512 * 4;
            }
        }
    }
    try testing.expectEqual(fixture.len, at);
}

test "a fade-in holds the start of the impulse down" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var config = test_config;
    var early: [2]f64 = undefined;
    for (&early, [_]f32{ 0, 0.2 }) |*e, fade| {
        config.fade = fade;
        const frames = impulseFrames(config, 48000);
        const channels: [2][]f32 = .{ try arena.allocator().alloc(f32, frames), try arena.allocator().alloc(f32, frames) };
        synthesize(config, 48000, channels);
        e.* = 0;
        for (channels[0][0..2400]) |x| e.* += @as(f64, x) * x;
    }
    // Both have the same energy in all, so the faded one is not just
    // quieter: its first 50 ms hold a fifth of what the other's do.
    try testing.expect(early[1] < early[0] * 0.25);
}

test "equal settings share one prepared impulse, within walzer's budget" {
    var other = test_config;
    other.seed = 6;
    const set = try RoomSet.create(testing.allocator, &.{ test_config, other, test_config }, 48000);
    defer set.destroy();
    try testing.expectEqual(@as(usize, 2), set.count);
    try testing.expect(set.find(test_config).? != set.find(other).?);
    other.size = 9;
    try testing.expect(set.find(other) == null);

    // 17 rooms, and five rooms of 10 s.
    var many: [max_rooms + 1]format.RoomConfig = @splat(test_config);
    for (&many, 0..) |*config, i| config.seed = @intCast(i);
    try testing.expectError(error.TooManyRooms, RoomSet.create(testing.allocator, &many, 48000));
    for (many[0..5]) |*config| config.size = 10;
    try testing.expectError(error.TooManyRooms, RoomSet.create(testing.allocator, many[0..5], 48000));
}

test "a room that has rung out stands still, and wakes as it was new" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const set = try RoomSet.create(testing.allocator, &.{test_config}, 48000);
    defer set.destroy();
    const frames = impulseFrames(test_config, 48000);
    const response: [2][]f32 = .{ try arena.alloc(f32, frames), try arena.alloc(f32, frames) };
    synthesize(test_config, 48000, response);

    var room = try Room.init(arena, test_config, set.find(test_config).?, 48000);
    const predelay = room.predelay.len;
    try testing.expectEqual(@as(usize, 96), predelay);
    // A new room does no work for silence.
    for (0..777) |_| try testing.expectEqual(silence, room.tick(silence));
    try testing.expectEqual(@as(usize, 0), room.convolver.pos);

    for (0..3) |round| {
        // One frame in: the response comes out after the pre-delay.
        for (0..predelay + frames) |i| {
            const out = room.tick(if (i == 0) .{ 1, 0.5 } else silence);
            const want: Frame = if (i < predelay) silence else .{ response[0][i - predelay], 0.5 * response[1][i - predelay] };
            try testing.expectApproxEqAbs(want[0], out[0], 1e-6);
            try testing.expectApproxEqAbs(want[1], out[1], 1e-6);
        }
        // It rings out to exact zeros, then stops where it is.
        while (room.idle <= room.ring) _ = room.tick(silence);
        const stopped_at = room.convolver.pos;
        for (0..1000 + round * 13) |_| try testing.expectEqual(silence, room.tick(silence));
        try testing.expectEqual(stopped_at, room.convolver.pos);
    }
}
