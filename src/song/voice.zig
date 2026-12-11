//! One sounding note, after walzer's voice: pitch modulation into a source,
//! then the amplitude envelope, the filters, the shapers, the chorus, the
//! transient shaper, tremolo, the phaser, and last the pan and postgain.
//! Modulated coefficients move on a 16-frame control grid.
const std = @import("std");
const dsp = @import("dsp.zig");
const format = @import("format.zig");
const Filter = @import("filter.zig").Filter;
const source_mod = @import("source.zig");
const Sends = @import("bus.zig").Sends;

pub const Samples = source_mod.Samples;
const Source = source_mod.Source;
const Frame = source_mod.Frame;

/// Frames between two updates of a modulated filter or phaser.
const CONTROL: u8 = dsp.FILTER_CONTROL;

const PitchEnvelope = struct {
    env: dsp.Envelope,
    semitones: f32,
    anchor: f32,
};

const Vibrato = struct {
    lfo: dsp.Lfo,
    semitones: f32,
};

/// Frequency modulation by a sine at `ratio` times the note: the frequency
/// swings by `index` times the modulator's own frequency.
const Fm = struct {
    index: f32,
    ratio: f32,
    env: dsp.Envelope,
    // A quarter cycle ahead: the modulator swings the frequency as a cosine.
    phase: f32 = 0.25,
};

const Distortion = struct {
    curve: dsp.Curve,
    amount: f32,
    gain: f32,
};

/// Walzer's `krush`: a hard S-curve, low-passed, mixed over the signal.
const Krush = struct {
    amount: f32,
    coef: dsp.SvfCoef,
    state: [2][2]f32 = @splat(@splat(0)),

    fn tick(self: *Krush, channel: usize, x: f32) f32 {
        const crushed = dsp.distort(.scurve, 1 + 4 * self.amount, x);
        const wet = dsp.svfLow(self.coef, &self.state[channel], crushed);
        return x * (1 - self.amount) + wet * self.amount;
    }
};

/// Walzer's chorus: three taps of the voice's own signal, 7 to 21 ms back,
/// each swept by a slow sine, mixed half over the signal. The right channel
/// of a stereo voice runs a quarter cycle ahead.
pub const Chorus = struct {
    amount: f32,
    lines: [2][]f32,
    write: usize = 0,
    /// Sine and cosine of each sweep, turned a step every frame.
    sweeps: [3][2]f32,
    turns: [3][2]f32,
    center: f32,
    swing: f32,

    const rates = [3]f32{ 0.41, 0.53, 0.67 };
    const starts = [3]f32{ 0, 0.33, 0.67 };

    /// Frames of one delay line: a power of two that holds the longest tap.
    pub fn lineFrames(sr: f32) usize {
        const longest: usize = @intFromFloat(@ceil(0.021 * sr));
        return std.math.ceilPowerOfTwoAssert(usize, longest + 4);
    }

    /// Floats a voice needs for its chorus: one line per channel.
    pub fn memoryFrames(sr: f32) usize {
        return 2 * lineFrames(sr);
    }

    // `memory` is the voice's own `memoryFrames` floats.
    fn init(amount: f32, memory: []f32, sr: f32) Chorus {
        @memset(memory, 0);
        const half = memory.len / 2;
        var chorus: Chorus = .{
            .amount = amount,
            .lines = .{ memory[0..half], memory[half..] },
            .sweeps = undefined,
            .turns = undefined,
            .center = 0.014 * sr,
            .swing = 0.007 * sr,
        };
        for (rates, starts, &chorus.sweeps, &chorus.turns) |hz, start, *sweep, *turn| {
            sweep.* = .{ @sin(2 * std.math.pi * start), @cos(2 * std.math.pi * start) };
            const step = 2 * std.math.pi * hz / sr;
            turn.* = .{ @sin(step), @cos(step) };
        }
        return chorus;
    }

    fn tick(self: *Chorus, frame: *Frame, channels: usize) void {
        for (0..channels) |channel| {
            const line = self.lines[channel];
            line[self.write] = frame[channel];
            var wet: f32 = 0;
            for (self.sweeps) |sweep| {
                wet += dsp.tap(line, self.write, self.center + self.swing * sweep[channel]);
            }
            frame[channel] += self.amount * (wet / 3 - frame[channel]) * 0.5;
        }
        for (&self.sweeps, self.turns) |*sweep, turn| {
            sweep.* = .{
                sweep[0] * turn[1] + sweep[1] * turn[0],
                sweep[1] * turn[1] - sweep[0] * turn[0],
            };
        }
        self.write = (self.write + 1) & (self.lines[0].len - 1);
    }
};

const TransientShaper = struct {
    attack: f32,
    sustain: f32,
    coefs: dsp.Transient.Coefs,
    state: [2]dsp.Transient = @splat(.{}),
};

const Tremolo = struct {
    lfo: dsp.Lfo,
    depth: f32,
};

const Phaser = struct {
    lfo: dsp.Lfo,
    depth: f32,
    center: f32,
    sweep: f32,
    coef: f32 = 0,
    state: [2]dsp.PhaserState = @splat(.{}),
};

pub const Voice = struct {
    active: bool = false,
    track: u16 = 0,
    bus: u16 = 0,
    cut: u16 = format.NO_CUT,
    /// Orders voices for stealing.
    seq: u64 = 0,
    /// Frames since the onset.
    age: u64 = 0,
    /// Seconds from the onset until the gate closes; infinite for a sample
    /// that plays to its end.
    gate: f32 = 0,
    rng: u32 = 1,
    control: u8 = 0,

    source: Source = .{ .oscillators = .{} },
    stereo: bool = false,
    /// The note's frequency, which the FM modulator follows.
    freq: f32 = 440,
    pitch_env: ?PitchEnvelope = null,
    vibrato: ?Vibrato = null,
    fm: ?Fm = null,

    /// The level into the filters and shapers.
    amp: f32 = 0,
    env: dsp.Envelope = .{},
    lowpass: ?Filter = null,
    highpass: ?Filter = null,
    shape: f32 = 0,
    distortion: ?Distortion = null,
    triode: f32 = 0,
    krush: ?Krush = null,
    chorus: ?Chorus = null,
    transient: ?TransientShaper = null,
    tremolo: ?Tremolo = null,
    phaser: ?Phaser = null,
    /// Pan and postgain, per channel.
    out_gain: Frame = .{ 0, 0 },
    sends: Sends = .{ .delay = 0, .room = 0 },

    /// The voice an event starts. `seed` is the voice's own random stream,
    /// the same on every pass of the loop. `chorus_memory` is this voice
    /// slot's `Chorus.memoryFrames` floats, or empty when the song has no
    /// chorus.
    pub fn start(
        event: format.Event,
        seq: u64,
        seed: u32,
        samples: Samples,
        sample_rate: u32,
        chorus_memory: []f32,
    ) Voice {
        const sr: f32 = @floatFromInt(sample_rate);
        var voice: Voice = .{
            .active = true,
            .track = event.track,
            .bus = event.bus,
            .cut = event.cut,
            .seq = seq,
            .rng = seed,
            .freq = source_mod.noteHz(event.note),
            .amp = Source.level(event.kind) * event.gain,
            .env = .{
                .attack = event.attack,
                .decay = event.decay,
                .sustain = event.sustain,
                .release = event.release,
            },
            .shape = event.shape,
            .triode = event.triode,
            .sends = .{ .delay = event.delay_send, .room = event.room_send },
        };
        // A sample that is not gated plays to its end; everything else is
        // released when its duration is over.
        const gated = event.kind != format.KIND_SAMPLE or (event.flags & format.EVENT_GATED) != 0;
        voice.gate = if (gated)
            @as(f32, @floatFromInt(@max(1, event.dur))) / sr
        else
            std.math.inf(f32);
        voice.source = Source.init(event, samples, sr, &voice.rng);
        voice.stereo = voice.source.stereo();

        if (event.pitch_env != 0) voice.pitch_env = .{
            .env = .{
                .attack = event.pitch_attack,
                .decay = event.pitch_decay,
                .sustain = event.pitch_sustain,
                .release = event.pitch_release,
                .curved = event.pitch_curve >= 0.5,
            },
            .semitones = event.pitch_env,
            .anchor = event.pitch_anchor,
        };
        if (event.vib_hz > 0 and event.vib_depth != 0) voice.vibrato = .{
            .lfo = dsp.Lfo.init(event.vib_hz, sr),
            .semitones = event.vib_depth,
        };
        if (event.fm_amount > 0) voice.fm = .{
            .index = event.fm_amount,
            .ratio = event.fm_ratio,
            // Walzer bends the segments of the FM envelope by default.
            .env = .{
                .attack = event.fm_attack,
                .decay = event.fm_decay,
                .sustain = event.fm_sustain,
                .release = event.fm_release,
                .curved = true,
            },
        };

        if (event.cutoff > 0) voice.lowpass = Filter.init(.{
            .mode = .low,
            .ladder = event.filter_kind == 1,
            .hz = event.cutoff,
            .resonance = event.lp_resonance,
            .drive = event.drive,
            .env = .{
                .attack = event.lp_attack,
                .decay = event.lp_decay,
                .sustain = event.lp_sustain,
                .release = event.lp_release,
            },
            .env_octaves = event.lp_env,
            .lfo_hz = event.lp_lfo_rate,
            .lfo_octaves = event.lp_lfo_depth,
        }, CONTROL, sr);
        if (event.highpass > 0) voice.highpass = Filter.init(.{ .mode = .high, .hz = event.highpass }, CONTROL, sr);

        if (event.distort > 0) voice.distortion = .{
            .curve = @fromBackingInt(@intCast(event.distort_curve)),
            .amount = event.distort,
            .gain = event.distort_gain,
        };
        if (event.krush > 0) voice.krush = .{
            .amount = event.krush,
            .coef = dsp.svfCoef(event.krush_cutoff, 0.707, sr),
        };
        if (event.chorus > 0 and chorus_memory.len != 0) {
            voice.chorus = Chorus.init(event.chorus, chorus_memory, sr);
        }
        if (event.transient_attack != 0 or event.transient_sustain != 0) voice.transient = .{
            .attack = event.transient_attack,
            .sustain = event.transient_sustain,
            .coefs = dsp.Transient.Coefs.init(sr),
        };
        if (event.tremolo_hz > 0 and event.tremolo_depth > 0) voice.tremolo = .{
            // The tremolo starts at full level.
            .lfo = .{ .phase = 0.25, .step = event.tremolo_hz / sr },
            .depth = event.tremolo_depth,
        };
        if (event.phaser_rate > 0) voice.phaser = .{
            .lfo = dsp.Lfo.init(event.phaser_rate * CONTROL, sr),
            .depth = event.phaser_depth,
            .center = event.phaser_center,
            .sweep = event.phaser_sweep,
        };

        // A stereo source takes a gain-compensated pan (sqrt(2), clamped), so
        // it stays at full level in the center; a mono one keeps equal power.
        const angle = (event.pan + 1) * std.math.pi * 0.25;
        const pan: Frame = if (voice.stereo)
            .{ @min(std.math.sqrt2 * @cos(angle), 1), @min(std.math.sqrt2 * @sin(angle), 1) }
        else
            .{ @cos(angle), @sin(angle) };
        voice.out_gain = .{ pan[0] * event.postgain, pan[1] * event.postgain };
        return voice;
    }

    /// Closes the gate now, so the release runs from here: what a newer
    /// event of the same cut group does to this voice.
    pub fn choke(voice: *Voice, sr: f32) void {
        voice.gate = @min(voice.gate, @as(f32, @floatFromInt(voice.age)) / sr);
    }

    // The factor on the note's frequency for this frame.
    fn pitch(voice: *Voice, t: f32, sr: f32) f32 {
        var semitones: f32 = 0;
        if (voice.pitch_env) |p| semitones += p.semitones * (p.env.level(t, voice.gate) - p.anchor);
        if (voice.vibrato) |*v| semitones += v.semitones * v.lfo.tick();
        var factor: f32 = if (semitones == 0) 1 else @exp2(semitones / 12);
        if (voice.fm) |*fm| {
            const step = voice.freq * factor * fm.ratio / sr;
            const modulator = dsp.sine(fm.phase);
            fm.phase += step;
            fm.phase -= @floor(fm.phase);
            factor *= 1 + fm.index * fm.env.level(t, voice.gate) * fm.ratio * modulator;
        }
        return factor;
    }

    /// One stereo frame. The voice clears `active` when it has ended.
    pub fn render(voice: *Voice, samples: Samples, sr: f32) Frame {
        const t = @as(f32, @floatFromInt(voice.age)) / sr;
        const gate = voice.gate;
        if (t >= gate + voice.env.release) return voice.end();
        var frame = voice.source.tick(voice.pitch(t, sr), samples, &voice.rng) orelse return voice.end();
        const channels: usize = if (voice.stereo) 2 else 1;

        const level = voice.amp * voice.env.level(t, gate);
        if (voice.control == 0) {
            if (voice.lowpass) |*f| if (f.modulated) f.update(t, gate, sr);
            if (voice.phaser) |*p| {
                p.coef = dsp.phaserCoef(@max(20, p.center + p.sweep * 0.5 * p.lfo.tick()), sr);
            }
        }
        voice.control = (voice.control + 1) % CONTROL;

        for (frame[0..channels], 0..) |*sample, channel| {
            var x = sample.* * level;
            if (voice.lowpass) |*f| x = f.tick(channel, x);
            if (voice.highpass) |*f| x = f.tick(channel, x);
            if (voice.shape > 0) x = dsp.shapeDrive(voice.shape, x);
            if (voice.distortion) |d| x = dsp.distort(d.curve, d.amount, x) * d.gain;
            if (voice.triode > 0) x = dsp.triodeShape(voice.triode, x);
            if (voice.krush) |*k| x = k.tick(channel, x);
            sample.* = x;
        }
        if (voice.chorus) |*chorus| chorus.tick(&frame, channels);
        if (voice.transient) |*shaper| {
            for (frame[0..channels], shaper.state[0..channels]) |*x, *state| {
                x.* = state.tick(shaper.attack, shaper.sustain, shaper.coefs, x.*);
            }
        }
        if (voice.tremolo) |*tremolo| {
            const gain = 1 - tremolo.depth * (1 - (tremolo.lfo.tick() + 1) * 0.5);
            for (frame[0..channels]) |*x| x.* *= gain;
        }
        if (voice.phaser) |*p| {
            for (frame[0..channels], p.state[0..channels]) |*x, *state| {
                x.* = dsp.phaserTick(state, p.coef, p.depth, x.*);
            }
        }
        voice.age += 1;
        if (channels == 1) frame[1] = frame[0];
        return .{ frame[0] * voice.out_gain[0], frame[1] * voice.out_gain[1] };
    }

    fn end(voice: *Voice) Frame {
        voice.active = false;
        return .{ 0, 0 };
    }
};

const testing = std.testing;
const test_song = @import("test_song.zig");
const ev = format.event_field;

const no_samples: Samples = .{ .assets = &.{}, .pcm = &.{}, .bank_pcm = &.{} };

// A held 220 Hz sawtooth at full gain, panned to the center.
fn sawEvent() format.Event {
    var song = test_song.TestSong.init(.{});
    song.sine(0, 0, 57, 1, 0, 48000);
    song.event(0)[ev.kind] = 2;
    return format.eventAt(song.event(0), 0);
}

fn startVoice(event: format.Event, chorus_memory: []f32) Voice {
    return Voice.start(event, 1, 1, no_samples, 48000, chorus_memory);
}

// RMS of the left channel over `frames` frames.
fn rms(voice: *Voice, frames: usize) f32 {
    var sum: f64 = 0;
    for (0..frames) |_| {
        const x = voice.render(no_samples, 48000)[0];
        sum += @as(f64, x) * x;
    }
    return @floatCast(@sqrt(sum / @as(f64, @floatFromInt(frames))));
}

test "postgain scales the voice after its shapers" {
    var plain = sawEvent();
    plain.distort = 40;
    plain.distort_curve = @backingInt(dsp.Curve.hard);
    var quiet = plain;
    quiet.postgain = 0.25;
    var lower = plain;
    lower.gain = 0.25;
    var a = startVoice(plain, &.{});
    var b = startVoice(quiet, &.{});
    var c = startVoice(lower, &.{});
    const full = rms(&a, 4800);
    // Postgain is a plain factor; gain feeds the clipper, which hides it.
    try testing.expectApproxEqRel(full * 0.25, rms(&b, 4800), 0.001);
    try testing.expect(rms(&c, 4800) > full * 0.5);
}

test "distortvol sets the level after the curve" {
    var event = sawEvent();
    event.distort = 3;
    var a = startVoice(event, &.{});
    event.distort_gain = 0.5;
    var b = startVoice(event, &.{});
    try testing.expectApproxEqRel(rms(&a, 4800) * 0.5, rms(&b, 4800), 0.001);
}

test "krush adds harmonics to a sine" {
    var event = sawEvent();
    event.kind = 0;
    var a = startVoice(event, &.{});
    event.krush = 0.8;
    event.krush_cutoff = 8000;
    var b = startVoice(event, &.{});
    // The S-curve squares the sine off, which raises its RMS.
    try testing.expect(rms(&b, 4800) > rms(&a, 4800) * 1.2);
}

test "a transient boost lifts the onset over the body" {
    var event = sawEvent();
    var plain = startVoice(event, &.{});
    event.transient_attack = 1;
    var shaped = startVoice(event, &.{});
    const onset = rms(&shaped, 480) / rms(&plain, 480);
    _ = rms(&shaped, 24000);
    _ = rms(&plain, 24000);
    const body = rms(&shaped, 480) / rms(&plain, 480);
    // The body of a low sawtooth still has an edge in every cycle.
    try testing.expect(onset > 1.5);
    try testing.expect(body < onset * 0.8);
}

test "resonance and drive change a ladder low-pass" {
    var event = sawEvent();
    event.cutoff = 880;
    event.filter_kind = 1;
    event.lp_resonance = 0;
    var flat = startVoice(event, &.{});
    event.lp_resonance = 8;
    var resonant = startVoice(event, &.{});
    event.drive = 4;
    var driven = startVoice(event, &.{});
    const base = rms(&flat, 9600);
    const peaked = rms(&resonant, 9600);
    try testing.expect(peaked > base * 1.05);
    try testing.expect(@abs(rms(&driven, 9600) - peaked) > peaked * 0.02);
}

test "FM moves every kind of oscillator" {
    for ([_]u8{ 0, 1, 2, 3, format.KIND_SUPERSAW, format.KIND_PULSE }) |kind| {
        var event = sawEvent();
        event.kind = kind;
        var plain = startVoice(event, &.{});
        event.fm_amount = 2;
        // Not 2: an even ratio leaves a square's edges where they were.
        event.fm_ratio = 3;
        var modulated = startVoice(event, &.{});
        var difference: f32 = 0;
        for (0..4800) |_| {
            difference += @abs(plain.render(no_samples, 48000)[0] - modulated.render(no_samples, 48000)[0]);
        }
        try testing.expect(difference / 4800 > 0.01);
    }
}

test "a pitch envelope of three octaves starts eight times too high" {
    var event = sawEvent();
    event.kind = 0;
    event.pitch_env = 36;
    event.pitch_attack = 0;
    event.pitch_decay = 0.5;
    event.pitch_sustain = 0;
    event.pitch_anchor = 0;
    var voice = startVoice(event, &.{});
    // 220 Hz * 8 = 1760 Hz: count the first few upward zero crossings.
    var crossings: usize = 0;
    var previous: f32 = 0;
    for (0..240) |_| {
        const x = voice.render(no_samples, 48000)[0];
        if (previous <= 0 and x > 0) crossings += 1;
        previous = x;
    }
    // 5 ms at about 1700 Hz.
    try testing.expect(crossings >= 8 and crossings <= 9);
}

test "the chorus mixes delayed copies over the voice" {
    const frames = Chorus.memoryFrames(48000);
    try testing.expectEqual(@as(usize, 2048), frames);
    var memory: [2048]f32 = @splat(1);
    var event = sawEvent();
    event.kind = 0;
    var dry = startVoice(event, &.{});
    event.chorus = 1;
    var wet = startVoice(event, &memory);
    // For the first 7 ms no tap has arrived: the voice is only halved.
    for (0..300) |_| {
        const a = dry.render(no_samples, 48000)[0];
        const b = wet.render(no_samples, 48000)[0];
        try testing.expectApproxEqAbs(a * 0.5, b, 1e-5);
    }
    // Then the taps arrive and the two differ by more than a factor.
    var difference: f32 = 0;
    for (0..4800) |_| {
        difference += @abs(dry.render(no_samples, 48000)[0] * 0.5 - wet.render(no_samples, 48000)[0]);
    }
    try testing.expect(difference / 4800 > 0.02);
    // A voice without chorus memory plays dry.
    try testing.expect(startVoice(event, &.{}).chorus == null);
}

test "a choked voice releases from where it is" {
    var event = sawEvent();
    event.release = 0.01;
    var voice = startVoice(event, &.{});
    _ = rms(&voice, 4800);
    voice.choke(48000);
    try testing.expectApproxEqAbs(@as(f32, 0.1), voice.gate, 1e-6);
    // Half-way through the 10 ms release it still sounds; after it, it ends.
    _ = rms(&voice, 240);
    try testing.expect(voice.active);
    _ = rms(&voice, 300);
    try testing.expect(!voice.active);
    // Choking again, or choking a voice past its gate, changes nothing.
    voice.choke(48000);
    try testing.expectApproxEqAbs(@as(f32, 0.1), voice.gate, 1e-6);
}

test "an ungated sample has no gate until it is choked" {
    var song = test_song.TestSong.init(.{});
    const samples: Samples = .{
        .assets = song.blob()[song.event_offset + format.EVENT_SIZE ..][0..format.ASSET_SIZE],
        .pcm = &test_song.pcm,
        .bank_pcm = &.{},
    };
    var voice = Voice.start(format.eventAt(song.event(0), 0), 1, 1, samples, 48000, &.{});
    try testing.expect(std.math.isInf(voice.gate));
    voice.choke(48000);
    try testing.expectEqual(@as(f32, 0), voice.gate);
}
