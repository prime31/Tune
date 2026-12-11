//! A loaded sample bank. A .tunebank file stores each sample as Ogg Vorbis
//! (or as PCM16); `SampleBank.create` checks the file and decodes every
//! sample once, into one allocation that holds the asset table and the PCM.
//! The file bytes are not needed afterwards. Songs then read the PCM as they
//! read their own, so nothing is decoded while a song plays.
//!
//! Creating a bank allocates and decodes: do it on the control thread.
const std = @import("std");
const builtin = @import("builtin");
const format = @import("format.zig");
const vorbis = @import("vorbis.zig");

comptime {
    // Decoded samples are written as native i16 and read as PCM16 LE.
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

pub const Error = format.BankFileError || error{ BadVorbis, VorbisMismatch, OutOfMemory };

/// Why a bank failed to load, as fixed text.
pub fn errorText(err: Error) [:0]const u8 {
    return switch (err) {
        error.NotABank => "not a tune sample bank",
        error.WrongBankVersion => std.fmt.comptimePrint(
            "not a version {d} sample bank: regenerate it with the packer",
            .{format.BANK_VERSION},
        ),
        error.BadBankTable => "sample bank tables are outside the file",
        error.BadBankSample => "a sample of the bank has a size or offset outside its range",
        error.BadBankCodec => "a sample of the bank has an unknown codec",
        error.BadVorbis => "a sample of the bank is not valid Ogg Vorbis",
        error.VorbisMismatch => "a sample of the bank does not decode to its recorded rate, channels and length",
        error.OutOfMemory => "out of memory for the sample bank",
    };
}

// Enough for the struct at the start of the block and the i16 PCM after it.
const block_align = 16;

pub const SampleBank = struct {
    allocator: std.mem.Allocator,
    /// This struct, then the asset table, then the PCM.
    memory: []align(block_align) u8,
    view: format.Bank,

    /// Checks and decodes the bytes of a .tunebank file. The bytes are not
    /// kept.
    pub fn create(allocator: std.mem.Allocator, bytes: []const u8) Error!*SampleBank {
        const file = try format.BankFile.open(bytes);
        comptime std.debug.assert(@alignOf(SampleBank) <= block_align);
        const table_at = @sizeOf(SampleBank);
        const pcm_at = table_at + file.table.len;
        const memory = try allocator.alignedAlloc(u8, .fromByteUnits(block_align), pcm_at + file.pcm_bytes);
        errdefer allocator.free(memory);

        const table = memory[table_at..pcm_at];
        const pcm = memory[pcm_at..];
        @memcpy(table, file.table);
        for (0..file.sampleCount()) |i| {
            const sample = file.sample(i);
            const out = pcm[sample.pcm_offset..][0..sample.pcm_bytes];
            switch (sample.codec) {
                format.CODEC_VORBIS => try decodeVorbis(sample, @alignCast(std.mem.bytesAsSlice(i16, out))),
                else => @memcpy(out, sample.data),
            }
        }
        const self: *SampleBank = @ptrCast(memory.ptr);
        self.* = .{ .allocator = allocator, .memory = memory, .view = .{ .table = table, .pcm = pcm } };
        return self;
    }

    pub fn destroy(self: *SampleBank) void {
        // The struct is inside the block it frees.
        const allocator = self.allocator;
        const memory = self.memory;
        allocator.free(memory);
    }

    /// Bytes held: the table and the decoded PCM.
    pub fn size(self: *const SampleBank) usize {
        return self.memory.len;
    }
};

// Fills `out` with the whole stream. The stream must be exactly what the
// record says: songs address the PCM by frame.
fn decodeVorbis(sample: format.BankSample, out: []i16) Error!void {
    var decoder = vorbis.Decoder.open(sample.data) catch |err| return switch (err) {
        error.InvalidOgg => error.BadVorbis,
        error.OutOfMemory => error.OutOfMemory,
    };
    defer decoder.close();
    if (decoder.sample_rate != sample.sample_rate or decoder.channels != sample.channels) return error.VorbisMismatch;
    var done: usize = 0;
    while (done < out.len) {
        const frames = decoder.readI16(out[done..]);
        if (frames == 0) return error.VorbisMismatch;
        done += frames * decoder.channels;
    }
    // Anything left over is a stream longer than its record.
    var rest: [2]i16 = undefined;
    if (decoder.readI16(&rest) != 0) return error.VorbisMismatch;
}

const testing = std.testing;
const test_song = @import("test_song.zig");

fn expectFails(expected: Error, bytes: []const u8) !void {
    try testing.expectError(expected, SampleBank.create(testing.allocator, bytes));
    try testing.expect(errorText(expected).len > 0);
}

// The first sample's record and its encoded bytes in a copy of the Vorbis
// fixture.
const record = format.BANK_HEADER_SIZE;

fn vorbisFile() [test_song.vorbis_bank_file.len]u8 {
    return test_song.vorbis_bank_file.*;
}

test "a Vorbis bank decodes every sample to its recorded frames and channels" {
    const bank = try SampleBank.create(testing.allocator, test_song.vorbis_bank_file);
    defer bank.destroy();
    const file = try format.BankFile.open(test_song.vorbis_bank_file);
    try testing.expectEqual(@as(usize, 3), file.sampleCount());
    try testing.expectEqualSlices(u8, file.table, bank.view.table);
    try testing.expectEqual(@as(usize, test_song.vorbis_bank_pcm_bytes), bank.view.pcm.len);
    for (0..file.sampleCount()) |i| {
        const sample = file.sample(i);
        try testing.expectEqual(format.CODEC_VORBIS, sample.codec);
        try testing.expectEqual(@as(u32, sample.frames * sample.channels * 2), sample.pcm_bytes);
        // Every sample is a drum hit: it starts loud and is not silence.
        const pcm: []align(1) const i16 = std.mem.bytesAsSlice(i16, bank.view.pcm[sample.pcm_offset..][0..sample.pcm_bytes]);
        var peak: u16 = 0;
        for (pcm) |v| peak = @max(peak, @abs(v));
        try testing.expect(peak > 8000);
    }
}

test "a PCM16 bank sample is kept as it is" {
    const bank = try test_song.bank();
    defer bank.destroy();
    try testing.expectEqualSlices(u8, &test_song.pcm, bank.view.pcm);
    try testing.expect(bank.view.present());
}

test "a version 1 bank says to regenerate it" {
    var file = test_song.bankFile();
    test_song.putU16(&file, 4, 1);
    try expectFails(error.WrongBankVersion, &file);
    try testing.expect(std.mem.indexOf(u8, errorText(error.WrongBankVersion), "regenerate") != null);
}

test "an unknown codec fails the load" {
    var file = test_song.bankFile();
    file[record + 10] = 2;
    try expectFails(error.BadBankCodec, &file);
}

test "a sample outside the bank's data fails the load" {
    var file = test_song.bankFile();
    test_song.putU32(&file, record + 24, 4);
    try expectFails(error.BadBankSample, &file);
}

test "corrupt Vorbis data fails the load" {
    var file = vorbisFile();
    const data_offset = std.mem.readInt(u32, file[16..20], .little);
    // The first sample's stream no longer starts with an Ogg page.
    @memset(file[data_offset..][0..64], 0xff);
    try expectFails(error.BadVorbis, &file);
}

test "a Vorbis stream shorter or longer than its record fails the load" {
    for ([_]i32{ 1, -1 }) |change| {
        var file = vorbisFile();
        // Keep the table consistent: only the last sample's length changes.
        const last = record + 2 * format.BANK_ASSET_SIZE;
        const frames: i32 = @intCast(std.mem.readInt(u32, file[last + 4 ..][0..4], .little));
        const channels = std.mem.readInt(u16, file[last + 8 ..][0..2], .little);
        test_song.putU32(&file, last + 4, @intCast(frames + change));
        test_song.putU32(&file, last + 16, @intCast((frames + change) * channels * 2));
        try expectFails(error.VorbisMismatch, &file);
    }
}

test "a Vorbis stream at another rate than its record fails the load" {
    var file = vorbisFile();
    test_song.putU32(&file, record, 22050);
    try expectFails(error.VorbisMismatch, &file);
}
