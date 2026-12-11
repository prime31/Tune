//! Ogg Vorbis decoding over vendor/stb_vorbis.c, the one binding for the
//! song core (sample banks) and the audio engine (sounds and streams).
//! `decode` turns a whole file into PCM; a `Decoder` streams one. Opening
//! allocates (inside stb_vorbis), so do it on the game thread. Reading,
//! rewinding and seeking do not allocate, so a stream can be decoded on the
//! audio thread.

const std = @import("std");

const StbVorbis = opaque {};

const Info = extern struct {
    sample_rate: c_uint,
    channels: c_int,
    setup_memory_required: c_uint,
    setup_temp_memory_required: c_uint,
    temp_memory_required: c_uint,
    max_frame_size: c_int,
};

extern fn stb_vorbis_open_memory(data: [*]const u8, len: c_int, err: ?*c_int, alloc: ?*const anyopaque) ?*StbVorbis;
extern fn stb_vorbis_get_info(f: *StbVorbis) Info;
extern fn stb_vorbis_close(f: *StbVorbis) void;
extern fn stb_vorbis_stream_length_in_samples(f: *StbVorbis) c_uint;
extern fn stb_vorbis_get_samples_float_interleaved(f: *StbVorbis, channels: c_int, buffer: [*]f32, num_floats: c_int) c_int;
extern fn stb_vorbis_get_samples_short_interleaved(f: *StbVorbis, channels: c_int, buffer: [*]i16, num_shorts: c_int) c_int;
extern fn stb_vorbis_seek_start(f: *StbVorbis) c_int;
extern fn stb_vorbis_seek(f: *StbVorbis, sample_number: c_uint) c_int;

pub const Error = error{ InvalidOgg, OutOfMemory };

/// Streams one Ogg file. The bytes are borrowed and must outlive it. Files
/// with more than two channels play their first two.
pub const Decoder = struct {
    handle: *StbVorbis,
    sample_rate: u32,
    channels: u8,
    /// Total length in frames, or 0 when the file does not say.
    frames: u64,

    pub fn open(bytes: []const u8) Error!Decoder {
        if (bytes.len == 0 or bytes.len > std.math.maxInt(c_int)) return error.InvalidOgg;
        const handle = stb_vorbis_open_memory(bytes.ptr, @intCast(bytes.len), null, null) orelse
            return error.InvalidOgg;
        const info = stb_vorbis_get_info(handle);
        if (info.channels < 1 or info.sample_rate < 1000 or info.sample_rate > 384000) {
            stb_vorbis_close(handle);
            return error.InvalidOgg;
        }
        return .{
            .handle = handle,
            .sample_rate = info.sample_rate,
            .channels = @intCast(@min(info.channels, 2)),
            .frames = stb_vorbis_stream_length_in_samples(handle),
        };
    }

    pub fn close(self: *Decoder) void {
        stb_vorbis_close(self.handle);
    }

    /// Reads interleaved frames of `channels` samples into `out`. Returns
    /// the frames read; 0 means the end of the file.
    pub fn read(self: *Decoder, out: []f32) usize {
        const frames = out.len / self.channels;
        if (frames == 0) return 0;
        const floats: c_int = @intCast(@min(frames * self.channels, std.math.maxInt(c_int)));
        const n = stb_vorbis_get_samples_float_interleaved(self.handle, self.channels, out.ptr, floats);
        return @intCast(@max(n, 0));
    }

    /// As `read`, into 16-bit samples, clipped.
    pub fn readI16(self: *Decoder, out: []i16) usize {
        const frames = out.len / self.channels;
        if (frames == 0) return 0;
        const shorts: c_int = @intCast(@min(frames * self.channels, std.math.maxInt(c_int)));
        const n = stb_vorbis_get_samples_short_interleaved(self.handle, self.channels, out.ptr, shorts);
        return @intCast(@max(n, 0));
    }

    pub fn rewind(self: *Decoder) bool {
        return stb_vorbis_seek_start(self.handle) != 0;
    }

    pub fn seek(self: *Decoder, frame: u64) bool {
        if (frame == 0) return self.rewind();
        if (frame > std.math.maxInt(c_uint)) return false;
        return stb_vorbis_seek(self.handle, @intCast(frame)) != 0;
    }
};

pub const Decoded = struct {
    samples: []f32,
    sample_rate: u32,
    channels: u8,
    frames: usize,
};

/// Decodes a whole file into interleaved PCM owned by `allocator`.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    var dec = try Decoder.open(bytes);
    defer dec.close();
    const ch: usize = dec.channels;

    var samples: std.ArrayList(f32) = .empty;
    errdefer samples.deinit(allocator);
    if (dec.frames > 0) try samples.ensureTotalCapacity(allocator, @intCast(dec.frames * ch));

    var chunk: [4096 * 2]f32 = undefined;
    while (true) {
        const n = dec.read(chunk[0 .. (chunk.len / ch) * ch]);
        if (n == 0) break;
        try samples.appendSlice(allocator, chunk[0 .. n * ch]);
    }
    if (samples.items.len == 0) return error.InvalidOgg;
    const owned = try samples.toOwnedSlice(allocator);
    return .{
        .samples = owned,
        .sample_rate = dec.sample_rate,
        .channels = dec.channels,
        .frames = owned.len / ch,
    };
}

test "a non-ogg blob is rejected" {
    try std.testing.expectError(error.InvalidOgg, Decoder.open("not an ogg file"));
    try std.testing.expectError(error.InvalidOgg, decode(std.testing.allocator, ""));
}
