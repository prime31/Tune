//! Cues and cue sets: game policy on top of the engine, kept out of it.
//!
//! A cue is a named-by-handle sound event: a list of variants (sounds or
//! sfxr presets), a bus, volume/pitch/pan ranges rolled per trigger, a
//! cooldown, a voice cap with a steal policy and the distances of its
//! positional triggers. A cue set is a scene-scoped
//! bank: it owns the sounds loaded into it and the cues created in it, and
//! destroying it stops and frees them all.
//!
//! Semantics:
//! - Cooldown: a trigger less than `cooldown` seconds of audio time after
//!   the cue's last successful trigger is rejected.
//! - Voice cap: `max_voices` live voices per cue (0 is no cap). At the cap,
//!   `.oldest` fades out the oldest and plays, `.reject` plays nothing.
//! - Variants: with more than one, the same one never plays twice running.

const std = @import("std");
const engine_mod = @import("engine.zig");
const handle = @import("handle.zig");
const sfxr = @import("sfxr.zig");

const Engine = engine_mod.Engine;
const Sound = engine_mod.Sound;
const Voice = engine_mod.Voice;
const Bus = engine_mod.Bus;

pub const Cue = handle.Handle(.cue);
pub const CueSet = handle.Handle(.cue_set);

pub const max_cues = 1024;
pub const max_sets = 64;

pub const Range = struct {
    min: f32,
    max: f32,

    fn roll(r: Range, random: std.Random) f32 {
        return r.min + (r.max - r.min) * random.float(f32);
    }
};

pub const Steal = enum(u8) { oldest, reject };

pub const Variant = union(enum) {
    sound: Sound,
    sfxr: sfxr.Preset,
    sfxr_params: sfxr.Params,
};

pub const CueOptions = struct {
    bus: Bus = .sfx,
    volume: Range = .{ .min = 1, .max = 1 },
    pitch: Range = .{ .min = 1, .max = 1 },
    pan: Range = .{ .min = 0, .max = 0 },
    cooldown: f32 = 0,
    max_voices: u16 = 0,
    steal: Steal = .oldest,
    loop: bool = false,
    /// The distances of a trigger with `playAt`; 0 takes the engine's.
    near: f32 = 0,
    far: f32 = 0,
};

const CueEntry = struct {
    set: u32,
    options: CueOptions,
    variants: std.ArrayList(Variant) = .empty,
    /// Voices this cue started that may still sound, oldest first.
    voices: std.ArrayList(Voice) = .empty,
    last_variant: ?usize = null,
    last_time: ?f64 = null,
};

const SetEntry = struct {
    sounds: std.ArrayList(Sound) = .empty,
};

pub const Cues = struct {
    allocator: std.mem.Allocator,
    engine: *Engine,
    prng: std.Random.DefaultPrng,
    cue_slots: handle.Slots(max_cues) = .{},
    cues: [max_cues]CueEntry = undefined,
    set_slots: handle.Slots(max_sets) = .{},
    sets: [max_sets]SetEntry = undefined,

    pub fn create(allocator: std.mem.Allocator, engine: *Engine, seed: u64) !*Cues {
        const self = try allocator.create(Cues);
        self.* = .{ .allocator = allocator, .engine = engine, .prng = .init(seed) };
        self.cue_slots.init(max_cues);
        self.set_slots.init(max_sets);
        return self;
    }

    /// Destroys every set. The engine must still exist.
    pub fn destroy(self: *Cues) void {
        for (0..max_sets) |i| {
            if (self.set_slots.used[i]) self.destroySetIndex(@intCast(i));
        }
        self.allocator.destroy(self);
    }

    // --- sets ----------------------------------------------------------

    pub fn createSet(self: *Cues) ?CueSet {
        const slot = self.set_slots.alloc() orelse {
            self.engine.setError("too many cue sets");
            return null;
        };
        self.sets[slot.index] = .{};
        return CueSet.make(slot.index, slot.generation);
    }

    /// Stops the set's cues, then frees its cues and unloads its sounds.
    pub fn destroySet(self: *Cues, set: CueSet) void {
        const i = self.set_slots.resolve(set.index(), set.generation()) orelse return;
        self.destroySetIndex(i);
    }

    fn destroySetIndex(self: *Cues, i: u32) void {
        for (0..max_cues) |c| {
            if (self.cue_slots.used[c] and self.cues[c].set == i) self.destroyCueIndex(@intCast(c));
        }
        const s = &self.sets[i];
        for (s.sounds.items) |sound| self.engine.unload(sound);
        s.sounds.deinit(self.allocator);
        self.set_slots.free(i);
    }

    /// Loads an Ogg file owned by the set: it is unloaded with the set.
    pub fn loadOgg(self: *Cues, set: CueSet, bytes: []const u8, opts: engine_mod.LoadOptions) !Sound {
        const i = self.set_slots.resolve(set.index(), set.generation()) orelse {
            self.engine.setError("no such cue set");
            return error.NoSuchSet;
        };
        return self.loadIntoSet(i, bytes, opts);
    }

    fn loadIntoSet(self: *Cues, i: u32, bytes: []const u8, opts: engine_mod.LoadOptions) !Sound {
        try self.sets[i].sounds.ensureUnusedCapacity(self.allocator, 1);
        const sound = try self.engine.loadOgg(bytes, opts);
        self.sets[i].sounds.appendAssumeCapacity(sound);
        return sound;
    }

    // --- cues ----------------------------------------------------------

    pub fn createCue(self: *Cues, set: CueSet, opts: CueOptions) ?Cue {
        const s = self.set_slots.resolve(set.index(), set.generation()) orelse {
            self.engine.setError("no such cue set");
            return null;
        };
        const slot = self.cue_slots.alloc() orelse {
            self.engine.setError("too many cues");
            return null;
        };
        self.cues[slot.index] = .{ .set = s, .options = opts };
        return Cue.make(slot.index, slot.generation);
    }

    pub fn destroyCue(self: *Cues, cue: Cue) void {
        const i = self.resolve(cue) orelse return;
        self.destroyCueIndex(i);
    }

    fn destroyCueIndex(self: *Cues, i: u32) void {
        const c = &self.cues[i];
        for (c.voices.items) |v| self.engine.stop(v, engine_mod.default_fade);
        c.voices.deinit(self.allocator);
        c.variants.deinit(self.allocator);
        self.cue_slots.free(i);
    }

    fn resolve(self: *const Cues, cue: Cue) ?u32 {
        return self.cue_slots.resolve(cue.index(), cue.generation());
    }

    pub fn addVariant(self: *Cues, cue: Cue, variant: Variant) bool {
        const i = self.resolve(cue) orelse return false;
        self.cues[i].variants.append(self.allocator, variant) catch return false;
        return true;
    }

    /// Loads an Ogg file into the cue's own set and adds it as a variant.
    pub fn addOgg(self: *Cues, cue: Cue, bytes: []const u8, opts: engine_mod.LoadOptions) !Sound {
        const i = self.resolve(cue) orelse {
            self.engine.setError("no such cue");
            return error.NoSuchCue;
        };
        const c = &self.cues[i];
        try c.variants.ensureUnusedCapacity(self.allocator, 1);
        const sound = try self.loadIntoSet(c.set, bytes, opts);
        c.variants.appendAssumeCapacity(.{ .sound = sound });
        return sound;
    }

    /// The cue's options, to read or change in place.
    pub fn options(self: *Cues, cue: Cue) ?*CueOptions {
        const i = self.resolve(cue) orelse return null;
        return &self.cues[i].options;
    }

    /// Triggers the cue. Null when it is cooling down, at its cap with
    /// `.reject`, has no variants, or no voice is free; see the engine's
    /// `lastError`.
    pub fn play(self: *Cues, cue: Cue) ?Voice {
        return self.trigger(cue, null);
    }

    /// Triggers the cue at a place in the world, as a positional voice with
    /// the cue's `near` and `far`. Null as for `play`.
    pub fn playAt(self: *Cues, cue: Cue, position: engine_mod.Vec3) ?Voice {
        return self.trigger(cue, position);
    }

    fn trigger(self: *Cues, cue: Cue, position: ?engine_mod.Vec3) ?Voice {
        const i = self.resolve(cue) orelse {
            self.engine.setError("no such cue");
            return null;
        };
        const c = &self.cues[i];
        const o = c.options;
        const now = self.engine.time();
        if (c.last_time) |t| {
            if (now - t < o.cooldown) {
                self.engine.setError("the cue is cooling down");
                return null;
            }
        }
        if (c.variants.items.len == 0) {
            self.engine.setError("the cue has no variants");
            return null;
        }

        self.prune(c);
        if (o.max_voices > 0 and c.voices.items.len >= o.max_voices) {
            if (o.steal == .reject) {
                self.engine.setError("the cue is at its voice cap");
                return null;
            }
            self.engine.stop(c.voices.orderedRemove(0), engine_mod.default_fade);
        }
        c.voices.ensureUnusedCapacity(self.allocator, 1) catch {
            self.engine.setError("out of memory");
            return null;
        };

        const random = self.prng.random();
        const pick = pickVariant(random, c.variants.items.len, c.last_variant);
        const opts: engine_mod.PlayOptions = .{
            .bus = o.bus,
            .volume = o.volume.roll(random),
            .pitch = o.pitch.roll(random),
            .pan = o.pan.roll(random),
            .loop = o.loop,
            .position = position,
            .near = o.near,
            .far = o.far,
        };
        const voice = switch (c.variants.items[pick]) {
            .sound => |s| self.engine.play(s, opts),
            .sfxr => |p| self.engine.playSfxrPreset(p, opts),
            .sfxr_params => |p| self.engine.playSfxr(p, opts),
        } orelse return null;
        c.voices.appendAssumeCapacity(voice);
        c.last_variant = pick;
        c.last_time = now;
        return voice;
    }

    /// Fades out every voice the cue started.
    pub fn stop(self: *Cues, cue: Cue, fade: f32) void {
        const i = self.resolve(cue) orelse return;
        const c = &self.cues[i];
        for (c.voices.items) |v| self.engine.stop(v, fade);
        c.voices.clearRetainingCapacity();
    }

    /// Voices the cue started that are still sounding.
    pub fn liveVoices(self: *Cues, cue: Cue) usize {
        const i = self.resolve(cue) orelse return 0;
        self.prune(&self.cues[i]);
        return self.cues[i].voices.items.len;
    }

    fn prune(self: *Cues, c: *CueEntry) void {
        var k: usize = 0;
        while (k < c.voices.items.len) {
            if (self.engine.isAlive(c.voices.items[k])) {
                k += 1;
            } else {
                _ = c.voices.orderedRemove(k);
            }
        }
    }
};

/// A uniform pick that never repeats `last` when there is a choice.
fn pickVariant(random: std.Random, count: usize, last: ?usize) usize {
    if (count <= 1) return 0;
    const prev = last orelse return random.uintLessThan(usize, count);
    const r = random.uintLessThan(usize, count - 1);
    return if (r >= prev) r + 1 else r;
}

test "variant picks never repeat when there is a choice" {
    var prng = std.Random.DefaultPrng.init(3);
    var last: ?usize = null;
    var seen: [3]bool = @splat(false);
    for (0..300) |_| {
        const p = pickVariant(prng.random(), 3, last);
        if (last) |l| try std.testing.expect(p != l);
        seen[p] = true;
        last = p;
    }
    try std.testing.expect(seen[0] and seen[1] and seen[2]);
    try std.testing.expectEqual(@as(usize, 0), pickVariant(prng.random(), 1, 0));
}
