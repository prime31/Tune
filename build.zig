const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tune_mod = b.createModule(.{
        .root_source_file = b.path("src/tune.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib = b.addLibrary(.{
        .name = "tune",
        .root_module = tune_mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    // The WAV CLI needs a hosted OS. Cross-builds of the player library for
    // Linux, Windows and wasm skip it; the library stays device-free.
    if (target.result.os.tag != .freestanding and target.result.cpu.arch != .wasm32) {
        const exe = b.addExecutable(.{
            .name = "tune-render",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        b.installArtifact(exe);
    }

    // Real-time player: sokol_audio selects CoreAudio, WASAPI or PulseAudio on
    // the host. Build it on the host only; cross builds keep the device-free
    // library portable and do not need the host's audio headers.
    const native = target.result.cpu.arch == builtin.cpu.arch and
        target.result.os.tag == builtin.os.tag;
    if (native and target.result.os.tag != .freestanding and
        target.result.cpu.arch != .wasm32)
    {
        const play = b.addExecutable(.{
            .name = "tune-play",
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        play.root_module.addCSourceFiles(.{
            .files = &.{"src/play.c"},
            .flags = &.{ "-std=c99", "-O2" },
        });
        play.root_module.addIncludePath(b.path("include"));
        play.root_module.addIncludePath(b.path("references"));
        play.root_module.linkLibrary(lib);
        play.root_module.linkSystemLibrary("m", .{});
        if (target.result.os.tag == .macos) {
            play.root_module.linkFramework("AudioToolbox", .{});
        } else if (target.result.os.tag == .linux) {
            play.root_module.linkSystemLibrary("pulse-simple", .{});
            play.root_module.linkSystemLibrary("pulse", .{});
        } else if (target.result.os.tag == .windows) {
            play.root_module.linkSystemLibrary("ole32", .{});
            play.root_module.linkSystemLibrary("kernel32", .{});
        }
        b.installArtifact(play);
    }

    const tests = b.addTest(.{ .root_module = tune_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
