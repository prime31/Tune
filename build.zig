const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os = target.result.os.tag;
    const wasm = target.result.cpu.arch.isWasm();
    const hosted = os != .freestanding and !wasm;

    const device_default = switch (os) {
        .macos, .ios, .linux, .windows => true,
        else => false,
    };
    const device = b.option(bool, "device", "Build the sokol_audio device backend") orelse device_default;
    const options = b.addOptions();
    options.addOption(bool, "device", device);
    const native_c: NativeC = .{
        .device = device,
        .ios_sdk = if (os == .ios) iosSdk(b, target) else null,
    };

    // The module another Zig package imports: `dep.module("tune")` gives the
    // song core and the audio engine. It is also the root of the static
    // library Goose links through CMake.
    const lib_mod = b.addModule("tune", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = true,
    });
    addNativeC(b, lib_mod, target, options, native_c);
    const lib = b.addLibrary(.{ .name = "tune", .root_module = lib_mod, .linkage = .static });
    b.installArtifact(lib);
    const lib_step = b.step("lib", "Build only the static library");
    lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);

    // The offline WAV renderer needs only the song core (which decodes
    // sample banks with stb_vorbis) and a hosted OS.
    if (hosted) {
        const song_mod = b.createModule(.{
            .root_source_file = b.path("src/song/tune.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        addVorbis(b, song_mod);
        const render_mod = b.createModule(.{
            .root_source_file = b.path("src/cli/render.zig"),
            .target = target,
            .optimize = optimize,
        });
        render_mod.addImport("song", song_mod);
        const render = b.addExecutable(.{ .name = "tune-render", .root_module = render_mod });
        b.installArtifact(render);
    }

    // The real-time player opens the device, so build it for this machine
    // only; cross builds keep the library alone.
    const native = target.result.cpu.arch == builtin.cpu.arch and os == builtin.os.tag;
    if (native and device and hosted) {
        const play_mod = b.createModule(.{
            .root_source_file = b.path("src/cli/play.zig"),
            .target = target,
            .optimize = optimize,
        });
        play_mod.addImport("tune", lib_mod);
        const play = b.addExecutable(.{ .name = "tune-play", .root_module = play_mod });
        b.installArtifact(play);
    }

    // A module of its own: a test build needs the fixture imports, and the
    // module a package imports must stay free of them.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .pic = true,
    });
    addNativeC(b, test_mod, target, options, native_c);
    test_mod.addAnonymousImport("fixture_gunshot_ogg", .{ .root_source_file = b.path("assets/sounds/gunshot.ogg") });
    test_mod.addAnonymousImport("fixture_drips_ogg", .{ .root_source_file = b.path("assets/sounds/drips.ogg") });
    test_mod.addAnonymousImport("fixture_smoke_tune", .{ .root_source_file = b.path("tests/fixtures/smoke.tune") });
    test_mod.addAnonymousImport("fixture_bank_tune", .{ .root_source_file = b.path("tests/fixtures/bank/smoke.tune") });
    test_mod.addAnonymousImport("fixture_bank_tunebank", .{ .root_source_file = b.path("tests/fixtures/bank/smoke.tunebank") });
    test_mod.addAnonymousImport("fixture_room_impulses", .{ .root_source_file = b.path("tests/fixtures/room_impulses.bin") });
    const tests = b.addTest(.{ .root_module = test_mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

/// What the vendored C needs from the target.
const NativeC = struct {
    device: bool,
    ios_sdk: ?[]const u8,
};

/// Gives a module that holds the library what its native parts need: the
/// build options, the vendored C and the system libraries. It must link libc.
fn addNativeC(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    options: *std.Build.Step.Options,
    native_c: NativeC,
) void {
    mod.addOptions("build_options", options);
    mod.addIncludePath(b.path("vendor"));
    addVorbis(b, mod);
    if (!native_c.device) return;

    const os = target.result.os.tag;
    mod.addCSourceFile(.{
        .file = b.path("src/audio/sokol_audio.c"),
        .flags = &.{ "-fno-sanitize=undefined", "-w" },
        // sokol uses AVAudioSession on iOS, which is Objective-C.
        .language = if (os == .ios) .objective_c else .c,
    });
    switch (os) {
        .macos => mod.linkFramework("AudioToolbox", .{}),
        .ios => {
            const root = native_c.ios_sdk.?;
            mod.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ root, "System/Library/Frameworks" }) });
            mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/include" }) });
            mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/lib" }) });
            mod.linkFramework("AudioToolbox", .{});
            mod.linkFramework("AVFoundation", .{});
            mod.linkFramework("Foundation", .{});
        },
        .linux => {
            mod.linkSystemLibrary("pulse-simple", .{});
            mod.linkSystemLibrary("pulse", .{});
        },
        .windows => {
            mod.linkSystemLibrary("ole32", .{});
            mod.linkSystemLibrary("kernel32", .{});
        },
        else => {},
    }
}

/// Compiles stb_vorbis into a module that holds the song core. The module
/// must link libc.
fn addVorbis(b: *std.Build, mod: *std.Build.Module) void {
    // Vendored C is third-party: no warnings, and no UB sanitizer, which
    // traps on stb_vorbis's intentional shifts in Debug.
    mod.addCSourceFile(.{
        .file = b.path("vendor/stb_vorbis.c"),
        .flags = &.{ "-std=c99", "-DSTB_VORBIS_NO_STDIO", "-DSTB_VORBIS_NO_PUSHDATA_API", "-fno-sanitize=undefined", "-w" },
    });
}

/// The iOS SDK a cross build compiles against: `-Dios-sdk=<path>`, or what
/// xcrun reports for the device or the simulator.
fn iosSdk(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    if (b.option([]const u8, "ios-sdk", "Path to the iOS SDK (default: from xcrun)")) |path| return path;
    const sdk = if (target.result.abi == .simulator) "iphonesimulator" else "iphoneos";
    return std.mem.trim(u8, b.run(&.{ "xcrun", "--sdk", sdk, "--show-sdk-path" }), " \n");
}
