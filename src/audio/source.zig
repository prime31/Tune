//! What a voice plays. PCM is read directly at a fractional position. The
//! other sources generate frames in order (an Ogg stream, an sfxr sound, a
//! Walzer song), so they write into a small feed that the voice reads at any
//! rate. That one resampling path is why pitch, bus pitch and device-rate
//! conversion behave the same for every source.

const std = @import("std");
const sfxr = @import("sfxr.zig");
const vorbis = @import("../song/vorbis.zig");
const Tune = @import("../song/tune.zig").Tune;

/// Decoded interleaved PCM, mono or stereo. The engine owns the samples.
pub const Pcm = struct {
    samples: []const f32,
    channels: u8,
    rate: u32,
    frames: usize,

    pub fn frame(self: Pcm, i: usize) [2]f32 {
        if (self.channels == 1) return .{ self.samples[i], self.samples[i] };
        return .{ self.samples[i * 2], self.samples[i * 2 + 1] };
    }
};

pub const Source = union(enum) {
    pcm: Pcm,
    generated: *Generated,

    pub fn rate(self: Source) u32 {
        return switch (self) {
            .pcm => |p| p.rate,
            .generated => |g| g.rate,
        };
    }

    pub fn isMono(self: Source) bool {
        return switch (self) {
            .pcm => |p| p.channels == 1,
            .generated => |g| g.mono,
        };
    }
};

/// Frames of stereo the feed holds. A voice renders at most
/// `block_frames * max_step` frames ahead of its read position per block.
pub const feed_frames = 4096;
pub const max_step: f64 = 8;

/// A frame generator plus the feed the voice reads from. The game thread
/// creates it (opening a decoder or a song allocates) and frees it after the
/// voice's ended event; the audio thread only reads and writes it.
pub const Generated = struct {
    kind: Kind,
    rate: u32,
    /// Mono sources pan with equal power, stereo ones with balance.
    mono: bool,
    /// Set by the audio thread from the voice's loop flag.
    loop: bool = false,
    feed: [feed_frames * 2]f32 = undefined,
    count: usize = 0,
    exhausted: bool = false,
    /// Source frames dropped from the front of the feed, for the position.
    dropped: u64 = 0,

    pub const Kind = union(enum) {
        stream: vorbis.Decoder,
        sfxr: sfxr.Sound,
        music: *Tune,
    };

    pub fn create(allocator: std.mem.Allocator, kind: Kind) !*Generated {
        const self = try allocator.create(Generated);
        self.* = .{
            .kind = kind,
            .rate = switch (kind) {
                .stream => |d| d.sample_rate,
                .sfxr => sfxr.native_rate,
                .music => |t| t.sampleRate(),
            },
            .mono = switch (kind) {
                .stream => |d| d.channels == 1,
                .sfxr => true,
                .music => false,
            },
        };
        return self;
    }

    /// Frees the generator and whatever it owns: a decoder or a song engine.
    pub fn destroy(self: *Generated, allocator: std.mem.Allocator) void {
        switch (self.kind) {
            .stream => |*d| d.close(),
            .sfxr => {},
            .music => |t| t.destroy(),
        }
        allocator.destroy(self);
    }

    /// Makes sure frames `index` and `index + 1` are in the feed, generating
    /// more if needed. False once the source has run out before them.
    pub fn ensure(self: *Generated, index: usize) bool {
        while (index + 1 >= self.count) {
            if (self.exhausted or self.count == feed_frames) return false;
            const want: usize = @min(feed_frames - self.count, 512);
            const got = self.produce(self.feed[self.count * 2 ..][0 .. want * 2]);
            if (got == 0) {
                self.exhausted = true;
                return false;
            }
            self.count += got;
        }
        return true;
    }

    pub fn frame(self: *const Generated, i: usize) [2]f32 {
        return .{ self.feed[i * 2], self.feed[i * 2 + 1] };
    }

    /// Drops frames before `index` from the feed. Returns how many.
    pub fn drop(self: *Generated, index: usize) usize {
        const n = @min(index, self.count);
        if (n == 0) return 0;
        std.mem.copyForwards(f32, self.feed[0 .. (self.count - n) * 2], self.feed[n * 2 .. self.count * 2]);
        self.count -= n;
        self.dropped += n;
        return n;
    }

    /// Restarts a stream at `frame`. Other sources cannot seek.
    pub fn seek(self: *Generated, frame_index: u64) bool {
        switch (self.kind) {
            .stream => |*d| {
                if (!d.seek(frame_index)) return false;
                self.count = 0;
                self.exhausted = false;
                self.dropped = frame_index;
                return true;
            },
            else => return false,
        }
    }

    /// Writes up to `out.len / 2` stereo frames. Returns 0 at the end.
    fn produce(self: *Generated, out: []f32) usize {
        const frames = out.len / 2;
        switch (self.kind) {
            .stream => |*d| {
                var n = d.read(out[0 .. frames * d.channels]);
                if (n == 0 and self.loop and d.rewind()) n = d.read(out[0 .. frames * d.channels]);
                // Mono decodes into the front half; spread it from the back
                // so no frame is overwritten before it is read.
                if (d.channels == 1) {
                    var i = n;
                    while (i > 0) {
                        i -= 1;
                        out[i * 2 + 1] = out[i];
                        out[i * 2] = out[i];
                    }
                }
                return n;
            },
            .sfxr => |*s| {
                var n: usize = 0;
                while (n < frames) : (n += 1) {
                    const x = s.nextSample() orelse break;
                    out[n * 2] = x;
                    out[n * 2 + 1] = x;
                }
                return n;
            },
            .music => |t| {
                if (t.finished) return 0;
                t.render(out[0 .. frames * 2]);
                return frames;
            },
        }
    }
};
