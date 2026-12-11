//! tune-play: plays a packed song or an Ogg file through the audio device,
//! using the same engine a game would.
//!
//!   tune-play <song.tune> [intensity] [--bank <bank.tunebank>] [--seconds N]
//!   tune-play <sound.ogg> [--loop] [--stream] [--seconds N]
//!
//! A one-shot stops by itself; a loop plays until Ctrl+C or `--seconds`.

const std = @import("std");
const audio = @import("tune").audio;

const usage =
    \\usage: tune-play <song.tune> [intensity] [--bank <bank.tunebank>] [--seconds N]
    \\       tune-play <sound.ogg> [--loop] [--stream] [--seconds N]
    \\
;

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(alloc);

    var path: ?[]const u8 = null;
    var bank_path: ?[]const u8 = null;
    var intensity: f32 = 0.7;
    var seconds: ?f64 = null;
    var loop = false;
    var stream = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--bank") and i + 1 < args.len) {
            i += 1;
            bank_path = args[i];
        } else if (std.mem.eql(u8, a, "--seconds") and i + 1 < args.len) {
            i += 1;
            seconds = std.fmt.parseFloat(f64, args[i]) catch return fail(usage);
        } else if (std.mem.eql(u8, a, "--loop")) {
            loop = true;
        } else if (std.mem.eql(u8, a, "--stream")) {
            stream = true;
        } else if (path == null) {
            path = a;
        } else {
            intensity = std.fmt.parseFloat(f32, a) catch return fail(usage);
        }
    }
    const file = path orelse return fail(usage);
    const data = try std.Io.Dir.cwd().readFileAlloc(io, file, alloc, .limited(512 * 1024 * 1024));

    const rate = audio.device.open(.{}) catch |err| {
        std.debug.print("cannot open the audio device: {s}\n", .{@errorName(err)});
        return err;
    };
    const engine = try audio.Engine.create(std.heap.c_allocator, .{ .sample_rate = rate });
    // The device thread must stop before the engine goes away.
    defer engine.destroy();
    defer audio.device.close();
    audio.device.attach(engine);

    const voice = if (std.mem.endsWith(u8, file, ".ogg")) blk: {
        const sound = engine.loadOgg(data, .{ .streamed = stream }) catch return report(engine);
        std.debug.print("{s}: {d:.2} s, {s}, device {d} Hz\n", .{
            file, engine.soundDuration(sound), if (stream) "streamed" else "decoded", rate,
        });
        break :blk engine.play(sound, .{ .bus = .sfx, .loop = loop }) orelse return report(engine);
    } else blk: {
        var bank: audio.SongBank = .none;
        if (bank_path) |bp| {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, bp, alloc, .limited(1024 * 1024 * 1024));
            bank = engine.loadSongBank(bytes) catch return report(engine);
        }
        const song = engine.loadSong(data, bank) catch return report(engine);
        std.debug.print("{s}: {d:.2} s {s} at {d} Hz, intensity {d:.2}, device {d} Hz\n", .{
            file,
            engine.songDuration(song),
            if (engine.songLooping(song)) "loop" else "one-shot",
            engine.songRate(song),
            intensity,
            rate,
        });
        break :blk engine.playSong(song, .{ .bus = .music }, intensity) orelse return report(engine);
    };

    const start = engine.time();
    while (engine.isAlive(voice)) {
        engine.update();
        if (seconds) |limit| {
            if (engine.time() - start >= limit) {
                engine.stop(voice, 0.05);
                seconds = null;
            }
        }
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
    }
    std.debug.print("played {d:.2} s\n", .{engine.time() - start});
}

fn fail(text: []const u8) error{InvalidArguments} {
    std.debug.print("{s}", .{text});
    return error.InvalidArguments;
}

fn report(engine: *audio.Engine) error{PlayFailed} {
    std.debug.print("{s}\n", .{engine.lastError()});
    return error.PlayFailed;
}
