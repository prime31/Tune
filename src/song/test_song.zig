//! Builds small songs and banks in memory for the tests. Each
//! record starts valid; a test then pokes the fields it is about.
const std = @import("std");
const format = @import("format.zig");
const SampleBank = @import("bank.zig").SampleBank;

const ev = format.event_field;
const bf = format.bus_field;

/// One sample of 4 mono frames: 0, 16384, -16384, 0.
pub const pcm = [8]u8{ 0, 0, 0x00, 0x40, 0x00, 0xC0, 0, 0 };

pub fn putU16(bytes: []u8, at: usize, v: u16) void {
    bytes[at] = @truncate(v);
    bytes[at + 1] = @truncate(v >> 8);
}

pub fn putU32(bytes: []u8, at: usize, v: u32) void {
    bytes[at] = @truncate(v);
    bytes[at + 1] = @truncate(v >> 8);
    bytes[at + 2] = @truncate(v >> 16);
    bytes[at + 3] = @truncate(v >> 24);
}

pub fn putF32(bytes: []u8, at: usize, v: f32) void {
    putU32(bytes, at, @bitCast(v));
}

fn contentId(bytes: []const u8) u32 {
    var h: u32 = 2166136261;
    for (bytes) |b| {
        h ^= b;
        h *%= 16777619;
    }
    return h;
}

/// The smoke song packed with `--bank`, and its bank: three Vorbis samples
/// (two 48 kHz stereo, one 44.1 kHz mono) that decode to 167,534 PCM bytes.
/// tests/fixtures/bank/, made by tools/tunepack.mjs.
pub const vorbis_song = @embedFile("fixture_bank_tune");
pub const vorbis_bank_file = @embedFile("fixture_bank_tunebank");
pub const vorbis_bank_pcm_bytes = 167_534;

/// The bytes of a bank file that holds `pcm` as its only sample, stored as
/// PCM16.
pub fn bankFile() [72]u8 {
    var out: [72]u8 = @splat(0);
    @memcpy(out[0..4], "TUNB");
    putU16(&out, 4, format.BANK_VERSION);
    putU16(&out, 6, @intCast(format.BANK_HEADER_SIZE));
    putU32(&out, 8, 1);
    putU32(&out, 12, @intCast(format.BANK_HEADER_SIZE));
    putU32(&out, 16, format.BANK_HEADER_SIZE + format.BANK_ASSET_SIZE);
    putU32(&out, 20, pcm.len);
    putU32(&out, 24, out.len);
    const record = format.BANK_HEADER_SIZE;
    putU32(&out, record, 48000);
    putU32(&out, record + 4, 4);
    putU16(&out, record + 8, 1);
    out[record + 10] = format.CODEC_PCM16;
    putU32(&out, record + 12, 0);
    putU32(&out, record + 16, pcm.len);
    putU32(&out, record + 20, contentId(&pcm));
    putU32(&out, record + 24, 0);
    putU32(&out, record + 28, pcm.len);
    @memcpy(out[format.BANK_HEADER_SIZE + format.BANK_ASSET_SIZE ..], &pcm);
    return out;
}

/// The bank of `bankFile`, loaded. Destroy it after the engines that use it.
pub fn bank() !*SampleBank {
    return SampleBank.create(std.testing.allocator, &bankFile());
}

pub const Options = struct {
    buses: u16 = 1,
    events: u32 = 1,
    /// Bus changes and ducks in the whole song. A test assigns them to
    /// buses and events itself.
    changes: u32 = 0,
    ducks: u32 = 0,
    in_bank: bool = false,
    looping: bool = true,
    loop_frames: u32 = 48000,
};

/// A 48 kHz song with one track at gain 1, a master at gain 1 with no DC
/// filter, compressor or soft limiter, and one 4-frame sample. Every event
/// starts as that sample played once at frame 0 on bus 0; every bus starts
/// with the packer's defaults and no room fade.
pub const TestSong = struct {
    bytes: [8192]u8 = @splat(0),
    len: usize = 0,
    bus_offset: usize = 0,
    change_offset: usize = 0,
    duck_offset: usize = 0,
    event_offset: usize = 0,

    pub fn init(options: Options) TestSong {
        var song: TestSong = .{};
        const track_offset = format.HEADER_SIZE;
        song.bus_offset = track_offset + format.TRACK_SIZE;
        song.change_offset = song.bus_offset + options.buses * format.BUS_SIZE;
        song.duck_offset = song.change_offset + options.changes * format.BUS_CHANGE_SIZE;
        song.event_offset = song.duck_offset + options.ducks * format.DUCK_SIZE;
        const asset_offset = song.event_offset + options.events * format.EVENT_SIZE;
        const pcm_offset = asset_offset + format.ASSET_SIZE;
        const pcm_bytes: u32 = if (options.in_bank) 0 else pcm.len;
        song.len = pcm_offset + pcm_bytes;
        std.debug.assert(song.len <= song.bytes.len);

        const out = &song.bytes;
        @memcpy(out[0..4], "TUNE");
        putU16(out, 4, format.VERSION);
        putU16(out, 6, @intCast(format.HEADER_SIZE));
        putU32(out, 8, 48000);
        putU32(out, 12, options.loop_frames);
        putU16(out, 20, 1);
        putU16(out, 22, (if (options.looping) format.FLAG_LOOP else 0) |
            (if (options.in_bank) format.FLAG_BANK else 0));
        putU32(out, 24, options.events);
        putU16(out, 28, 1);
        putU16(out, 30, 8);
        putU32(out, 32, @intCast(pcm_offset));
        putU32(out, 36, pcm_bytes);
        putU32(out, 40, @intCast(track_offset));
        putU32(out, 44, @intCast(song.event_offset));
        putU32(out, 48, @intCast(asset_offset));
        putU32(out, 52, @intCast(song.len));
        putF32(out, 56, 1); // master gain
        putU16(out, 92, options.buses);
        putU32(out, 96, @intCast(song.bus_offset));
        putU32(out, 100, options.changes);
        putU32(out, 104, @intCast(song.change_offset));
        putU32(out, 108, options.ducks);
        putU32(out, 112, @intCast(song.duck_offset));
        putU32(out, 116, 1); // seed
        putF32(out, track_offset + 4, 1); // track gain

        for (0..options.buses) |i| writeBusState(song.bus(i));
        for (0..options.changes) |i| writeBusState(song.change(i)[format.change_field.state..]);
        for (0..options.events) |i| {
            const e = song.event(i);
            putU32(e, ev.dur, 48000);
            e[ev.kind] = format.KIND_SAMPLE;
            putF32(e, ev.note, -1);
            putF32(e, ev.gain, 1);
            // No attack or decay, so the 4-frame sample plays at full level.
            for ([_]usize{ ev.sustain, ev.lp_sustain, ev.fm_sustain, ev.pitch_sustain }) |at| putF32(e, at, 1);
            putF32(e, ev.root, 48);
            putF32(e, ev.speed, 1);
            putF32(e, ev.end, 1);
            e[ev.unison] = 1;
            putF32(e, ev.fm_ratio, 1);
            putF32(e, ev.postgain, 1);
            putF32(e, ev.pulse_width, 0.5);
            putF32(e, ev.lp_resonance, 1);
            putF32(e, ev.distort_gain, 1);
            putF32(e, ev.krush_cutoff, 1000);
        }

        const a = out[asset_offset..];
        putU32(a, 0, 48000);
        putU32(a, 4, 4);
        putU16(a, 8, 1);
        a[10] = if (options.in_bank) format.ASSET_IN_BANK else 0;
        putU32(a, 12, 0);
        putU32(a, 16, pcm.len);
        putU32(a, 20, contentId(&pcm));
        if (!options.in_bank) @memcpy(out[pcm_offset..song.len], &pcm);
        return song;
    }

    fn writeBusState(state: []u8) void {
        putF32(state, bf.delay_time, 0.25);
        putF32(state, bf.delay_feedback, 0.5);
        putF32(state, bf.room_size, 1.8);
        putF32(state, bf.room_lowpass, 15000);
        putF32(state, bf.room_damping, 1000);
        putF32(state, bf.room_predelay, 0);
        putF32(state, bf.room_fade, 0);
        putU32(state, bf.room_seed, 1);
    }

    pub fn blob(self: *const TestSong) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn header(self: *TestSong) []u8 {
        return self.bytes[0..format.HEADER_SIZE];
    }

    pub fn bus(self: *TestSong, index: usize) []u8 {
        return self.bytes[self.bus_offset + index * format.BUS_SIZE ..][0..format.BUS_SIZE];
    }

    pub fn change(self: *TestSong, index: usize) []u8 {
        return self.bytes[self.change_offset + index * format.BUS_CHANGE_SIZE ..][0..format.BUS_CHANGE_SIZE];
    }

    pub fn duck(self: *TestSong, index: usize) []u8 {
        return self.bytes[self.duck_offset + index * format.DUCK_SIZE ..][0..format.DUCK_SIZE];
    }

    pub fn event(self: *TestSong, index: usize) []u8 {
        return self.bytes[self.event_offset + index * format.EVENT_SIZE ..][0..format.EVENT_SIZE];
    }

    /// Gives `count` changes, starting at `first` in the table, to a bus.
    pub fn giveChanges(self: *TestSong, bus_index: usize, first: u32, count: u16) void {
        putU32(self.bus(bus_index), bf.first_change, first);
        putU16(self.bus(bus_index), bf.change_count, count);
    }

    /// Makes an event a held sine: `gain` at `note`, from `start` for
    /// `frames`, on a bus.
    pub fn sine(self: *TestSong, index: usize, bus_index: u16, note: f32, gain: f32, start: u32, frames: u32) void {
        const e = self.event(index);
        putU32(e, ev.start, start);
        putU32(e, ev.dur, frames);
        e[ev.kind] = 0;
        e[ev.flags] = format.EVENT_GATED;
        putF32(e, ev.note, note);
        putF32(e, ev.gain, gain);
        putU16(e, ev.sample_index, format.NO_SAMPLE);
        putU16(e, ev.bus, bus_index);
    }

    /// Makes an event a silent trigger that ducks one bus.
    pub fn trigger(self: *TestSong, index: usize, duck_index: u32, start: u32, target: format.Duck) void {
        const e = self.event(index);
        self.sine(index, 0, 60, 0, start, 1);
        putU16(e, ev.duck_count, 1);
        putU32(e, ev.first_duck, duck_index);
        const d = self.duck(duck_index);
        putU16(d, format.duck_field.bus, target.bus);
        putF32(d, format.duck_field.depth, target.depth);
        putF32(d, format.duck_field.attack, target.attack);
        putF32(d, format.duck_field.onset, target.onset);
    }
};
