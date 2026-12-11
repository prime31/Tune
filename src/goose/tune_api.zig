//! The Goose ABI of the song core, bound by walzer.goose. A handle owns one
//! song engine plus its own copy of the song bytes, so Goose callers may free
//! theirs. The engine itself stays zero-copy. A bank handle is a decoded
//! sample bank, shared by the engines it is set on.

const std = @import("std");
const abi = @import("abi.zig");
const bank = @import("../song/bank.zig");
const format = @import("../song/format.zig");
const Tune = @import("../song/tune.zig").Tune;
const SampleBank = bank.SampleBank;

const allocator = std.heap.c_allocator;

const Handle = struct {
    tune: *Tune,
    blob: ?[]u8 = null,

    fn from(h: u64) ?*Handle {
        if (h == 0) return null;
        return @ptrFromInt(h);
    }

    fn replaceBlob(self: *Handle, blob: ?[]u8) void {
        if (self.blob) |b| allocator.free(b);
        self.blob = blob;
    }
};

fn tuneOf(h: u64) ?*Tune {
    return if (Handle.from(h)) |g| g.tune else null;
}

export fn tune_goose_create(sample_rate: i64) callconv(.c) u64 {
    if (sample_rate < 8000 or sample_rate > 192000) return 0;
    const tune = Tune.create(@intCast(sample_rate)) orelse return 0;
    const g = allocator.create(Handle) catch {
        tune.destroy();
        return 0;
    };
    g.* = .{ .tune = tune };
    return @intFromPtr(g);
}

export fn tune_goose_destroy(h: u64) callconv(.c) void {
    const g = Handle.from(h) orelse return;
    g.tune.destroy();
    g.replaceBlob(null);
    allocator.destroy(g);
}

/// Zero-copy: the caller keeps the bytes alive until the next load or
/// destroy.
export fn tune_goose_load(h: u64, blob: abi.U8Slice) callconv(.c) bool {
    const g = Handle.from(h) orelse return false;
    const bytes = blob.bytes() orelse return false;
    if (!g.tune.loadMusic(bytes)) return false;
    g.replaceBlob(null);
    return true;
}

export fn tune_goose_load_copy(h: u64, blob: abi.U8Slice) callconv(.c) bool {
    const g = Handle.from(h) orelse return false;
    const bytes = blob.bytes() orelse return false;
    const copy = allocator.dupe(u8, bytes) catch return false;
    if (!g.tune.loadMusic(copy)) {
        allocator.free(copy);
        return false;
    }
    g.replaceBlob(copy);
    return true;
}

export fn tune_goose_reset(h: u64) callconv(.c) bool {
    const t = tuneOf(h) orelse return false;
    return t.reset();
}

// Why the last tune_goose_bank_create failed. Banks are created on the
// control thread, so one slot serves.
var bank_error: format.Diagnostic = .{};

fn bankOf(h: u64) ?*SampleBank {
    if (h == 0) return null;
    return @ptrFromInt(h);
}

/// Decodes a .tunebank. The bytes are not kept. 0 on failure.
export fn tune_goose_bank_create(blob: abi.U8Slice) callconv(.c) u64 {
    const bytes = blob.bytes() orelse {
        bank_error.set("empty sample bank");
        return 0;
    };
    const created = SampleBank.create(allocator, bytes) catch |err| {
        bank_error.set(bank.errorText(err));
        return 0;
    };
    bank_error.clear();
    return @intFromPtr(created);
}

export fn tune_goose_bank_destroy(h: u64) callconv(.c) void {
    if (bankOf(h)) |b| b.destroy();
}

export fn tune_goose_bank_error_copy(out: abi.U8Slice) callconv(.c) i64 {
    return abi.copyText(out, bank_error.text());
}

/// For a bank the Goose side could not get the bytes of, such as a file it
/// cannot read, so that `bank_error_copy` stays the one place to ask.
export fn tune_goose_bank_set_error(text: abi.U8Slice) callconv(.c) void {
    bank_error.set(text.bytes() orelse "");
}

/// Borrows the bank, or clears it with 0. It must outlive the engine's use.
export fn tune_goose_set_bank(h: u64, sample_bank: u64) callconv(.c) void {
    if (tuneOf(h)) |t| t.setBank(bankOf(sample_bank));
}

export fn tune_goose_set_intensity(h: u64, value: f32) callconv(.c) void {
    if (tuneOf(h)) |t| t.setIntensity(value);
}

export fn tune_goose_set_filter(h: u64, lowpass_hz: f32, highpass_hz: f32) callconv(.c) void {
    if (tuneOf(h)) |t| t.setFilter(lowpass_hz, highpass_hz);
}

export fn tune_goose_render(h: u64, out: abi.F32Slice) callconv(.c) bool {
    const t = tuneOf(h) orelse return false;
    const buf = out.floats() orelse return false;
    if (buf.len < 2) return false;
    t.render(buf[0 .. buf.len / 2 * 2]);
    return true;
}

export fn tune_goose_render_add(h: u64, out: abi.F32Slice) callconv(.c) bool {
    const t = tuneOf(h) orelse return false;
    const buf = out.floats() orelse return false;
    if (buf.len < 2) return false;
    t.renderAdd(buf[0 .. buf.len / 2 * 2]);
    return true;
}

export fn tune_goose_active_voices(h: u64) callconv(.c) i64 {
    return if (tuneOf(h)) |t| t.activeVoices() else 0;
}

export fn tune_goose_is_finished(h: u64) callconv(.c) bool {
    const t = tuneOf(h) orelse return false;
    return t.finished_flag.load(.acquire);
}

export fn tune_goose_sample_rate(h: u64) callconv(.c) i64 {
    return if (tuneOf(h)) |t| t.sampleRate() else 0;
}

export fn tune_goose_loop_frames(h: u64) callconv(.c) i64 {
    return if (tuneOf(h)) |t| t.loopFrames() else 0;
}

export fn tune_goose_tail_frames(h: u64) callconv(.c) i64 {
    return if (tuneOf(h)) |t| t.tailFrames() else 0;
}

export fn tune_goose_is_looping(h: u64) callconv(.c) bool {
    return if (tuneOf(h)) |t| t.isLooping() else false;
}

export fn tune_goose_error_copy(h: u64, out: abi.U8Slice) callconv(.c) i64 {
    const t = tuneOf(h) orelse return abi.copyText(out, "no engine");
    return abi.copyText(out, t.errorText());
}

/// The same as `bank_set_error`, for a song.
export fn tune_goose_set_error(h: u64, text: abi.U8Slice) callconv(.c) void {
    if (tuneOf(h)) |t| t.setError(text.bytes() orelse "");
}
