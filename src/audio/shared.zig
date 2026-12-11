//! What the game thread and the audio thread share. The game thread sends
//! `Command`s; the audio thread applies them at the start of each render and
//! answers with `Event`s. Everything else here is atomic status the game
//! thread reads. Nothing in this file locks.

const std = @import("std");
const effects = @import("effects.zig");
const source = @import("source.zig");
const spatial = @import("spatial.zig");
const Ring = @import("ring.zig").Ring;

/// Hard limits. `Config` may ask for fewer voices, never more.
pub const max_voices = 128;
pub const max_buses = 16;
pub const command_capacity = 4096;
/// A voice slot is reused only after the game thread has seen its ended
/// event, so at most one event per slot is ever in flight.
pub const event_capacity = 256;
comptime {
    std.debug.assert(event_capacity >= max_voices);
}

pub const VoiceRef = struct { index: u16, generation: u32 };

pub const VoiceParam = enum(u8) { volume, pan, pitch };
pub const BusParam = enum(u8) { volume, pan, pitch, muted, paused };

pub const Target = union(enum) { bus: u8, voice: VoiceRef };

pub const Play = struct {
    voice: VoiceRef,
    source: source.Source,
    bus: u8,
    volume: f32,
    pan: f32,
    pitch: f32,
    loop: bool,
    paused: bool,
    fade_in: f32,
    /// Where the voice is in the world; null is not positional.
    position: ?spatial.Vec3,
    /// The voice's own distances; 0 takes the listener's.
    near: f32,
    far: f32,
};

pub const Command = union(enum) {
    play: Play,
    stop: struct { voice: VoiceRef, fade: f32 },
    pause: struct { voice: VoiceRef, paused: bool, fade: f32 },
    voice_param: struct { voice: VoiceRef, param: VoiceParam, value: f32 },
    seek: struct { voice: VoiceRef, frame: u64 },
    /// Moves a voice, and makes it positional if it was not.
    voice_position: struct { voice: VoiceRef, position: spatial.Vec3 },
    /// Moves and turns the listener; see `spatial.Listener.orient`.
    listener: struct { position: spatial.Vec3, forward: spatial.Vec3, up: spatial.Vec3 },
    /// The distances of voices that set none.
    distances: struct { near: f32, far: f32 },
    bus_param: struct { bus: u8, param: BusParam, value: f32 },
    /// Puts an effect in a slot, or empties it with null. The game thread
    /// owns the effect and frees a detached one once `processed` passes the
    /// command.
    effect_attach: struct { target: Target, slot: u8, effect: ?*effects.Effect },
    effect_params: struct { target: Target, slot: u8, params: effects.Params },
};

pub const Event = union(enum) {
    /// The audio thread has let go of the voice and everything it holds.
    voice_ended: VoiceRef,
};

pub const VoiceStatus = struct {
    ended: std.atomic.Value(bool) = .init(false),
    /// Read position in source frames.
    position: std.atomic.Value(u64) = .init(0),
};

/// An f32 the audio thread writes and the game thread reads.
pub const AtomicF32 = struct {
    bits: std.atomic.Value(u32) = .init(0),

    pub fn store(self: *AtomicF32, value: f32) void {
        self.bits.store(@bitCast(value), .monotonic);
    }

    pub fn load(self: *const AtomicF32) f32 {
        return @bitCast(self.bits.load(.monotonic));
    }
};

pub const Shared = struct {
    commands: Ring(Command, command_capacity) = .{},
    events: Ring(Event, event_capacity) = .{},
    /// How many commands the audio thread has applied in total. A detached
    /// pointer is safe to free once this reaches the count at its detach.
    processed: std.atomic.Value(usize) = .init(0),
    /// Frames rendered since start; the engine's clock.
    frames: std.atomic.Value(u64) = .init(0),
    voices: [max_voices]VoiceStatus = @splat(.{}),
    bus_peak: [max_buses]AtomicF32 = @splat(.{}),
    master_rms: AtomicF32 = .{},
    active_voices: std.atomic.Value(u32) = .init(0),
};
