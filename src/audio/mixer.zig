//! The audio-thread half of the engine. `render` applies pending commands,
//! mixes every voice into its bus, runs bus and master effects, and writes
//! interleaved stereo. It never allocates, locks or frees.
//!
//! Gain changes ramp across a block and start/stop/pause fades ramp per
//! frame, so nothing steps audibly. A positional voice's distance and side
//! are part of its gains, so a moving voice or listener ramps too. Bus 0 is the master; every other bus sums
//! into it.

const std = @import("std");
const effects = @import("effects.zig");
const shared = @import("shared.zig");
const source = @import("source.zig");
const spatial = @import("spatial.zig");

const Shared = shared.Shared;
const Command = shared.Command;
const VoiceRef = shared.VoiceRef;

pub const block_frames = 256;
pub const master: u8 = 0;

/// A fade that lasts no time still ramps over this, so a hard stop does
/// not click.
const min_fade_s: f32 = 0.001;

const Voice = struct {
    active: bool = false,
    generation: u32 = 0,
    source: source.Source = undefined,
    bus: u8 = 1,
    volume: f32 = 1,
    pan: f32 = 0,
    pitch: f32 = 1,
    /// Where the voice is in the world; null is not positional.
    position: ?spatial.Vec3 = null,
    /// Its own distances; 0 takes the listener's.
    near: f32 = 0,
    far: f32 = 0,
    loop: bool = false,
    paused: bool = false,
    stopping: bool = false,
    /// The gains the last block ended on, so the next one ramps from them.
    gain_l: f32 = 0,
    gain_r: f32 = 0,
    /// Start/stop/pause envelope, 0..1, moving by `env_step` per frame.
    env: f32 = 0,
    env_target: f32 = 1,
    env_step: f32 = 0,
    /// Read position in source frames: absolute for PCM, within the feed
    /// for generated sources.
    pos: f64 = 0,
    chain: effects.Chain = .{},
};

const Bus = struct {
    volume: f32 = 1,
    pan: f32 = 0,
    pitch: f32 = 1,
    muted: bool = false,
    paused: bool = false,
    gain_l: f32 = 1,
    gain_r: f32 = 1,
    /// Paused and faded to silence: its voices hold still.
    frozen: bool = false,
    chain: effects.Chain = .{},
    mix: [block_frames * 2]f32 = undefined,
    peak: f32 = 0,
};

pub const Mixer = struct {
    rate: u32,
    voices: [shared.max_voices]Voice = @splat(.{}),
    buses: [shared.max_buses]Bus = @splat(.{}),
    listener: spatial.Listener = .{},
    scratch: [block_frames * 2]f32 = undefined,
    applied: usize = 0,

    pub fn init(rate: u32) Mixer {
        return .{ .rate = rate };
    }

    /// Fills `out` (interleaved stereo) with the next frames of the mix.
    pub fn render(self: *Mixer, sh: *Shared, out: []f32) void {
        self.applyCommands(sh);
        const frames = out.len / 2;
        for (&self.buses) |*b| b.peak = 0;
        var sumsq: f64 = 0;
        var done: usize = 0;
        while (done < frames) {
            const n: usize = @min(block_frames, frames - done);
            const block = out[done * 2 ..][0 .. n * 2];
            self.renderBlock(sh, block, n);
            for (block) |s| sumsq += @as(f64, s) * s;
            done += n;
        }
        for (&self.buses, 0..) |*b, i| sh.bus_peak[i].store(b.peak);
        const rms: f32 = if (frames > 0) @floatCast(@sqrt(sumsq / @as(f64, @floatFromInt(frames * 2)))) else 0;
        sh.master_rms.store(rms);
        var active: u32 = 0;
        for (&self.voices) |*v| {
            if (v.active) active += 1;
        }
        sh.active_voices.store(active, .monotonic);
        _ = sh.frames.fetchAdd(frames, .monotonic);
    }

    fn applyCommands(self: *Mixer, sh: *Shared) void {
        while (sh.commands.pop()) |cmd| {
            self.apply(cmd);
            self.applied +%= 1;
        }
        sh.processed.store(self.applied, .release);
    }

    fn voiceFor(self: *Mixer, ref: VoiceRef) ?*Voice {
        if (ref.index >= self.voices.len) return null;
        const v = &self.voices[ref.index];
        if (!v.active or v.generation != ref.generation) return null;
        return v;
    }

    fn chainFor(self: *Mixer, target: shared.Target) ?*effects.Chain {
        return switch (target) {
            .bus => |b| if (b < self.buses.len) &self.buses[b].chain else null,
            .voice => |ref| if (self.voiceFor(ref)) |v| &v.chain else null,
        };
    }

    fn fadeStep(self: *const Mixer, seconds: f32) f32 {
        const s = if (std.math.isFinite(seconds)) @max(seconds, min_fade_s) else min_fade_s;
        return 1.0 / (s * @as(f32, @floatFromInt(self.rate)));
    }

    fn apply(self: *Mixer, cmd: Command) void {
        switch (cmd) {
            .play => |p| {
                if (p.voice.index >= self.voices.len) return;
                const v = &self.voices[p.voice.index];
                const instant = !(p.fade_in > 0);
                v.* = .{
                    .active = true,
                    .generation = p.voice.generation,
                    .source = p.source,
                    .bus = if (p.bus < self.buses.len) p.bus else master,
                    .volume = p.volume,
                    .pan = p.pan,
                    .pitch = p.pitch,
                    .position = p.position,
                    .near = p.near,
                    .far = p.far,
                    .loop = p.loop,
                    .paused = p.paused,
                    .env = if (instant and !p.paused) 1 else 0,
                    .env_target = if (p.paused) 0 else 1,
                    .env_step = if (instant) 1 else self.fadeStep(p.fade_in),
                };
                // Start at the target gains; a fade-in shapes the onset.
                const g = targetGains(v, self.listener);
                v.gain_l = g[0];
                v.gain_r = g[1];
                if (p.source == .generated) p.source.generated.loop = p.loop;
            },
            .stop => |s| {
                const v = self.voiceFor(s.voice) orelse return;
                v.stopping = true;
                v.env_target = 0;
                v.env_step = self.fadeStep(s.fade);
            },
            .pause => |s| {
                const v = self.voiceFor(s.voice) orelse return;
                if (v.stopping) return;
                v.paused = s.paused;
                v.env_target = if (s.paused) 0 else 1;
                v.env_step = self.fadeStep(s.fade);
            },
            .voice_param => |s| {
                const v = self.voiceFor(s.voice) orelse return;
                if (!std.math.isFinite(s.value)) return;
                switch (s.param) {
                    .volume => v.volume = @max(s.value, 0),
                    .pan => v.pan = std.math.clamp(s.value, -1, 1),
                    .pitch => v.pitch = std.math.clamp(s.value, 0.01, 16),
                }
            },
            .seek => |s| {
                const v = self.voiceFor(s.voice) orelse return;
                switch (v.source) {
                    .pcm => |p| v.pos = @floatFromInt(@min(s.frame, p.frames -| 1)),
                    .generated => |g| if (g.seek(s.frame)) {
                        v.pos = 0;
                    },
                }
            },
            .voice_position => |s| {
                const v = self.voiceFor(s.voice) orelse return;
                v.position = s.position;
            },
            .listener => |s| {
                self.listener.position = s.position;
                self.listener.orient(s.forward, s.up);
            },
            .distances => |s| {
                if (!std.math.isFinite(s.near) or !std.math.isFinite(s.far)) return;
                self.listener.near = @max(s.near, 0);
                self.listener.far = @max(s.far, 0);
            },
            .bus_param => |s| {
                if (s.bus >= self.buses.len or !std.math.isFinite(s.value)) return;
                const b = &self.buses[s.bus];
                switch (s.param) {
                    .volume => b.volume = @max(s.value, 0),
                    .pan => b.pan = std.math.clamp(s.value, -1, 1),
                    .pitch => b.pitch = std.math.clamp(s.value, 0.01, 16),
                    .muted => b.muted = s.value != 0,
                    .paused => {
                        b.paused = s.value != 0;
                        if (!b.paused) b.frozen = false;
                    },
                }
            },
            .effect_attach => |s| {
                const chain = self.chainFor(s.target) orelse return;
                if (s.slot < chain.slots.len) chain.slots[s.slot] = s.effect;
            },
            .effect_params => |s| {
                const chain = self.chainFor(s.target) orelse return;
                if (s.slot >= chain.slots.len) return;
                if (chain.slots[s.slot]) |e| _ = e.setParams(s.params);
            },
        }
    }

    fn renderBlock(self: *Mixer, sh: *Shared, out: []f32, n: usize) void {
        for (&self.buses) |*b| @memset(b.mix[0 .. n * 2], 0);

        const out_rate: f64 = @floatFromInt(self.rate);
        const master_bus = &self.buses[master];
        for (&self.voices, 0..) |*v, i| {
            if (!v.active) continue;
            const bus = &self.buses[v.bus];
            if (bus.frozen or master_bus.frozen) continue;
            if (v.paused and v.env == 0) continue;

            var pitch: f64 = v.pitch * bus.pitch;
            if (v.bus != master) pitch *= master_bus.pitch;
            const rate: f64 = @floatFromInt(v.source.rate());
            const step = std.math.clamp(rate / out_rate * pitch, 1.0 / 64.0, source.max_step);

            const buf = self.scratch[0 .. n * 2];
            const alive = renderVoice(v, targetGains(v, self.listener), buf, n, step);
            v.chain.process(buf);
            for (bus.mix[0 .. n * 2], buf) |*d, s| d.* += s;
            sh.voices[i].position.store(position(v), .monotonic);

            if (!alive) self.endVoice(sh, i);
        }

        for (self.buses[1..]) |*b| {
            finishBus(b, n);
            for (master_bus.mix[0 .. n * 2], b.mix[0 .. n * 2]) |*d, s| d.* += s;
        }
        finishBus(master_bus, n);
        for (out, master_bus.mix[0 .. n * 2]) |*d, s| d.* = softLimit(s);
    }

    fn endVoice(self: *Mixer, sh: *Shared, index: usize) void {
        const v = &self.voices[index];
        v.active = false;
        v.chain = .{};
        sh.voices[index].ended.store(true, .release);
        // Cannot fail: a slot has at most one ended event in flight.
        _ = sh.events.push(.{ .voice_ended = .{ .index = @intCast(index), .generation = v.generation } });
    }
};

fn position(v: *const Voice) u64 {
    const pos: u64 = @intFromFloat(@max(v.pos, 0));
    return switch (v.source) {
        .pcm => pos,
        .generated => |g| g.dropped + pos,
    };
}

/// The gains a voice is heading for: its volume and pan, with its distance
/// and side from the listener when it is positional. Equal power for mono
/// sources; balance for stereo, which keeps the centre at unity on both
/// sides.
fn targetGains(v: *const Voice, listener: spatial.Listener) [2]f32 {
    var volume = v.volume;
    var pan = v.pan;
    if (v.position) |p| {
        const placed = listener.place(p, v.near, v.far);
        volume *= placed.gain;
        pan = std.math.clamp(pan + placed.pan, -1, 1);
    }
    if (v.source.isMono()) {
        const angle = (pan + 1) * std.math.pi / 4.0;
        return .{ @cos(angle) * volume, @sin(angle) * volume };
    }
    return balance(pan, volume);
}

fn balance(pan: f32, volume: f32) [2]f32 {
    const l: f32 = if (pan > 0) 1 - pan else 1;
    const r: f32 = if (pan < 0) 1 + pan else 1;
    return .{ l * volume, r * volume };
}

/// Writes `n` frames of the voice into `out`, ramping its gains to `target`
/// and applying its envelope. Returns false once the voice has ended.
fn renderVoice(v: *Voice, target: [2]f32, out: []f32, n: usize, step: f64) bool {
    const inv_n = 1.0 / @as(f32, @floatFromInt(n));
    const dl = (target[0] - v.gain_l) * inv_n;
    const dr = (target[1] - v.gain_r) * inv_n;
    var gl = v.gain_l;
    var gr = v.gain_r;
    var alive = true;

    var i: usize = 0;
    while (i < n) : (i += 1) {
        gl += dl;
        gr += dr;
        if (v.env != v.env_target) {
            if (v.env < v.env_target) {
                v.env = @min(v.env + v.env_step, v.env_target);
            } else {
                v.env = @max(v.env - v.env_step, v.env_target);
            }
        }
        if (v.stopping and v.env == 0) {
            alive = false;
            break;
        }
        if (v.paused and v.env == 0) break;

        const s = readFrame(v, step) orelse {
            alive = false;
            break;
        };
        out[i * 2] = s[0] * gl * v.env;
        out[i * 2 + 1] = s[1] * gr * v.env;
    }
    @memset(out[i * 2 .. n * 2], 0);
    v.gain_l = target[0];
    v.gain_r = target[1];
    if (v.source == .generated) v.pos -= @floatFromInt(v.source.generated.drop(@intFromFloat(v.pos)));
    return alive;
}

/// The next interpolated frame, advancing by `step`; null at the end.
fn readFrame(v: *Voice, step: f64) ?[2]f32 {
    switch (v.source) {
        .pcm => |p| {
            const len: f64 = @floatFromInt(p.frames);
            if (v.pos >= len) {
                if (!v.loop or p.frames == 0) return null;
                v.pos = @mod(v.pos, len);
            }
            const idx: usize = @intFromFloat(v.pos);
            const frac: f32 = @floatCast(v.pos - @as(f64, @floatFromInt(idx)));
            // A loop reads across its seam into frame 0.
            const next = if (idx + 1 < p.frames) idx + 1 else if (v.loop) 0 else idx;
            const a = p.frame(idx);
            const b = p.frame(next);
            v.pos += step;
            return .{ a[0] + (b[0] - a[0]) * frac, a[1] + (b[1] - a[1]) * frac };
        },
        .generated => |g| {
            const idx: usize = @intFromFloat(v.pos);
            if (!g.ensure(idx)) return null;
            const frac: f32 = @floatCast(v.pos - @as(f64, @floatFromInt(idx)));
            const a = g.frame(idx);
            const b = g.frame(idx + 1);
            v.pos += step;
            return .{ a[0] + (b[0] - a[0]) * frac, a[1] + (b[1] - a[1]) * frac };
        },
    }
}

/// Runs a bus's effects, then ramps its gain and pan across the block.
fn finishBus(b: *Bus, n: usize) void {
    const buf = b.mix[0 .. n * 2];
    b.chain.process(buf);
    const level: f32 = if (b.muted or b.paused) 0 else b.volume;
    const target = balance(b.pan, level);
    const inv_n = 1.0 / @as(f32, @floatFromInt(n));
    const dl = (target[0] - b.gain_l) * inv_n;
    const dr = (target[1] - b.gain_r) * inv_n;
    var gl = b.gain_l;
    var gr = b.gain_r;
    for (0..n) |i| {
        gl += dl;
        gr += dr;
        buf[i * 2] *= gl;
        buf[i * 2 + 1] *= gr;
        b.peak = @max(b.peak, @max(@abs(buf[i * 2]), @abs(buf[i * 2 + 1])));
    }
    b.gain_l = target[0];
    b.gain_r = target[1];
    if (b.paused and target[0] == 0 and target[1] == 0) b.frozen = true;
}

/// Transparent below the knee, then rounds off toward full scale, so a hot
/// mix saturates instead of clipping.
fn softLimit(x: f32) f32 {
    const knee: f32 = 0.8;
    const a = @abs(x);
    if (a <= knee) return x;
    const y = knee + (1 - knee) * std.math.tanh((a - knee) / (1 - knee));
    return std.math.copysign(y, x);
}

test "the soft limiter is transparent below its knee and bounded above it" {
    try std.testing.expectEqual(@as(f32, 0.5), softLimit(0.5));
    try std.testing.expectEqual(@as(f32, -0.8), softLimit(-0.8));
    try std.testing.expect(softLimit(10) <= 1.0 and softLimit(1.0) < 1.0);
    try std.testing.expect(softLimit(-10) >= -1.0);
}
