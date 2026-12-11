//! A song bus, after walzer's: it sums the dry signal of its voices, runs one
//! feedback delay, feeds its rooms, and ducks the whole sum when
//! a trigger event asks it to. Its settings change at set frames of the loop.
//!
//! A bus gets every buffer it will ever need when the song loads, sized from
//! the song: a `Plan` says what a bus needs and how many bytes that is, and
//! `Bus.init` takes exactly that from the allocator it is given. Nothing here
//! allocates, locks or frees after `Bus.init` returns. The rooms' impulse
//! responses are not the bus's: it reads them from the song's `RoomSet`.
const std = @import("std");
const layout = @import("layout.zig");
const dsp = @import("dsp.zig");
const format = @import("format.zig");
const room_mod = @import("room.zig");

const Room = room_mod.Room;
const RoomSet = room_mod.RoomSet;

/// Seconds over which a delay-time or feedback change glides.
pub const DELAY_GLIDE: f32 = 0.05;
/// Seconds over which a room change crossfades the room sends.
pub const ROOM_CROSSFADE: f32 = 0.1;
/// Distinct room settings one bus may move between: walzer's limit for a
/// whole score.
pub const MAX_ROOMS: usize = room_mod.max_rooms;

/// Frames the recirculated signal waits in addition to the delay time. A Web
/// Audio graph runs a feedback cycle one 128-frame block late, so walzer's
/// echoes after the first come that much later. Ours do too.
const FEEDBACK_LATENCY: usize = 128;

const Frame = [2]f32;
const silence: Frame = .{ 0, 0 };

/// Stereo feedback delay whose time glides to new values, like a tape delay.
pub const DelayLine = struct {
    buffer: []Frame,
    write: usize = 0,
    /// The last `FEEDBACK_LATENCY` echoes, on their way back into the line.
    returning: [FEEDBACK_LATENCY]Frame = @splat(silence),
    turn: usize = 0,
    /// The delay in frames; it has a fraction while it glides.
    time: f32 = 1,
    target: f32 = 1,
    step: f32 = 0,
    feedback: f32 = 0,
    feedback_target: f32 = 0,
    feedback_step: f32 = 0,

    /// Buffer frames for a line whose longest delay is `max_seconds`.
    pub fn framesFor(max_seconds: f32, sr: f32) usize {
        return @as(usize, @intFromFloat(@ceil(max_seconds * sr))) + 4;
    }

    fn frames(self: *const DelayLine, seconds: f32, sr: f32) f32 {
        return dsp.clamp(seconds * sr, 1, @floatFromInt(self.buffer.len - 3));
    }

    /// Glide to a new time and feedback over `DELAY_GLIDE`.
    pub fn set(self: *DelayLine, seconds: f32, feedback: f32, sr: f32) void {
        const glide = DELAY_GLIDE * sr;
        self.target = self.frames(seconds, sr);
        self.step = (self.target - self.time) / glide;
        self.feedback_target = feedback;
        self.feedback_step = (feedback - self.feedback) / glide;
    }

    pub fn snap(self: *DelayLine, seconds: f32, feedback: f32, sr: f32) void {
        self.target = self.frames(seconds, sr);
        self.time = self.target;
        self.step = 0;
        self.feedback = feedback;
        self.feedback_target = feedback;
        self.feedback_step = 0;
    }

    /// Feed one frame; returns the echo.
    pub fn tick(self: *DelayLine, input: Frame) Frame {
        if (self.step != 0) {
            self.time += self.step;
            if ((self.step > 0 and self.time >= self.target) or
                (self.step < 0 and self.time <= self.target))
            {
                self.time = self.target;
                self.step = 0;
            }
        }
        if (self.feedback_step != 0) {
            self.feedback += self.feedback_step;
            if ((self.feedback_step > 0 and self.feedback >= self.feedback_target) or
                (self.feedback_step < 0 and self.feedback <= self.feedback_target))
            {
                self.feedback = self.feedback_target;
                self.feedback_step = 0;
            }
        }
        const n = self.buffer.len;
        const back: usize = @intFromFloat(self.time);
        const frac = self.time - @as(f32, @floatFromInt(back));
        const at0 = if (self.write >= back) self.write - back else self.write + n - back;
        const at1 = if (at0 == 0) n - 1 else at0 - 1;
        const a = self.buffer[at0];
        const b = self.buffer[at1];
        const echo: Frame = .{
            a[0] * (1 - frac) + b[0] * frac,
            a[1] * (1 - frac) + b[1] * frac,
        };
        const returned = self.returning[self.turn];
        self.returning[self.turn] = echo;
        self.turn = (self.turn + 1) % FEEDBACK_LATENCY;
        self.buffer[self.write] = .{
            input[0] + returned[0] * self.feedback,
            input[1] + returned[1] * self.feedback,
        };
        self.write += 1;
        if (self.write == n) self.write = 0;
        return echo;
    }
};

/// Sidechain ducking: down to `1 - depth` over `onset`, back to 1 over
/// `attack`. One gain envelope for the whole bus.
pub const Duck = struct {
    gain: f32 = 1,
    stage: enum { idle, down, up } = .idle,
    from: f32 = 1,
    floor: f32 = 1,
    position: u32 = 0,
    down: u32 = 1,
    up: u32 = 1,

    pub fn trigger(self: *Duck, depth: f32, onset: f32, attack: f32, sr: f32) void {
        self.from = self.gain;
        self.floor = @min(1 - depth, self.gain);
        self.down = @max(@as(u32, @intFromFloat(onset * sr)), 1);
        self.up = @max(@as(u32, @intFromFloat(attack * sr)), 1);
        self.position = 0;
        self.stage = .down;
    }

    /// The gain of the next frame.
    pub fn tick(self: *Duck) f32 {
        switch (self.stage) {
            .down => {
                self.position += 1;
                const x = @as(f32, @floatFromInt(self.position)) / @as(f32, @floatFromInt(self.down));
                self.gain = self.from + (self.floor - self.from) * @min(x, 1);
                if (self.position >= self.down) {
                    self.stage = .up;
                    self.position = 0;
                }
            },
            .up => {
                self.position += 1;
                const x = @as(f32, @floatFromInt(self.position)) / @as(f32, @floatFromInt(self.up));
                self.gain = self.floor + (1 - self.floor) * @min(x, 1);
                if (self.position >= self.up) {
                    self.stage = .idle;
                    self.gain = 1;
                }
            },
            .idle => {},
        }
        return self.gain;
    }
};

/// What the events of a song send to one bus. A bus allocates only the
/// effects some event feeds.
pub const Needs = struct {
    delay: bool = false,
    room: bool = false,
};

/// What one bus will hold, worked out from its states and its events before
/// anything is allocated.
pub const Plan = struct {
    sr: f32,
    initial: format.BusState,
    /// This bus's change records, in time order, in the song's bytes.
    changes: []const u8,
    /// Frames of the delay line, fit to the longest delay time of the song;
    /// 0 when no event sends to the delay.
    delay_frames: usize = 0,
    /// The distinct room settings among the states; none when no event
    /// sends to the room.
    rooms: [MAX_ROOMS]format.RoomConfig = undefined,
    room_count: usize = 0,

    pub fn init(
        initial: format.BusState,
        changes: []const u8,
        needs: Needs,
        sr: f32,
    ) error{TooManyRooms}!Plan {
        var plan: Plan = .{ .sr = sr, .initial = initial, .changes = changes };
        const change_count = changes.len / format.BUS_CHANGE_SIZE;
        if (needs.delay) {
            var longest = initial.delay_time;
            for (0..change_count) |i| {
                longest = @max(longest, format.busChangeAt(changes, i).state.delay_time);
            }
            plan.delay_frames = DelayLine.framesFor(longest, sr);
        }
        if (needs.room) {
            for (0..change_count + 1) |i| {
                const config = if (i == 0) initial.room else format.busChangeAt(changes, i - 1).state.room;
                if (room_mod.indexOf(plan.rooms[0..plan.room_count], config) != null) continue;
                if (plan.room_count == MAX_ROOMS) return error.TooManyRooms;
                plan.rooms[plan.room_count] = config;
                plan.room_count += 1;
            }
        }
        return plan;
    }

    /// An upper bound, within a few bytes per buffer, of what `Bus.init`
    /// takes from its allocator for this plan.
    pub fn bytes(self: *const Plan) usize {
        var total = layout.bytes(Frame, self.delay_frames) + layout.bytes(Room, self.room_count);
        for (self.rooms[0..self.room_count]) |config| total += Room.bytes(config, self.sr);
        return total;
    }
};

/// A voice's sends into its bus.
pub const Sends = struct {
    delay: f32,
    room: f32,
};

pub const Bus = struct {
    sr: f32,
    initial: format.BusState,
    changes: []const u8,
    cursor: u32 = 0,
    /// Loop frame of the next change; past any frame when there is none.
    next_change: u32 = no_change,

    delay: ?DelayLine = null,
    /// One room per distinct room setting of this bus. All of them keep
    /// ringing; the sends go to `room` and, during a crossfade, `previous`.
    rooms: []Room = &.{},
    room: usize = 0,
    previous: ?usize = null,
    crossfade: f32 = 1,
    crossfade_step: f32 = 0,
    duck: Duck = .{},

    // The frame being mixed.
    dry: Frame = silence,
    delay_in: Frame = silence,
    room_in: Frame = silence,

    const no_change = std.math.maxInt(u32);

    /// Builds the planned bus in its state at the start of the loop. It
    /// takes at most `plan.bytes()` from `arena` and never frees: the caller
    /// frees the memory behind `arena` as a whole. `prepared` holds the
    /// impulse of every room of the plan and must outlive the bus; without
    /// one of them the bus fails with `RoomNotPrepared`.
    pub fn init(
        arena: std.mem.Allocator,
        plan: *const Plan,
        prepared: *const RoomSet,
    ) error{ OutOfMemory, RoomNotPrepared }!Bus {
        var bus: Bus = .{ .sr = plan.sr, .initial = plan.initial, .changes = plan.changes };
        if (plan.delay_frames != 0) {
            bus.delay = .{ .buffer = try zeroed(arena, plan.delay_frames) };
        }
        if (plan.room_count != 0) {
            bus.rooms = try arena.alloc(Room, plan.room_count);
            for (bus.rooms, plan.rooms[0..plan.room_count]) |*room, config| {
                const impulse = prepared.find(config) orelse return error.RoomNotPrepared;
                room.* = try Room.init(arena, config, impulse, plan.sr);
            }
        }
        bus.apply(plan.initial, .snap);
        bus.seekChange(0);
        return bus;
    }

    fn seekChange(self: *Bus, index: u32) void {
        self.cursor = index;
        self.next_change = if (index * format.BUS_CHANGE_SIZE < self.changes.len)
            format.busChangeAt(self.changes, index).frame
        else
            no_change;
    }

    fn apply(self: *Bus, state: format.BusState, how: enum { snap, glide }) void {
        if (self.delay) |*delay| switch (how) {
            .snap => delay.snap(state.delay_time, state.delay_feedback, self.sr),
            .glide => delay.set(state.delay_time, state.delay_feedback, self.sr),
        };
        if (self.rooms.len == 0) return;
        // The plan holds a room for every state, so the lookup cannot miss.
        const next = indexOfRoom(self.rooms, state.room) orelse self.room;
        if (how == .glide and next != self.room) {
            self.previous = self.room;
            self.crossfade = 0;
            self.crossfade_step = 1 / (ROOM_CROSSFADE * self.sr);
        } else if (how == .snap) {
            self.previous = null;
            self.crossfade = 1;
            self.crossfade_step = 0;
        }
        self.room = next;
    }

    /// Applies the changes due at `frame` of the loop. Call once per frame,
    /// before the voices are mixed in.
    pub fn runChanges(self: *Bus, frame: u32) void {
        while (self.next_change <= frame) {
            self.apply(format.busChangeAt(self.changes, self.cursor).state, .glide);
            self.seekChange(self.cursor + 1);
        }
    }

    /// The loop wrapped: back to the state at t = 0, gliding there as a
    /// change does, and the changes start over. The duck keeps its place.
    pub fn rewind(self: *Bus) void {
        self.apply(self.initial, .glide);
        self.seekChange(0);
    }

    pub fn trigger(self: *Bus, duck: format.Duck) void {
        self.duck.trigger(duck.depth, duck.onset, duck.attack, self.sr);
    }

    /// Mixes one frame of a voice in.
    pub fn add(self: *Bus, frame: Frame, sends: Sends) void {
        const l = frame[0];
        const r = frame[1];
        self.dry[0] += l;
        self.dry[1] += r;
        self.room_in[0] += l * sends.room;
        self.room_in[1] += r * sends.room;
        self.delay_in[0] += l * sends.delay;
        self.delay_in[1] += r * sends.delay;
    }

    /// Finishes the frame: the dry sum, the echo and the rooms,
    /// all under the duck gain. Clears the inputs for the next frame.
    pub fn tick(self: *Bus) Frame {
        const gain = self.duck.tick();
        var out = self.dry;
        if (self.delay) |*delay| {
            const echo = delay.tick(self.delay_in);
            out[0] += echo[0];
            out[1] += echo[1];
        }
        // A room change crossfades the send, as in walzer: the new room
        // takes a rising share and the old one, still ringing, the rest.
        const x = self.crossfade;
        for (self.rooms, 0..) |*room, i| {
            const wet = room.tick(if (i == self.room)
                .{ self.room_in[0] * x, self.room_in[1] * x }
            else if (self.previous == i)
                .{ self.room_in[0] * (1 - x), self.room_in[1] * (1 - x) }
            else
                silence);
            out[0] += wet[0];
            out[1] += wet[1];
        }
        if (self.crossfade_step != 0) {
            self.crossfade = @min(self.crossfade + self.crossfade_step, 1);
            if (self.crossfade >= 1) {
                self.crossfade_step = 0;
                self.previous = null;
            }
        }
        self.dry = silence;
        self.delay_in = silence;
        self.room_in = silence;
        return .{ out[0] * gain, out[1] * gain };
    }
};

fn zeroed(arena: std.mem.Allocator, frames: usize) error{OutOfMemory}![]Frame {
    const buffer = try arena.alloc(Frame, frames);
    @memset(buffer, silence);
    return buffer;
}

fn indexOfRoom(rooms: []const Room, config: format.RoomConfig) ?usize {
    for (rooms, 0..) |room, i| if (room.config.eql(config)) return i;
    return null;
}

const test_state: format.BusState = .{
    .delay_time = 0.25,
    .delay_feedback = 0.5,
    .room = .{ .size = 1.8, .lowpass = 15000, .damping = 1000, .predelay = 0, .fade = 0, .seed = 1 },
};

test "a duck dips over its onset and recovers over its attack" {
    var duck: Duck = .{};
    try std.testing.expectEqual(@as(f32, 1), duck.tick());
    // Depth 0.8, onset 100 frames, recovery 1000 frames at 1 kHz.
    duck.trigger(0.8, 0.1, 1, 1000);
    for (0..50) |_| _ = duck.tick();
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), duck.gain, 0.001);
    for (0..50) |_| _ = duck.tick();
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), duck.gain, 0.001);
    for (0..500) |_| _ = duck.tick();
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), duck.gain, 0.001);
    for (0..500) |_| _ = duck.tick();
    try std.testing.expectEqual(@as(f32, 1), duck.tick());
}

test "a second trigger never lifts a ducked bus" {
    var duck: Duck = .{};
    duck.trigger(0.8, 0, 1, 1000);
    _ = duck.tick();
    // A shallower trigger while the gain is 0.2 keeps the floor at 0.2.
    duck.trigger(0.1, 0, 1, 1000);
    try std.testing.expect(duck.tick() < 0.25);
}

test "the delay echoes after its time and repeats a block later" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sr: f32 = 1000;
    var line: DelayLine = .{ .buffer = try zeroed(arena.allocator(), DelayLine.framesFor(0.3, sr)) };
    line.snap(0.3, 0.5, sr);
    var out: [1000]f32 = undefined;
    for (&out, 0..) |*o, i| o.* = line.tick(if (i == 0) .{ 1, 1 } else silence)[0];
    try std.testing.expectEqual(@as(f32, 1), out[300]);
    // The second echo waits the delay again plus the feedback latency.
    try std.testing.expectEqual(@as(f32, 0.5), out[600 + FEEDBACK_LATENCY]);
    try std.testing.expectEqual(@as(f32, 0), out[600]);
}

test "a delay change glides over 50 ms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sr: f32 = 1000;
    var line: DelayLine = .{ .buffer = try zeroed(arena.allocator(), DelayLine.framesFor(0.4, sr)) };
    line.snap(0.2, 0.2, sr);
    line.set(0.4, 0.6, sr);
    for (0..25) |_| _ = line.tick(silence);
    try std.testing.expectApproxEqAbs(@as(f32, 300), line.time, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), line.feedback, 0.001);
    for (0..25) |_| _ = line.tick(silence);
    try std.testing.expectEqual(@as(f32, 400), line.time);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), line.feedback, 0.0001);
}

test "a bus allocates only the effects its events feed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prepared = try RoomSet.create(std.testing.allocator, &.{test_state.room}, 48000);
    defer prepared.destroy();
    const nothing = try Plan.init(test_state, &.{}, .{}, 48000);
    try std.testing.expectEqual(@as(usize, 0), nothing.bytes());
    const bare = try Bus.init(arena.allocator(), &nothing, prepared);
    try std.testing.expect(bare.delay == null);
    try std.testing.expectEqual(@as(usize, 0), bare.rooms.len);
    try std.testing.expectEqual(@as(usize, 0), arena.queryCapacity());

    const everything = try Plan.init(test_state, &.{}, .{ .delay = true, .room = true }, 48000);
    // The planned bytes are all the bus takes, and it uses nearly all of them.
    const memory = try arena.allocator().alignedAlloc(u8, .fromByteUnits(layout.alignment), everything.bytes());
    var fixed = std.heap.FixedBufferAllocator.init(memory);
    const full = try Bus.init(fixed.allocator(), &everything, prepared);
    try std.testing.expect(fixed.end_index > everything.bytes() - 512);
    // The delay buffer fits the song's 0.25 s, not a fixed maximum.
    try std.testing.expectEqual(@as(usize, 12004), full.delay.?.buffer.len);
    try std.testing.expectEqual(@as(usize, 1), full.rooms.len);
}

test "a bus cannot be built on rooms prepared for other settings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var other = test_state.room;
    other.size = 0.2;
    const prepared = try RoomSet.create(std.testing.allocator, &.{other}, 48000);
    defer prepared.destroy();
    const plan = try Plan.init(test_state, &.{}, .{ .room = true }, 48000);
    try std.testing.expectError(error.RoomNotPrepared, Bus.init(arena.allocator(), &plan, prepared));
}

test "the room send of a bus comes back as the room's impulse response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state = test_state;
    state.room.size = 0.2;
    state.room.predelay = 0.001;
    const prepared = try RoomSet.create(std.testing.allocator, &.{state.room}, 48000);
    defer prepared.destroy();
    const frames = room_mod.impulseFrames(state.room, 48000);
    const response: [2][]f32 = .{ try arena.allocator().alloc(f32, frames), try arena.allocator().alloc(f32, frames) };
    room_mod.synthesize(state.room, 48000, response);

    const plan = try Plan.init(state, &.{}, .{ .room = true }, 48000);
    var bus = try Bus.init(arena.allocator(), &plan, prepared);
    for (0..48 + frames) |i| {
        if (i == 0) bus.add(.{ 1, -1 }, .{ .delay = 0, .room = 0.5 });
        const out = bus.tick();
        const dry: Frame = if (i == 0) .{ 1, -1 } else silence;
        const wet: Frame = if (i < 48) silence else .{ 0.5 * response[0][i - 48], -0.5 * response[1][i - 48] };
        try std.testing.expectApproxEqAbs(dry[0] + wet[0], out[0], 1e-6);
        try std.testing.expectApproxEqAbs(dry[1] + wet[1], out[1], 1e-6);
    }
}
