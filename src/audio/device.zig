//! The audio device, over vendor/sokol_audio.h (CoreAudio on macOS,
//! AudioToolbox and AVAudioSession on iOS, WASAPI, PulseAudio/ALSA).
//!
//! sokol_audio is one device per process, so this is a module, not a type.
//! Open the device first and create the engine at the rate it reports; then
//! attach the engine. Until an engine is attached the device plays silence.
//! Close the device before destroying the engine: closing joins the audio
//! thread, after which nothing renders.

const std = @import("std");
const build_options = @import("build_options");
const Engine = @import("engine.zig").Engine;

/// False in builds without a device backend (wasm, `-Ddevice=false`).
pub const enabled = build_options.device;

const Logger = extern struct {
    func: ?*const fn ([*c]const u8, u32, u32, [*c]const u8, u32, [*c]const u8, ?*anyopaque) callconv(.c) void = null,
    user_data: ?*anyopaque = null,
};

const AllocatorDesc = extern struct {
    alloc_fn: ?*const fn (usize, ?*anyopaque) callconv(.c) ?*anyopaque = null,
    free_fn: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void = null,
    user_data: ?*anyopaque = null,
};

const Win32Desc = extern struct { skip_coinitialize: bool = false };

const N3dsDesc = extern struct {
    queue_count: c_int = 0,
    interpolation_type: c_int = 0,
    channel_id: c_int = 0,
};

const Desc = extern struct {
    sample_rate: c_int = 0,
    num_channels: c_int = 0,
    buffer_frames: c_int = 0,
    packet_frames: c_int = 0,
    num_packets: c_int = 0,
    stream_cb: ?*const fn ([*c]f32, c_int, c_int) callconv(.c) void = null,
    stream_userdata_cb: ?*const fn ([*c]f32, c_int, c_int, ?*anyopaque) callconv(.c) void = null,
    user_data: ?*anyopaque = null,
    win32: Win32Desc = .{},
    n3ds: N3dsDesc = .{},
    allocator: AllocatorDesc = .{},
    logger: Logger = .{},
};

extern fn saudio_setup(desc: *const Desc) void;
extern fn saudio_shutdown() void;
extern fn saudio_isvalid() bool;
extern fn saudio_sample_rate() c_int;
extern fn saudio_channels() c_int;
extern fn tune_saudio_desc_size() usize;

pub const Error = error{ NoDevice, AlreadyOpen, LayoutMismatch, NotStereo };

pub const Options = struct {
    sample_rate: u32 = 48000,
    /// Frames per device buffer: lower is less latency, higher is safer
    /// against dropouts when the system is busy.
    buffer_frames: u32 = 1024,
};

var attached: std.atomic.Value(?*Engine) = .init(null);
var open_rate: u32 = 0;

fn stream(buffer: [*c]f32, num_frames: c_int, num_channels: c_int) callconv(.c) void {
    const n: usize = @intCast(@max(num_frames, 0) * @max(num_channels, 0));
    const out = buffer[0..n];
    const engine = attached.load(.acquire) orelse return @memset(out, 0);
    if (num_channels != 2) return @memset(out, 0);
    engine.render(out);
}

fn log(_: [*c]const u8, level: u32, _: u32, message: [*c]const u8, _: u32, _: [*c]const u8, _: ?*anyopaque) callconv(.c) void {
    if (level > 2) return;
    const text: []const u8 = if (message != null) std.mem.span(message) else "audio backend error";
    std.debug.print("audio: {s}\n", .{text});
}

/// Opens the device. Returns the rate it actually runs at, which may differ
/// from the one asked for; create the engine at that rate.
pub fn open(options: Options) Error!u32 {
    if (!enabled) return error.NoDevice;
    if (open_rate != 0) return error.AlreadyOpen;
    if (tune_saudio_desc_size() != @sizeOf(Desc)) return error.LayoutMismatch;
    saudio_setup(&.{
        .sample_rate = @intCast(options.sample_rate),
        .num_channels = 2,
        .buffer_frames = @intCast(options.buffer_frames),
        .stream_cb = stream,
        .logger = .{ .func = log },
    });
    if (!saudio_isvalid()) {
        saudio_shutdown();
        return error.NoDevice;
    }
    if (saudio_channels() != 2) {
        saudio_shutdown();
        return error.NotStereo;
    }
    open_rate = @intCast(saudio_sample_rate());
    return open_rate;
}

/// Starts rendering `engine`, or silence for null. The engine's rate must
/// be the device's.
pub fn attach(engine: ?*Engine) void {
    if (engine) |e| std.debug.assert(e.sampleRate() == open_rate);
    attached.store(engine, .release);
}

pub fn close() void {
    if (!enabled or open_rate == 0) return;
    attached.store(null, .release);
    saudio_shutdown();
    open_rate = 0;
}

pub fn isOpen() bool {
    return open_rate != 0;
}

pub fn sampleRate() u32 {
    return open_rate;
}
