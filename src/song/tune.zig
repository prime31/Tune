//! The song engine: loads a packed score, schedules its events onto voices,
//! mixes them through the song's buses and the master stage. It owns no
//! device, does no file I/O and has no JSON parser. The caller keeps the file
//! bytes alive for the life of the engine. The C ABI is in c_api.zig.
//!
//! Loading, resetting and bank changes allocate and free, so they belong to
//! the control thread and must not run while another thread renders. `render`
//! never allocates, locks or frees.
//!
//! A song's rooms are convolutions, and preparing their impulse responses is
//! the slow part of a load. `loadMusic` prepares them and keeps them with the
//! engine. To play one song on several engines, prepare once: load it on one,
//! take the rooms with `releaseRooms`, and give them to `loadMusicShared`.
const std = @import("std");
const dsp = @import("dsp.zig");
const format = @import("format.zig");
const master_stage = @import("master.zig");
const layout = @import("layout.zig");
const bus_mod = @import("bus.zig");
const room_mod = @import("room.zig");
const voice_mod = @import("voice.zig");

const bank_mod = @import("bank.zig");

pub const SampleBank = bank_mod.SampleBank;
pub const bankErrorText = bank_mod.errorText;
pub const RoomSet = room_mod.RoomSet;

const Voice = voice_mod.Voice;
const Bus = bus_mod.Bus;
const Master = master_stage.Master;
const MAX_TRACKS = format.MAX_TRACKS;

pub const Tune = struct {
    allocator: std.mem.Allocator,
    sample_rate: u32,
    // The PCM of the shared sample bank, set by setBank and kept across load
    // and reset.
    bank: format.Bank = .{},
    /// The loaded blob, or empty.
    data: []const u8 = &.{},
    tracks: []const u8 = &.{},
    events: []const u8 = &.{},
    ducks: []const u8 = &.{},
    assets: []const u8 = &.{},
    pcm: []const u8 = &.{},
    loop_frames: u32 = 1,
    tail_frames: u32 = 0,
    track_count: u16 = 0,
    event_count: u32 = 0,
    looping: bool = false,
    seed: u32 = 1,
    master: Master = .{},
    /// The song's buses, every buffer they use, its voice slots (as many as
    /// the song asks for) and their chorus lines, all in `song_memory`: one
    /// block, allocated when the song loads and freed when it goes.
    buses: []Bus = &.{},
    voices: []Voice = &.{},
    /// One run of `Chorus.memoryFrames` floats per voice slot; empty when no
    /// event of the song has a chorus.
    chorus_memory: []f32 = &.{},
    song_memory: []align(layout.alignment) u8 = &.{},
    /// The prepared impulse responses of the song's rooms, which its buses
    /// read: this engine's own, or borrowed from whoever shares them.
    rooms: ?*const RoomSet = null,
    owns_rooms: bool = false,
    pos: u32 = 0,
    pass: u32 = 0,
    event_cursor: u32 = 0,
    tail_elapsed: u32 = 0,
    finished: bool = false,
    stopped: bool = false,
    intensity: f32 = 0.7,
    intensity_target: std.atomic.Value(u32) = std.atomic.Value(u32).init(
        @as(u32, @bitCast(@as(f32, 0.7))),
    ),
    filter_lowpass_target: std.atomic.Value(u32) = std.atomic.Value(u32).init(
        @as(u32, @bitCast(@as(f32, 20000))),
    ),
    filter_highpass_target: std.atomic.Value(u32) = std.atomic.Value(u32).init(
        @as(u32, @bitCast(@as(f32, 0))),
    ),
    finished_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    track_gain: [MAX_TRACKS]f32 = std.mem.zeroes([MAX_TRACKS]f32),
    active: u32 = 0,
    next_seq: u64 = 1,
    last_error: format.Diagnostic = .{},

    /// The rate a packed song was rendered for, or null if the bytes are not
    /// a song of this version. A `Tune` must be created at this rate to load it.
    pub fn songSampleRate(bytes: []const u8) ?u32 {
        const h = format.parseHeader(bytes) orelse return null;
        return h.sample_rate;
    }

    pub fn create(sample_rate: u32) ?*Tune {
        return createIn(std.heap.page_allocator, sample_rate);
    }

    /// As `create`, with the allocator for the engine and its bus buffers.
    pub fn createIn(allocator: std.mem.Allocator, sample_rate: u32) ?*Tune {
        if (sample_rate < 8000 or sample_rate > 192000) return null;
        const tune = allocator.create(Tune) catch return null;
        tune.* = .{ .allocator = allocator, .sample_rate = sample_rate };
        return tune;
    }

    pub fn destroy(self: *Tune) void {
        const allocator = self.allocator;
        self.freeSong();
        allocator.destroy(self);
    }

    fn freeSong(self: *Tune) void {
        self.allocator.free(self.song_memory);
        if (self.owns_rooms) self.rooms.?.destroy();
    }

    pub fn setIntensity(self: *Tune, value: f32) void {
        if (!std.math.isFinite(value)) return;
        const target = dsp.clamp(value, 0, 1);
        self.intensity_target.store(@as(u32, @bitCast(target)), .release);
    }

    // A master low-pass and high-pass after the compressor. 20 kHz (or above
    // 40% of the sample rate) is an open low-pass; 0 Hz is an open high-pass.
    pub fn setFilter(self: *Tune, lowpass_hz: f32, highpass_hz: f32) void {
        if (!std.math.isFinite(lowpass_hz) or !std.math.isFinite(highpass_hz)) return;
        const nyquist = @as(f32, @floatFromInt(self.sample_rate)) * 0.5;
        const low = dsp.clamp(lowpass_hz, 0, nyquist);
        const high = dsp.clamp(highpass_hz, 0, nyquist);
        self.filter_lowpass_target.store(@as(u32, @bitCast(low)), .release);
        self.filter_highpass_target.store(@as(u32, @bitCast(high)), .release);
    }

    pub fn activeVoices(self: *const Tune) u32 {
        return self.active;
    }

    pub fn sampleRate(self: *const Tune) u32 {
        return self.sample_rate;
    }

    pub fn loopFrames(self: *const Tune) u32 {
        return self.loop_frames;
    }

    pub fn tailFrames(self: *const Tune) u32 {
        return self.tail_frames;
    }

    pub fn isLooping(self: *const Tune) bool {
        return self.looping;
    }

    /// Seconds of one pass, plus the tail for a one-shot.
    pub fn duration(self: *const Tune) f64 {
        var frames = self.loop_frames;
        if (!self.looping) frames += self.tail_frames;
        return @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(self.sample_rate));
    }

    pub fn busCount(self: *const Tune) usize {
        return self.buses.len;
    }

    /// Bytes held for this engine's play of the loaded song: its buses with
    /// their delay lines and the state of their rooms, the voice slots and
    /// their chorus lines.
    pub fn songMemory(self: *const Tune) usize {
        return self.song_memory.len;
    }

    /// Bytes of the song's prepared rooms, which every engine that shares
    /// them reads.
    pub fn roomMemory(self: *const Tune) usize {
        return if (self.rooms) |rooms| rooms.size() else 0;
    }

    /// True once a one-shot song and its tail have played out. Safe to read
    /// from any thread.
    pub fn isFinished(self: *const Tune) bool {
        return self.finished_flag.load(.acquire);
    }

    pub fn errorText(self: *const Tune) []const u8 {
        return self.last_error.text();
    }

    /// The same text, zero-terminated, for the C ABI.
    pub fn errorTextZ(self: *const Tune) [*:0]const u8 {
        return self.last_error.textZ();
    }

    pub fn setError(self: *Tune, message: []const u8) void {
        self.last_error.set(message);
    }

    // Frees the song's buffers and its own rooms, and returns every field
    // but the allocator, the rate and the bank to its initial value.
    fn clear(self: *Tune) void {
        const allocator = self.allocator;
        const rate = self.sample_rate;
        const bank = self.bank;
        self.freeSong();
        self.* = .{ .allocator = allocator, .sample_rate = rate, .bank = bank };
    }

    // Rebuild all scheduler, voice and effect state from the loaded blob.
    // The original file bytes must still be alive, as they must for the
    // lifetime of the engine. The prepared rooms are kept.
    pub fn reset(self: *Tune) bool {
        if (self.data.len == 0) {
            self.setError("no song loaded");
            return false;
        }
        return self.load(self.data, .current);
    }

    // A loaded song points into the file bytes and the bank. Changing the
    // bank under it would leave voices reading PCM that is gone, so a bank
    // change unloads the song first.
    fn unload(self: *Tune) void {
        self.clear();
        self.stopped = true;
    }

    /// Sets the shared sample bank, or clears it with null. Songs that carry
    /// only sample references read their PCM from it. The bank is borrowed:
    /// it must stay alive until it is replaced, cleared, or the engine is
    /// destroyed. Many engines may share one bank.
    pub fn setBank(self: *Tune, bank: ?*const SampleBank) void {
        self.unload();
        self.bank = if (bank) |b| b.view else .{};
    }

    /// Loads a packed song and prepares its rooms, which takes a few
    /// milliseconds per room. On failure the engine keeps what it had and
    /// `errorText` says why.
    pub fn loadMusic(self: *Tune, bytes: []const u8) bool {
        return self.load(bytes, .prepare);
    }

    /// Loads a packed song onto rooms prepared for it by another engine's
    /// `loadMusic` and handed over by `releaseRooms`. They are borrowed: they
    /// must stay alive until this engine loads another song or is destroyed.
    pub fn loadMusicShared(self: *Tune, bytes: []const u8, rooms: *const RoomSet) bool {
        return self.load(bytes, .{ .borrowed = rooms });
    }

    /// Hands the loaded song's prepared rooms to the caller, to share with
    /// other engines through `loadMusicShared`. This engine keeps playing on
    /// them, so the caller must destroy them (`RoomSet.destroy`) only after
    /// this and every other engine that uses them. Null if no song is loaded
    /// or its rooms are not this engine's.
    pub fn releaseRooms(self: *Tune) ?*const RoomSet {
        if (!self.owns_rooms) return null;
        self.owns_rooms = false;
        return self.rooms;
    }

    /// Where a load takes the song's prepared rooms from.
    const RoomSource = union(enum) {
        /// Make them, and own them.
        prepare,
        borrowed: *const RoomSet,
        /// The ones of the song that is loaded, when it is loaded again.
        current,
    };

    fn load(self: *Tune, bytes: []const u8, source: RoomSource) bool {
        const song = format.Song.open(bytes, self.bank, &self.last_error) orelse return false;
        const h = song.header;
        if (h.sample_rate != self.sample_rate) {
            self.last_error.print(
                "sample rate mismatch: file {d}, engine {d}",
                .{ h.sample_rate, self.sample_rate },
            );
            return false;
        }
        const plan = SongPlan.init(song) catch |err| {
            self.setError(loadErrorText(err));
            return false;
        };
        const rooms: *const RoomSet = switch (source) {
            .prepare => plan.prepareRooms(self.allocator) catch |err| {
                self.setError(loadErrorText(err));
                return false;
            },
            .borrowed => |rooms| rooms,
            .current => self.rooms.?,
        };
        const owned = switch (source) {
            .prepare => true,
            .borrowed => false,
            .current => self.owns_rooms,
        };
        const built = plan.build(self.allocator, rooms) catch |err| {
            if (source == .prepare) rooms.destroy();
            self.setError(loadErrorText(err));
            return false;
        };

        // The rooms of a song loaded again live on in the new load.
        if (source == .current) self.owns_rooms = false;
        self.clear();
        self.rooms = rooms;
        self.owns_rooms = owned;
        self.song_memory = built.memory;
        self.buses = built.buses;
        self.voices = built.voices;
        self.chorus_memory = built.chorus;
        self.data = bytes;
        self.tracks = song.tracks;
        self.events = song.events;
        self.ducks = song.ducks;
        self.assets = song.assets;
        self.pcm = song.pcm;
        self.loop_frames = h.loop_frames;
        self.tail_frames = h.tail_frames;
        self.track_count = h.track_count;
        self.event_count = h.event_count;
        self.looping = (h.flags & format.FLAG_LOOP) != 0;
        self.seed = h.seed;
        self.master.settings = .{
            .gain = h.master_gain,
            .dc_hz = h.master_dc,
            .ceiling_db = h.master_ceiling_db,
            .soft_limit = (h.flags & format.FLAG_SOFT_LIMIT) != 0,
            .compressor = (h.flags & format.FLAG_COMPRESSOR) != 0,
            .comp_threshold = h.comp_threshold,
            .comp_ratio = h.comp_ratio,
            .comp_knee = h.comp_knee,
            .comp_attack = h.comp_attack,
            .comp_release = h.comp_release,
            .comp_makeup = h.comp_makeup,
        };
        for (0..self.track_count) |i| {
            self.track_gain[i] = self.trackTarget(@intCast(i));
        }
        return true;
    }

    const LoadError = error{ OutOfMemory, TooManyRooms, RoomNotPrepared };

    fn loadErrorText(err: LoadError) []const u8 {
        return switch (err) {
            error.OutOfMemory => "out of memory for the song's buffers",
            error.TooManyRooms => "the song has more than 16 rooms, or more than 40 seconds of them",
            error.RoomNotPrepared => "the shared rooms were prepared for another song",
        };
    }

    const BuiltSong = struct {
        memory: []align(layout.alignment) u8,
        buses: []Bus,
        voices: []Voice,
        chorus: []f32,
    };

    /// What a song needs, worked out before anything is allocated: per bus
    /// the buffers its events feed and no others, the song's voice slots,
    /// and their chorus lines if any event has a chorus.
    const SongPlan = struct {
        sample_rate: u32,
        buses: [format.MAX_BUSES]bus_mod.Plan = undefined,
        bus_count: usize,
        voices: usize,
        chorus_frames: usize,

        fn init(song: format.Song) error{TooManyRooms}!SongPlan {
            const h = song.header;
            var needs: [format.MAX_BUSES]bus_mod.Needs = @splat(.{});
            var chorus = false;
            for (0..h.event_count) |i| {
                const e = song.event(i);
                if (!e.audible()) continue;
                const need = &needs[e.bus];
                need.delay = need.delay or e.delay_send > 0;
                need.room = need.room or e.room_send > 0;
                chorus = chorus or e.chorus > 0;
            }
            const sr: f32 = @floatFromInt(h.sample_rate);
            var plan: SongPlan = .{
                .sample_rate = h.sample_rate,
                .bus_count = h.bus_count,
                .voices = h.max_voices,
                .chorus_frames = if (chorus) @as(usize, h.max_voices) * voice_mod.Chorus.memoryFrames(sr) else 0,
            };
            for (plan.buses[0..h.bus_count], 0..) |*bus, i| {
                const record = song.bus(i);
                bus.* = try bus_mod.Plan.init(record.state, song.busChanges(record), needs[i], sr);
            }
            return plan;
        }

        // The impulse of every room of every bus, each distinct setting once.
        fn prepareRooms(self: *const SongPlan, allocator: std.mem.Allocator) RoomSet.Error!*const RoomSet {
            var configs: [format.MAX_BUSES * bus_mod.MAX_ROOMS]format.RoomConfig = undefined;
            var count: usize = 0;
            for (self.buses[0..self.bus_count]) |*bus| {
                for (bus.rooms[0..bus.room_count]) |config| {
                    configs[count] = config;
                    count += 1;
                }
            }
            return RoomSet.create(allocator, configs[0..count], self.sample_rate);
        }

        // Everything in one block of exactly the planned size.
        fn build(self: *const SongPlan, allocator: std.mem.Allocator, rooms: *const RoomSet) LoadError!BuiltSong {
            if (rooms.sample_rate != self.sample_rate) return error.RoomNotPrepared;
            var total = layout.bytes(Bus, self.bus_count);
            for (self.buses[0..self.bus_count]) |*bus| total += bus.bytes();
            total += layout.bytes(Voice, self.voices);
            total += layout.bytes(f32, self.chorus_frames);

            const memory = try allocator.alignedAlloc(u8, .fromByteUnits(layout.alignment), total);
            errdefer allocator.free(memory);
            var fixed = std.heap.FixedBufferAllocator.init(memory);
            const buses = try fixed.allocator().alloc(Bus, self.bus_count);
            for (buses, self.buses[0..self.bus_count]) |*bus, *plan| bus.* = try Bus.init(fixed.allocator(), plan, rooms);
            const voices = try fixed.allocator().alloc(Voice, self.voices);
            @memset(voices, .{});
            return .{
                .memory = memory,
                .buses = buses,
                .voices = voices,
                .chorus = try fixed.allocator().alloc(f32, self.chorus_frames),
            };
        }
    };

    // The chorus lines of one voice slot.
    fn chorusMemory(self: *const Tune, slot: usize) []f32 {
        const frames = self.chorus_memory.len / self.voices.len;
        return self.chorus_memory[slot * frames ..][0..frames];
    }

    pub fn render(self: *Tune, out: []f32) void {
        self.renderInternal(out, false);
    }

    pub fn renderAdd(self: *Tune, out: []f32) void {
        self.renderInternal(out, true);
    }

    fn renderInternal(self: *Tune, out: []f32, add: bool) void {
        if (out.len < 2) return;
        const frames = out.len / 2;
        var i: usize = 0;
        while (i < frames) {
            const n: usize = @min(@as(usize, 128), frames - i);
            self.renderChunk(out[i * 2 ..][0 .. n * 2], n, add);
            i += n;
        }
    }

    fn samples(self: *const Tune) voice_mod.Samples {
        return .{ .assets = self.assets, .pcm = self.pcm, .bank_pcm = self.bank.pcm };
    }

    fn renderChunk(self: *Tune, out: []f32, frames: usize, add: bool) void {
        const sr = @as(f32, @floatFromInt(self.sample_rate));
        const smooth = 1 - @exp(-1 / (0.02 * sr));
        self.intensity = @as(f32, @bitCast(self.intensity_target.load(.acquire)));
        const live = master_stage.LiveFilter.init(
            @as(f32, @bitCast(self.filter_lowpass_target.load(.acquire))),
            @as(f32, @bitCast(self.filter_highpass_target.load(.acquire))),
            smooth,
            sr,
        );
        const sample_tables = self.samples();
        for (0..frames) |i| {
            self.smoothTracks(smooth);
            if (!self.stopped and !self.finished) {
                for (self.buses) |*bus| bus.runChanges(self.pos);
                self.startDueEvents();
            }

            for (self.voices) |*voice| {
                if (!voice.active) continue;
                const sample = voice.render(sample_tables, sr);
                if (!voice.active) {
                    self.active -= 1;
                    continue;
                }
                const tg = if (voice.track < self.track_count)
                    self.track_gain[voice.track]
                else
                    0;
                self.buses[voice.bus].add(.{ sample[0] * tg, sample[1] * tg }, voice.sends);
            }

            // Each bus ducks its own sum; the master sees the sum of the buses.
            var mix: [2]f32 = .{ 0, 0 };
            for (self.buses) |*bus| {
                const frame = bus.tick();
                mix[0] += frame[0];
                mix[1] += frame[1];
            }
            const mixed = self.master.tick(mix, live, sr);
            if (add) {
                out[i * 2] += mixed[0];
                out[i * 2 + 1] += mixed[1];
            } else {
                out[i * 2] = mixed[0];
                out[i * 2 + 1] = mixed[1];
            }
            self.advance();
        }
    }

    fn smoothTracks(self: *Tune, smooth: f32) void {
        for (0..self.track_count) |i| {
            const target = self.trackTarget(@intCast(i));
            self.track_gain[i] += (target - self.track_gain[i]) * smooth;
        }
    }

    fn trackTarget(self: *const Tune, index: usize) f32 {
        const base = index * format.TRACK_SIZE;
        const threshold = format.readF32(self.tracks, base);
        const gain = format.readF32(self.tracks, base + 4);
        if (threshold <= 0) return gain;
        const x = dsp.clamp((self.intensity - threshold + 0.12) / 0.24, 0, 1);
        return gain * x * x * (3 - 2 * x);
    }

    fn startDueEvents(self: *Tune) void {
        while (self.event_cursor < self.event_count) {
            const event = format.eventAt(self.events, self.event_cursor);
            if (event.start > self.pos) break;
            if (event.start == self.pos) self.startEvent(event, self.event_cursor);
            self.event_cursor += 1;
        }
    }

    // An event triggers its ducks and closes the gate of every voice of its
    // cut group, on any track and bus, then starts a voice if it can be heard.
    fn startEvent(self: *Tune, event: format.Event, index: u32) void {
        for (0..event.duck_count) |i| {
            const duck = format.duckAt(self.ducks, event.first_duck + i);
            self.buses[duck.bus].trigger(duck);
        }
        if (event.cut != format.NO_CUT) {
            const sr: f32 = @floatFromInt(self.sample_rate);
            for (self.voices) |*voice| {
                if (voice.active and voice.cut == event.cut) voice.choke(sr);
            }
        }
        if (!event.audible()) return;

        var slot: usize = 0;
        var found = false;
        for (self.voices, 0..) |*voice, i| {
            if (!voice.active) {
                slot = i;
                found = true;
                break;
            }
        }
        if (!found) {
            var oldest = self.voices[0].seq;
            slot = 0;
            for (self.voices, 0..) |voice, i| {
                if (voice.seq < oldest) {
                    oldest = voice.seq;
                    slot = i;
                }
            }
            if (self.voices[slot].active) self.active -= 1;
        }
        // Walzer's voice seed: the score's seed mixed with the event's index.
        const seed = dsp.hash(self.seed, index + 1);
        self.voices[slot] = Voice.start(
            event,
            self.next_seq,
            seed,
            self.samples(),
            self.sample_rate,
            self.chorusMemory(slot),
        );
        self.next_seq += 1;
        self.active += 1;
    }

    fn advance(self: *Tune) void {
        if (self.finished) {
            self.tail_elapsed += 1;
            if (self.active == 0 and self.tail_elapsed >= self.tail_frames) {
                self.stopped = true;
                self.finished_flag.store(true, .release);
            }
            return;
        }
        self.pos += 1;
        if (self.pos >= self.loop_frames) {
            if (self.looping) {
                self.pos = 0;
                self.pass += 1;
                self.event_cursor = 0;
                for (self.buses) |*bus| bus.rewind();
            } else {
                self.pos = self.loop_frames;
                self.finished = true;
                self.tail_elapsed = 0;
            }
        }
    }
};

const testing = std.testing;
const test_song = @import("test_song.zig");
const TestSong = test_song.TestSong;
const ev = format.event_field;
const bf = format.bus_field;

fn testEngine() !*Tune {
    return Tune.createIn(testing.allocator, 48000) orelse error.OutOfMemory;
}

// The song must outlive the engine: the engine reads its bytes.
fn testLoad(song: *const TestSong) !*Tune {
    const t = try testEngine();
    errdefer t.destroy();
    if (!t.loadMusic(song.blob())) {
        std.debug.print("load failed: {s}\n", .{t.errorText()});
        return error.LoadFailed;
    }
    return t;
}

fn peakOf(samples: []const f32) f32 {
    var peak: f32 = 0;
    for (samples) |s| peak = @max(peak, @abs(s));
    return peak;
}

test "a new engine is not finished" {
    const t = try testEngine();
    defer t.destroy();
    try testing.expect(!t.isFinished());
}

test "finishing publishes the atomic flag" {
    const t = try testEngine();
    defer t.destroy();
    t.finished = true;
    t.tail_frames = 0;
    t.active = 0;
    t.advance();
    try testing.expect(t.stopped);
    try testing.expect(t.isFinished());
}

test "a file of the previous version is rejected" {
    var song = TestSong.init(.{});
    test_song.putU16(song.header(), 4, format.VERSION - 1);
    const t = try testEngine();
    defer t.destroy();
    try testing.expect(!t.loadMusic(song.blob()));
    try testing.expectEqualStrings("not a tune v9 file", t.errorText());
}

test "a song reads its sample from a shared bank" {
    const bank = try test_song.bank();
    defer bank.destroy();
    const song = TestSong.init(.{ .in_bank = true });
    const t = try testEngine();
    defer t.destroy();
    t.setBank(bank);
    try testing.expect(t.loadMusic(song.blob()));
    var out: [128]f32 = @splat(0);
    t.render(&out);
    try testing.expect(peakOf(&out) > 0.1);
}

test "a song plays from a Vorbis bank, and two engines share it" {
    const bank = try SampleBank.create(testing.allocator, test_song.vorbis_bank_file);
    defer bank.destroy();
    var out: [2][9600]f32 = undefined;
    for (&out) |*o| {
        const t = try testEngine();
        defer t.destroy();
        t.setBank(bank);
        try testing.expect(t.loadMusic(test_song.vorbis_song));
        t.setIntensity(1);
        t.render(o);
    }
    // The kick lands on the first frame.
    try testing.expect(peakOf(&out[0]) > 0.1);
    try testing.expectEqualSlices(f32, &out[0], &out[1]);
}

fn roomSong() TestSong {
    var song = TestSong.init(.{});
    const bus = song.bus(0);
    test_song.putF32(bus, bf.room_size, 5);
    test_song.putF32(bus, bf.room_lowpass, 8000);
    test_song.putF32(bus, bf.room_damping, 900);
    test_song.putF32(bus, bf.room_predelay, 0.01);
    test_song.putF32(song.event(0), ev.gain, 3); // so the tail is measurable
    test_song.putF32(song.event(0), ev.room_send, 1);
    return song;
}

test "a room fade softens the start of the tail" {
    const fast = roomSong();
    var faded = roomSong();
    test_song.putF32(faded.bus(0), bf.room_fade, 0.2);
    const a = try testLoad(&fast);
    defer a.destroy();
    const b = try testLoad(&faded);
    defer b.destroy();
    var out_a: [24000]f32 = @splat(0);
    var out_b: [24000]f32 = @splat(0);
    a.render(&out_a);
    b.render(&out_b);
    var early_a: f64 = 0;
    var early_b: f64 = 0;
    for (out_a[4800..14400]) |v| early_a += v * v;
    for (out_b[4800..14400]) |v| early_b += v * v;
    try testing.expect(early_b < early_a * 0.9);
}

test "a file with an unsupported filter type is rejected" {
    var song = TestSong.init(.{});
    song.event(0)[ev.filter_kind] = 2; // 24 dB cascade
    const t = try testEngine();
    defer t.destroy();
    try testing.expect(!t.loadMusic(song.blob()));
}

test "the room keeps ringing after the voice ends" {
    const song = roomSong();
    const t = try testLoad(&song);
    defer t.destroy();
    var out: [192000]f32 = @splat(0); // 2 s
    t.render(&out);
    // The sample is four frames long, so after 0.1 s only the room can sound.
    // Check that the tail exists at 0.5 s and is still there at 1.5 s.
    var early: f64 = 0;
    for (out[48000..67200]) |v| early += v * v;
    var late: f64 = 0;
    for (out[144000..163200]) |v| late += v * v;
    try testing.expect(@sqrt(early / 19200) > 0.00002);
    try testing.expect(@sqrt(late / 19200) > 0.0000002);
}

test "a looped sample keeps playing after its end" {
    var song = TestSong.init(.{});
    test_song.putF32(song.event(0), ev.loop_start, 0);
    test_song.putF32(song.event(0), ev.loop_end, 1);
    const t = try testLoad(&song);
    defer t.destroy();
    var out: [512]f32 = @splat(0);
    for (0..4) |_| t.render(&out);
    try testing.expect(t.active > 0);
}

test "sample speed changes what the voice reads" {
    const slow = TestSong.init(.{});
    var fast = TestSong.init(.{});
    test_song.putF32(fast.event(0), ev.speed, 2);
    const a = try testLoad(&slow);
    defer a.destroy();
    const b = try testLoad(&fast);
    defer b.destroy();
    var oa: [256]f32 = @splat(0);
    var ob: [256]f32 = @splat(0);
    a.render(&oa);
    b.render(&ob);
    try testing.expect(!std.mem.eql(f32, &oa, &ob));
}

test "triode changes the voice output" {
    const clean = TestSong.init(.{});
    var driven = TestSong.init(.{});
    test_song.putF32(driven.event(0), ev.triode, 4);
    const a = try testLoad(&clean);
    defer a.destroy();
    const b = try testLoad(&driven);
    defer b.destroy();
    var oa: [64]f32 = @splat(0);
    var ob: [64]f32 = @splat(0);
    a.render(&oa);
    b.render(&ob);
    try testing.expect(peakOf(&oa) > 0.01);
    try testing.expect(peakOf(&ob) > 0.01);
    try testing.expect(!std.mem.eql(f32, &oa, &ob));
}

test "a song that needs a bank fails without one" {
    const song = TestSong.init(.{ .in_bank = true });
    const t = try testEngine();
    defer t.destroy();
    try testing.expect(!t.loadMusic(song.blob()));
    try testing.expect(std.mem.indexOf(u8, t.errorText(), "sample bank") != null);
}

test "a stale bank fails the load" {
    var file = test_song.bankFile();
    test_song.putU32(&file, format.BANK_HEADER_SIZE + 20, 12345);
    const bank = try SampleBank.create(testing.allocator, &file);
    defer bank.destroy();
    const song = TestSong.init(.{ .in_bank = true });
    const t = try testEngine();
    defer t.destroy();
    t.setBank(bank);
    try testing.expect(!t.loadMusic(song.blob()));
    try testing.expect(std.mem.indexOf(u8, t.errorText(), "match") != null);
}

test "clearing the bank unloads the song" {
    const bank = try test_song.bank();
    defer bank.destroy();
    const song = TestSong.init(.{ .in_bank = true });
    const t = try testEngine();
    defer t.destroy();
    t.setBank(bank);
    try testing.expect(t.loadMusic(song.blob()));
    t.setBank(null);
    try testing.expectEqual(@as(usize, 0), t.songMemory());
    var out: [256]f32 = @splat(1);
    t.render(&out);
    for (out) |s| try testing.expectEqual(@as(f32, 0), s);
}

test "a banked song may not carry PCM" {
    const bank = try test_song.bank();
    defer bank.destroy();
    var song = TestSong.init(.{});
    test_song.putU16(song.header(), 22, format.FLAG_LOOP | format.FLAG_BANK);
    const t = try testEngine();
    defer t.destroy();
    t.setBank(bank);
    try testing.expect(!t.loadMusic(song.blob()));
    try testing.expect(std.mem.indexOf(u8, t.errorText(), "carries PCM") != null);
}

test "reset keeps the sample bank" {
    const bank = try test_song.bank();
    defer bank.destroy();
    const song = TestSong.init(.{ .in_bank = true });
    const t = try testEngine();
    defer t.destroy();
    t.setBank(bank);
    try testing.expect(t.loadMusic(song.blob()));
    try testing.expect(t.reset());
    var out: [128]f32 = @splat(0);
    t.render(&out);
    try testing.expect(peakOf(&out) > 0.1);
}

test "a failed load keeps the loaded song and its buses" {
    var good = TestSong.init(.{});
    test_song.putF32(good.event(0), ev.delay_send, 1);
    var bad = TestSong.init(.{});
    test_song.putU16(bad.event(0), ev.bus, 1); // the song has one bus
    const t = try testLoad(&good);
    defer t.destroy();
    const held = t.songMemory();
    try testing.expect(held > 0);
    try testing.expect(!t.loadMusic(bad.blob()));
    try testing.expect(std.mem.indexOf(u8, t.errorText(), "event 0") != null);
    try testing.expectEqual(held, t.songMemory());
    // Loading again replaces the buffers; the testing allocator sees a leak.
    try testing.expect(t.loadMusic(good.blob()));
    try testing.expect(t.reset());
}

test "a duck that names a missing bus is rejected" {
    var song = TestSong.init(.{ .ducks = 1 });
    song.trigger(0, 0, 0, .{ .bus = 1, .depth = 1, .attack = 0.1, .onset = 0 });
    const t = try testEngine();
    defer t.destroy();
    try testing.expect(!t.loadMusic(song.blob()));
    try testing.expect(std.mem.indexOf(u8, t.errorText(), "duck 0") != null);
}

test "a song gets the voice slots it asks for, up to 256" {
    var song = TestSong.init(.{});
    test_song.putU16(song.header(), 30, 200);
    const t = try testLoad(&song);
    defer t.destroy();
    try testing.expectEqual(@as(usize, 200), t.voices.len);

    test_song.putU16(song.header(), 30, 257);
    try testing.expect(!t.loadMusic(song.blob()));
}

test "bus buffers are sized from the song" {
    // Bus 0 gets a delay send and a 0.5 s delay after a change; bus 1 gets
    // a room send; bus 2 gets nothing.
    var song = TestSong.init(.{ .buses = 3, .events = 2, .changes = 1 });
    song.sine(0, 0, 69, 0.2, 0, 4800);
    test_song.putF32(song.event(0), ev.delay_send, 0.5);
    song.sine(1, 1, 69, 0.2, 0, 4800);
    test_song.putF32(song.event(1), ev.room_send, 0.5);
    song.giveChanges(0, 0, 1);
    test_song.putU32(song.change(0), format.change_field.frame, 100);
    test_song.putF32(song.change(0), format.change_field.state + bf.delay_time, 0.5);
    const t = try testLoad(&song);
    defer t.destroy();
    try testing.expectEqual(@as(usize, 3), t.busCount());
    try testing.expectEqual(@as(usize, 24004), t.buses[0].delay.?.buffer.len);
    try testing.expectEqual(@as(usize, 0), t.buses[0].rooms.len);
    try testing.expect(t.buses[1].delay == null);
    try testing.expectEqual(@as(usize, 1), t.buses[1].rooms.len);
    try testing.expect(t.buses[2].delay == null and t.buses[2].rooms.len == 0);
    // 24004 stereo delay frames, the state of one room, three bus records
    // and the song's voice slots.
    const room = room_mod.Room.bytes(t.buses[1].rooms[0].config, 48000);
    const expected = 24004 * 8 + room + t.voices.len * @sizeOf(Voice);
    try testing.expect(t.songMemory() > expected - 512);
    try testing.expect(t.songMemory() < expected + 3 * @sizeOf(Bus) + @sizeOf(room_mod.Room) + 512);
}

// Two held sines an octave apart. `which` picks the ones that sound; the
// second is on bus 1 and sends to that bus's delay.
fn twoBusSong(first: bool, second: bool, ducks: u32) TestSong {
    var song = TestSong.init(.{ .buses = 2, .events = 2 + ducks, .ducks = ducks });
    song.sine(0, 0, 57, if (first) 0.5 else 0, 0, 24000);
    song.sine(1, 1, 69, if (second) 0.5 else 0, 0, 24000);
    test_song.putF32(song.event(1), ev.delay_send, 0.5);
    test_song.putF32(song.bus(1), bf.delay_time, 0.01);
    return song;
}

test "two buses each carry their voices and the output is their sum" {
    const only_first = twoBusSong(true, false, 0);
    const only_second = twoBusSong(false, true, 0);
    const both = twoBusSong(true, true, 0);
    const a = try testLoad(&only_first);
    defer a.destroy();
    const b = try testLoad(&only_second);
    defer b.destroy();
    const c = try testLoad(&both);
    defer c.destroy();
    // The delay belongs to bus 1 alone.
    try testing.expect(c.buses[0].delay == null);
    try testing.expect(c.buses[1].delay != null);
    var oa: [9600]f32 = @splat(0);
    var ob: [9600]f32 = @splat(0);
    var oc: [9600]f32 = @splat(0);
    a.render(&oa);
    b.render(&ob);
    c.render(&oc);
    try testing.expect(peakOf(&oa) > 0.05);
    try testing.expect(peakOf(&ob) > 0.05);
    for (oa, ob, oc) |x, y, z| try testing.expectApproxEqAbs(x + y, z, 1e-5);
}

test "a duck silences its bus and leaves the other alone" {
    const only_first = twoBusSong(true, false, 0);
    var ducked = twoBusSong(true, true, 1);
    // Full depth at once, and a recovery far longer than the render.
    ducked.trigger(2, 0, 0, .{ .bus = 1, .depth = 1, .attack = 10, .onset = 0 });
    const a = try testLoad(&only_first);
    defer a.destroy();
    const d = try testLoad(&ducked);
    defer d.destroy();
    var oa: [960]f32 = @splat(0);
    var od: [960]f32 = @splat(0);
    a.render(&oa);
    d.render(&od);
    // The trigger itself takes no voice.
    try testing.expectEqual(@as(u32, 2), d.activeVoices());
    for (oa, od) |x, y| try testing.expectApproxEqAbs(x, y, 0.002);
}

// One held sine on bus 0 and a trigger at `at` that ducks bus 0.
fn duckSong(at: u32, duck: format.Duck) TestSong {
    var song = TestSong.init(.{ .events = 2, .ducks = 1 });
    song.sine(0, 0, 81, 0.5, 0, 48000);
    song.trigger(1, 0, at, duck);
    return song;
}

test "a duck dips the bus sum and recovers" {
    // At 0.1 s: down to 0.25 at once, back to 1 over 0.1 s.
    const song = duckSong(4800, .{ .bus = 0, .depth = 0.75, .attack = 0.1, .onset = 0 });
    const t = try testLoad(&song);
    defer t.destroy();
    var out: [24000]f32 = @splat(0); // 0.25 s
    t.render(&out);
    const before = peakOf(out[2 * 4000 .. 2 * 4800]);
    const dipped = peakOf(out[2 * 4801 .. 2 * 5000]);
    const half = peakOf(out[2 * 7100 .. 2 * 7300]);
    const after = peakOf(out[2 * 10000 .. 2 * 12000]);
    try testing.expect(before > 0.05);
    try testing.expect(dipped < before * 0.32);
    try testing.expect(half > before * 0.55 and half < before * 0.72);
    try testing.expectApproxEqAbs(before, after, before * 0.01);
    try testing.expectEqual(@as(f32, 1), t.buses[0].duck.gain);
}

test "a duck with an onset reaches its floor only after the onset" {
    // At 0.1 s: down to 0.2 over 50 ms, then a slow recovery.
    const song = duckSong(4800, .{ .bus = 0, .depth = 0.8, .attack = 5, .onset = 0.05 });
    const t = try testLoad(&song);
    defer t.destroy();
    var out: [2 * 4800]f32 = @splat(0);
    t.render(&out);
    try testing.expectEqual(@as(f32, 1), t.buses[0].duck.gain);
    // One frame in, the bus has barely moved.
    var frame: [2]f32 = .{ 0, 0 };
    t.render(&frame);
    try testing.expect(t.buses[0].duck.gain > 0.999);
    // Half-way through the onset it is half-way down.
    var half: [2 * 1199]f32 = @splat(0);
    t.render(&half);
    try testing.expectApproxEqAbs(@as(f32, 0.6), t.buses[0].duck.gain, 0.001);
    // At the end of the onset it is at the floor.
    var rest: [2 * 1200]f32 = @splat(0);
    t.render(&rest);
    try testing.expectApproxEqAbs(@as(f32, 0.2), t.buses[0].duck.gain, 0.001);
    const before = peakOf(out[2 * 4000 ..]);
    try testing.expect(peakOf(rest[2 * 1100 ..]) < before * 0.25);
}

// A looping song whose bus 0 delay changes at `frame` from the default
// 0.25 s and 0.5 feedback to 0.125 s and 0.9.
fn changeSong(frame: u32, loop_frames: u32) TestSong {
    var song = TestSong.init(.{ .changes = 1, .loop_frames = loop_frames });
    song.sine(0, 0, 69, 0.2, 0, 100);
    test_song.putF32(song.event(0), ev.delay_send, 1);
    song.giveChanges(0, 0, 1);
    const change = song.change(0);
    test_song.putU32(change, format.change_field.frame, frame);
    test_song.putF32(change, format.change_field.state + bf.delay_time, 0.125);
    test_song.putF32(change, format.change_field.state + bf.delay_feedback, 0.9);
    return song;
}

fn renderFrames(t: *Tune, frames: usize) void {
    var block: [256]f32 = undefined;
    var left = frames;
    while (left > 0) {
        const n: usize = @min(block.len / 2, left);
        t.render(block[0 .. n * 2]);
        left -= n;
    }
}

test "a bus change lands on its frame and glides" {
    const song = changeSong(1000, 48000);
    const t = try testLoad(&song);
    defer t.destroy();
    const delay = &t.buses[0].delay.?;
    // The line is as long as the longest delay of the song, not the newest.
    try testing.expectEqual(@as(usize, 12004), delay.buffer.len);
    renderFrames(t, 1000); // frames 0..999
    try testing.expectEqual(@as(f32, 0.5), delay.feedback_target);
    try testing.expectEqual(@as(f32, 12000), delay.time);
    renderFrames(t, 1); // frame 1000
    try testing.expectEqual(@as(f32, 0.9), delay.feedback_target);
    try testing.expectEqual(@as(f32, 6000), delay.target);
    try testing.expect(delay.time < 12000 and delay.time > 11990);
    // Half-way through the 50 ms glide, then at its end.
    renderFrames(t, 1199);
    try testing.expectApproxEqAbs(@as(f32, 9000), delay.time, 1);
    try testing.expectApproxEqAbs(@as(f32, 0.7), delay.feedback, 0.001);
    renderFrames(t, 1200);
    try testing.expectEqual(@as(f32, 6000), delay.time);
    try testing.expectApproxEqAbs(@as(f32, 0.9), delay.feedback, 0.0001);
}

test "bus changes start over when the loop wraps" {
    const song = changeSong(3000, 9600);
    const t = try testLoad(&song);
    defer t.destroy();
    const delay = &t.buses[0].delay.?;
    renderFrames(t, 9600); // the whole first pass
    try testing.expectEqual(@as(u32, 1), t.pass);
    // The wrap glides back to the state at t = 0 and rewinds the changes.
    try testing.expectEqual(@as(f32, 0.5), delay.feedback_target);
    try testing.expectEqual(@as(f32, 12000), delay.target);
    try testing.expectEqual(@as(u32, 0), t.buses[0].cursor);
    renderFrames(t, 3000);
    try testing.expectEqual(@as(f32, 0.5), delay.feedback_target);
    try testing.expectEqual(@as(f32, 12000), delay.time);
    renderFrames(t, 1);
    try testing.expectEqual(@as(f32, 0.9), delay.feedback_target);
}

test "a room change crossfades the sends to a second room" {
    var song = TestSong.init(.{ .changes = 1 });
    song.sine(0, 0, 69, 0.2, 0, 24000);
    test_song.putF32(song.event(0), ev.room_send, 1);
    song.giveChanges(0, 0, 1);
    test_song.putU32(song.change(0), format.change_field.frame, 1000);
    test_song.putF32(song.change(0), format.change_field.state + bf.room_size, 4);
    const t = try testLoad(&song);
    defer t.destroy();
    const bus = &t.buses[0];
    try testing.expectEqual(@as(usize, 2), bus.rooms.len);
    renderFrames(t, 1000);
    try testing.expectEqual(@as(usize, 0), bus.room);
    try testing.expect(bus.previous == null);
    renderFrames(t, 2401); // the change, and half of the 0.1 s crossfade
    try testing.expectEqual(@as(usize, 1), bus.room);
    try testing.expectEqual(@as(?usize, 0), bus.previous);
    try testing.expectApproxEqAbs(@as(f32, 0.5), bus.crossfade, 0.001);
    // Both rooms take their share of the send.
    try testing.expectEqual(@as(usize, 0), bus.rooms[0].idle);
    try testing.expectEqual(@as(usize, 0), bus.rooms[1].idle);
    renderFrames(t, 2400);
    try testing.expect(bus.previous == null);
    try testing.expectEqual(@as(f32, 1), bus.crossfade);
    // The old room gets nothing more and rings out.
    renderFrames(t, 100);
    try testing.expect(bus.rooms[0].idle >= 100);
    try testing.expectEqual(@as(usize, 0), bus.rooms[1].idle);
}

test "a room change makes no step in the output" {
    // A steady low sine into a short room, which a change swaps for a
    // longer one. The largest step between frames stays that of the sine
    // and the rooms' noise: a switch without the crossfade would jump.
    var song = TestSong.init(.{ .changes = 1 });
    song.sine(0, 0, 45, 0.5, 0, 48000);
    test_song.putF32(song.event(0), ev.room_send, 1);
    test_song.putF32(song.bus(0), bf.room_size, 0.3);
    song.giveChanges(0, 0, 1);
    test_song.putU32(song.change(0), format.change_field.frame, 20000);
    test_song.putF32(song.change(0), format.change_field.state + bf.room_size, 2);
    const t = try testLoad(&song);
    defer t.destroy();
    var out: [2 * 30000]f32 = undefined;
    t.render(&out);
    var before: f32 = 0;
    var across: f32 = 0;
    for (10001..30000) |i| {
        const step = @abs(out[2 * i] - out[2 * i - 2]);
        if (i < 20000) before = @max(before, step) else across = @max(across, step);
    }
    try testing.expect(before > 0);
    try testing.expect(across < before * 1.5);
}

test "two engines play one song on the same prepared rooms" {
    // Two buses with the same room setting, and a third with its own.
    var song = TestSong.init(.{ .buses = 3, .events = 3 });
    for (0..3) |i| {
        song.sine(i, @intCast(i), 57 + 4 * @as(f32, @floatFromInt(i)), 0.3, 0, 4800);
        test_song.putF32(song.event(i), ev.room_send, 0.8);
    }
    test_song.putU32(song.bus(2), bf.room_seed, 77);

    const first = try testLoad(&song);
    try testing.expect(first.roomMemory() > 0);
    const rooms = first.releaseRooms().?;
    defer rooms.destroy();
    defer first.destroy();
    try testing.expectEqual(@as(usize, 2), rooms.count);
    // They are handed over once.
    try testing.expect(first.releaseRooms() == null);

    const second = try testEngine();
    defer second.destroy();
    try testing.expect(second.loadMusicShared(song.blob(), rooms));
    try testing.expectEqual(first.roomMemory(), second.roomMemory());
    const impulse = first.buses[0].rooms[0].convolver.impulse;
    try testing.expectEqual(impulse, first.buses[1].rooms[0].convolver.impulse);
    try testing.expect(impulse != first.buses[2].rooms[0].convolver.impulse);
    try testing.expectEqual(impulse, second.buses[0].rooms[0].convolver.impulse);
    // Each has its own state.
    try testing.expect(first.buses[0].rooms[0].convolver.window[0] != second.buses[0].rooms[0].convolver.window[0]);

    var a: [9600]f32 = undefined;
    var b: [9600]f32 = undefined;
    first.render(&a);
    second.render(&b);
    try testing.expectEqualSlices(f32, &a, &b);

    // A reset keeps the rooms, and whose they are.
    try testing.expect(second.reset());
    try testing.expectEqual(impulse, second.buses[0].rooms[0].convolver.impulse);
    try testing.expect(!second.owns_rooms);
    second.render(&b);
    try testing.expectEqualSlices(f32, &a, &b);
}

test "a song does not load on rooms prepared for another" {
    var song = TestSong.init(.{});
    test_song.putF32(song.event(0), ev.room_send, 1);
    const first = try testLoad(&song);
    const rooms = first.releaseRooms().?;
    defer rooms.destroy();
    defer first.destroy();

    test_song.putF32(song.bus(0), bf.room_size, 0.5);
    const second = try testEngine();
    defer second.destroy();
    try testing.expect(!second.loadMusicShared(song.blob(), rooms));
    try testing.expect(std.mem.indexOf(u8, second.errorText(), "another song") != null);
}

test "an engine prepares its own rooms once and keeps them across a reset" {
    var song = TestSong.init(.{});
    test_song.putF32(song.event(0), ev.room_send, 1);
    const t = try testLoad(&song);
    defer t.destroy();
    const rooms = t.rooms.?;
    try testing.expect(t.owns_rooms);
    try testing.expect(t.reset());
    try testing.expectEqual(rooms, t.rooms.?);
    try testing.expect(t.owns_rooms);
    // A song without a room send prepares none, and frees the old ones.
    test_song.putF32(song.event(0), ev.room_send, 0);
    try testing.expect(t.loadMusic(song.blob()));
    try testing.expectEqual(@as(usize, 0), t.rooms.?.count);
}

test "a bus change out of order is rejected" {
    var song = TestSong.init(.{ .changes = 2 });
    song.giveChanges(0, 0, 2);
    test_song.putU32(song.change(0), format.change_field.frame, 2000);
    test_song.putU32(song.change(1), format.change_field.frame, 1000);
    const t = try testEngine();
    defer t.destroy();
    try testing.expect(!t.loadMusic(song.blob()));
    try testing.expect(std.mem.indexOf(u8, t.errorText(), "bus 0 change 1") != null);
}

test "a supersaw starts its oscillators at seeded phases" {
    var song = TestSong.init(.{});
    song.sine(0, 0, 57, 0.5, 0, 24000);
    song.event(0)[ev.kind] = format.KIND_SUPERSAW;
    song.event(0)[ev.unison] = 7;
    test_song.putF32(song.event(0), ev.detune, 0.3);
    const a = try testLoad(&song);
    defer a.destroy();
    const b = try testLoad(&song);
    defer b.destroy();
    var oa: [2]f32 = .{ 0, 0 };
    a.render(&oa);
    // Seven different phases, not one stack at zero.
    const phases = a.voices[0].source.oscillators.phases[0..7];
    for (phases[1..]) |p| try testing.expect(p != phases[0]);
    // The same song gives the same phases, on every engine and every pass.
    var ob: [2]f32 = .{ 0, 0 };
    b.render(&ob);
    try testing.expectEqualSlices(f32, &oa, &ob);
    var other = song;
    test_song.putU32(other.header(), 116, 2); // another score seed
    const c = try testLoad(&other);
    defer c.destroy();
    var oc: [2]f32 = .{ 0, 0 };
    c.render(&oc);
    try testing.expect(c.voices[0].source.oscillators.phases[0] != phases[0]);
}

test "an event closes the gate of its cut group on every bus, audible or not" {
    // Two held notes in groups 1 and 2, then a silent event of group 1 on
    // another bus.
    var song = TestSong.init(.{ .buses = 2, .events = 3 });
    song.sine(0, 0, 57, 0.5, 0, 24000);
    test_song.putU16(song.event(0), ev.cut, 1);
    song.sine(1, 0, 69, 0.5, 0, 24000);
    test_song.putU16(song.event(1), ev.cut, 2);
    song.sine(2, 1, 60, 0, 4800, 1);
    test_song.putU16(song.event(2), ev.cut, 1);
    const t = try testLoad(&song);
    defer t.destroy();
    var out: [9600]f32 = @splat(0);
    t.render(&out);
    try testing.expectEqual(@as(u32, 2), t.activeVoices());
    // The events have no release, so the choked voice ends on the spot.
    t.render(out[0..4]);
    try testing.expectEqual(@as(u32, 1), t.activeVoices());
    try testing.expectEqual(@as(u16, 2), t.voices[1].cut);
    try testing.expect(t.voices[1].active and !t.voices[0].active);
}

test "chorus lines are allocated for every voice slot only when an event has a chorus" {
    var song = TestSong.init(.{});
    song.sine(0, 0, 57, 0.5, 0, 24000);
    const dry = try testLoad(&song);
    defer dry.destroy();
    try testing.expectEqual(@as(usize, 0), dry.chorus_memory.len);
    try testing.expectEqual(@as(usize, 0), dry.chorusMemory(3).len);

    test_song.putF32(song.event(0), ev.chorus, 0.5);
    const wet = try testLoad(&song);
    defer wet.destroy();
    // The test song allows 8 voices: two lines of 1024 frames each.
    try testing.expectEqual(@as(usize, 8 * 2048), wet.chorus_memory.len);
    try testing.expectEqual(dry.songMemory() + 8 * 2048 * @sizeOf(f32), wet.songMemory());
    try testing.expect(wet.chorusMemory(0).ptr != wet.chorusMemory(1).ptr);
    var out: [2]f32 = .{ 0, 0 };
    dry.render(&out);
    wet.render(&out);
    try testing.expect(dry.voices[0].chorus == null);
    try testing.expect(wet.voices[0].chorus != null);
}

test "a file with a field of the new controls out of range is rejected" {
    const t = try testEngine();
    defer t.destroy();
    var curve = TestSong.init(.{});
    curve.event(0)[ev.distort_curve] = format.DISTORT_CURVES;
    try testing.expect(!t.loadMusic(curve.blob()));
    try testing.expect(std.mem.indexOf(u8, t.errorText(), "event 0") != null);
    var kind = TestSong.init(.{});
    kind.event(0)[ev.kind] = format.KIND_WHITE + 1;
    try testing.expect(!t.loadMusic(kind.blob()));
    var width = TestSong.init(.{});
    test_song.putF32(width.event(0), ev.pulse_width, 1.5);
    try testing.expect(!t.loadMusic(width.blob()));
}
