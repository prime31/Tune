//! The C ABI of the song core, declared in include/tune.h.
const std = @import("std");
const bank = @import("bank.zig");
const Tune = @import("tune.zig").Tune;
const SampleBank = bank.SampleBank;

export fn tune_create(sample_rate: i32) callconv(.c) ?*Tune {
    if (sample_rate < 8000 or sample_rate > 192000) return null;
    return Tune.create(@intCast(sample_rate));
}

export fn tune_destroy(tune: ?*Tune) callconv(.c) void {
    if (tune) |t| t.destroy();
}

export fn tune_load_music(tune: ?*Tune, data: ?*const anyopaque, size: usize) callconv(.c) i32 {
    const t = tune orelse return -1;
    const raw = data orelse {
        t.setError("null data");
        return -1;
    };
    const bytes: [*]const u8 = @ptrCast(raw);
    return if (t.loadMusic(bytes[0..size])) 0 else -1;
}

export fn tune_bank_create(data: ?*const anyopaque, size: usize, error_text: ?*[*:0]const u8) callconv(.c) ?*SampleBank {
    const raw: [*]const u8 = @ptrCast(data orelse {
        if (error_text) |e| e.* = "null data";
        return null;
    });
    return SampleBank.create(std.heap.page_allocator, raw[0..size]) catch |err| {
        if (error_text) |e| e.* = bank.errorText(err);
        return null;
    };
}

export fn tune_bank_destroy(sample_bank: ?*SampleBank) callconv(.c) void {
    if (sample_bank) |b| b.destroy();
}

export fn tune_set_bank(tune: ?*Tune, sample_bank: ?*const SampleBank) callconv(.c) void {
    if (tune) |t| t.setBank(sample_bank);
}

export fn tune_set_intensity(tune: ?*Tune, value: f32) callconv(.c) void {
    if (tune) |t| t.setIntensity(value);
}

export fn tune_set_filter(tune: ?*Tune, lowpass_hz: f32, highpass_hz: f32) callconv(.c) void {
    if (tune) |t| t.setFilter(lowpass_hz, highpass_hz);
}

export fn tune_render(tune: ?*Tune, out: ?[*]f32, frames: u32) callconv(.c) void {
    const t = tune orelse return;
    const o = out orelse return;
    t.render(o[0 .. @as(usize, frames) * 2]);
}

export fn tune_render_add(tune: ?*Tune, out: ?[*]f32, frames: u32) callconv(.c) void {
    const t = tune orelse return;
    const o = out orelse return;
    t.renderAdd(o[0 .. @as(usize, frames) * 2]);
}

export fn tune_active_voices(tune: ?*const Tune) callconv(.c) u32 {
    return if (tune) |t| t.activeVoices() else 0;
}

export fn tune_sample_rate(tune: ?*const Tune) callconv(.c) i32 {
    return if (tune) |t| @intCast(t.sampleRate()) else 0;
}

export fn tune_loop_frames(tune: ?*const Tune) callconv(.c) u32 {
    return if (tune) |t| t.loopFrames() else 0;
}

export fn tune_tail_frames(tune: ?*const Tune) callconv(.c) u32 {
    return if (tune) |t| t.tailFrames() else 0;
}

export fn tune_is_looping(tune: ?*const Tune) callconv(.c) i32 {
    return if (tune) |t| @intFromBool(t.isLooping()) else 0;
}

export fn tune_reset(tune: ?*Tune) callconv(.c) i32 {
    if (tune) |t| return if (t.reset()) 0 else -1;
    return -1;
}

export fn tune_is_finished(tune: ?*const Tune) callconv(.c) i32 {
    return if (tune) |t| @intFromBool(t.isFinished()) else 1;
}

export fn tune_last_error(tune: ?*const Tune) callconv(.c) [*:0]const u8 {
    const t = tune orelse return "no engine";
    return t.errorTextZ();
}
