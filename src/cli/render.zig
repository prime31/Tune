const std = @import("std");
const tune = @import("song");

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(alloc);
    var positional: [4][]const u8 = undefined;
    var count: usize = 0;
    var bank_path: ?[]const u8 = null;
    var arg_index: usize = 1;
    while (arg_index < args.len) : (arg_index += 1) {
        if (std.mem.eql(u8, args[arg_index], "--bank")) {
            if (arg_index + 1 >= args.len) {
                std.debug.print("--bank needs a path\n", .{});
                return error.InvalidArguments;
            }
            bank_path = args[arg_index + 1];
            arg_index += 1;
        } else if (count < positional.len) {
            positional[count] = args[arg_index];
            count += 1;
        }
    }
    if (count < 2) {
        std.debug.print(
            "usage: tune-render <song.tune> <out.wav> [seconds] [intensity] [--bank <bank.tunebank>]\n",
            .{},
        );
        return error.InvalidArguments;
    }

    const input = positional[0];
    const output = positional[1];
    const data = try std.Io.Dir.cwd().readFileAlloc(
        io,
        input,
        alloc,
        .limited(256 * 1024 * 1024),
    );

    // The bank outlives the engine that reads it.
    var bank: ?*tune.SampleBank = null;
    defer if (bank) |b| b.destroy();
    const engine = tune.Tune.create(48_000) orelse return error.NoEngine;
    defer engine.destroy();
    if (bank_path) |path| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            alloc,
            .limited(512 * 1024 * 1024),
        );
        bank = tune.SampleBank.create(std.heap.page_allocator, bytes) catch |err| {
            std.debug.print("bank failed: {s}\n", .{tune.bankErrorText(err)});
            return error.LoadFailed;
        };
        engine.setBank(bank);
    }
    if (!engine.loadMusic(data)) {
        std.debug.print("load failed: {s}\n", .{engine.errorText()});
        return error.LoadFailed;
    }

    var seconds: f32 = if (engine.isLooping())
        @as(f32, @floatFromInt(engine.loopFrames())) * 2 / 48_000
    else
        @as(f32, @floatFromInt(engine.loopFrames() + engine.tailFrames())) / 48_000;
    var intensity: f32 = 0.7;
    if (count > 2) seconds = try std.fmt.parseFloat(f32, positional[2]);
    if (count > 3) intensity = try std.fmt.parseFloat(f32, positional[3]);
    engine.setIntensity(intensity);

    const frames: usize = @intFromFloat(@max(1.0 / 48_000.0, seconds) * 48_000);
    const wav = try alloc.alloc(u8, 44 + frames * 4);
    @memset(wav[0..44], 0);
    writeWavHeader(wav, @intCast(frames * 4), 48_000, 2);

    var block: [2048]f32 = undefined;
    var peak: f32 = 0;
    var sum: f64 = 0;
    var most_voices: u32 = 0;
    var done: usize = 0;
    while (done < frames) {
        const n: usize = @min(block.len / 2, frames - done);
        const slice = block[0 .. n * 2];
        @memset(slice, 0);
        engine.render(slice);
        most_voices = @max(most_voices, engine.activeVoices());
        for (slice) |sample| {
            peak = @max(peak, @abs(sample));
            sum += @as(f64, sample) * @as(f64, sample);
        }
        for (0..n * 2) |i| {
            const s = clamp(slice[i], -1, 1);
            const v: i16 = @intFromFloat(s * 32767);
            const bytes: [2]u8 = @bitCast(v);
            const at = 44 + (done * 2 + i) * 2;
            wav[at] = bytes[0];
            wav[at + 1] = bytes[1];
        }
        done += n;
    }

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = output, .data = wav });
    const rms = @sqrt(sum / @as(f64, @floatFromInt(frames * 2)));
    std.debug.print(
        "{s}: {d} frames, {d:.3} s, peak {d:.4}, rms {d:.4}, intensity {d:.2}, up to {d} voices, {d} buses, {d} bytes of song buffers, {d} bytes of prepared rooms\n",
        .{ output, frames, seconds, peak, rms, intensity, most_voices, engine.busCount(), engine.songMemory(), engine.roomMemory() },
    );
}

fn writeWavHeader(buf: []u8, data_bytes: u32, sample_rate: u32, channels: u16) void {
    putAscii(buf, 0, "RIFF");
    putU32(buf, 4, 36 + data_bytes);
    putAscii(buf, 8, "WAVE");
    putAscii(buf, 12, "fmt ");
    putU32(buf, 16, 16);
    putU16(buf, 20, 1);
    putU16(buf, 22, channels);
    putU32(buf, 24, sample_rate);
    putU32(buf, 28, sample_rate * channels * 2);
    putU16(buf, 32, channels * 2);
    putU16(buf, 34, 16);
    putAscii(buf, 36, "data");
    putU32(buf, 40, data_bytes);
}

fn putAscii(buf: []u8, at: usize, text: []const u8) void {
    @memcpy(buf[at..][0..text.len], text);
}

fn putU16(buf: []u8, at: usize, value: u16) void {
    const bytes: [2]u8 = @bitCast(value);
    buf[at] = bytes[0];
    buf[at + 1] = bytes[1];
}

fn putU32(buf: []u8, at: usize, value: u32) void {
    const bytes: [4]u8 = @bitCast(value);
    buf[at] = bytes[0];
    buf[at + 1] = bytes[1];
    buf[at + 2] = bytes[2];
    buf[at + 3] = bytes[3];
}

fn clamp(x: f32, lo: f32, hi: f32) f32 {
    return @min(@max(x, lo), hi);
}
