//! 3D positional audio: how loud and how far to one side a voice at a
//! position sounds to the listener. Pure math, run by the mixer once per
//! voice per block; the result joins the voice's own volume and pan in its
//! target gains, so motion ramps like any other gain change.
//!
//! Coordinates are right-handed, as in goose_gfx and OpenGL: the default
//! listener faces -Z with +Y up, so +X is to its right. Stereo has no
//! front/back or up/down cue, so only the side a voice is on and its distance
//! are heard.

const std = @import("std");

pub const Vec3 = @Vector(3, f32);

pub const default_near: f32 = 1;
pub const default_far: f32 = 50;
pub const default_forward: Vec3 = .{ 0, 0, -1 };
pub const default_up: Vec3 = .{ 0, 1, 0 };

/// What a positional voice adds to its own volume and pan.
pub const Placement = struct {
    /// 1 within `near`, falling to 0 at `far`.
    gain: f32,
    /// -1 left .. 1 right, to add to the voice's pan.
    pan: f32,
};

pub const Listener = struct {
    position: Vec3 = @splat(0),
    /// Unit vector to the listener's right: `forward × up`.
    right: Vec3 = .{ 1, 0, 0 },
    /// The distances of a voice that sets none, in world units.
    near: f32 = default_near,
    far: f32 = default_far,

    /// Turns the listener to face `forward` with `up` overhead. Either one
    /// zero, or the two parallel, leaves the facing as it was.
    pub fn orient(self: *Listener, forward: Vec3, up: Vec3) void {
        const r = cross(forward, up);
        const len = @sqrt(dot(r, r));
        if (!(len > 1e-6) or !std.math.isFinite(len)) return;
        self.right = r / @as(Vec3, @splat(len));
    }

    /// Places a voice at `position`. A `near` or `far` of 0 takes the
    /// listener's.
    ///
    /// The gain is 1 within `near`, then `(1 - t)^2` with
    /// `t = (d - near) / (far - near)`, and 0 from `far` on. The pan is the
    /// offset along the listener's right over `max(d, near)`: a source within
    /// `near` moves across the centre instead of jumping from side to side.
    pub fn place(self: Listener, position: Vec3, near: f32, far: f32) Placement {
        const n = if (near > 0) near else self.near;
        const f = if (far > 0) far else self.far;
        const offset = position - self.position;
        const d = @sqrt(dot(offset, offset));

        // The order of these tests also covers a `far` at or inside `near`.
        const gain: f32 = if (d <= n) 1 else if (d >= f) 0 else blk: {
            const t = (d - n) / (f - n);
            break :blk (1 - t) * (1 - t);
        };
        const span = @max(d, n);
        const pan: f32 = if (span > 0) std.math.clamp(dot(offset, self.right) / span, -1, 1) else 0;
        return .{ .gain = gain, .pan = pan };
    }
};

fn dot(a: Vec3, b: Vec3) f32 {
    return @reduce(.Add, a * b);
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

const testing = std.testing;

test "a voice is at full level within near and silent from far on" {
    const l: Listener = .{};
    try testing.expectEqual(@as(f32, 1), l.place(.{ 0, 0, 0 }, 0, 0).gain);
    try testing.expectEqual(@as(f32, 1), l.place(.{ 0.6, 0, -0.8 }, 0, 0).gain);
    // Halfway from near to far: (1 - 0.5)^2.
    try testing.expectApproxEqAbs(@as(f32, 0.25), l.place(.{ 25.5, 0, 0 }, 0, 0).gain, 1e-6);
    try testing.expectEqual(@as(f32, 0), l.place(.{ 0, 50, 0 }, 0, 0).gain);
    try testing.expectEqual(@as(f32, 0), l.place(.{ -300, 0, 400 }, 0, 0).gain);
}

test "distance is measured in all three axes" {
    const l: Listener = .{ .position = .{ 1, 2, 3 } };
    // (3, 4, 12) from the listener is 13 away.
    const p = l.place(.{ 4, 6, 15 }, 0, 25);
    const t: f32 = (13.0 - 1.0) / (25.0 - 1.0);
    try testing.expectApproxEqAbs((1 - t) * (1 - t), p.gain, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 3.0 / 13.0), p.pan, 1e-6);
}

test "a voice's own distances replace the listener's" {
    const l: Listener = .{ .position = .{ 10, 0, 10 } };
    try testing.expectEqual(@as(f32, 1), l.place(.{ 14, 0, 10 }, 5, 0).gain);
    try testing.expectApproxEqAbs(@as(f32, 0.25), l.place(.{ 10, 0, 17.5 }, 5, 10).gain, 1e-6);
    try testing.expectEqual(@as(f32, 0), l.place(.{ 20, 0, 10 }, 0, 10).gain);
    // A far inside near is a hard edge at near, not a division by zero.
    try testing.expectEqual(@as(f32, 1), l.place(.{ 12, 0, 10 }, 4, 2).gain);
    try testing.expectEqual(@as(f32, 0), l.place(.{ 15, 0, 10 }, 4, 2).gain);
}

test "a voice pans to its side of the listener and is centred on it" {
    const l: Listener = .{ .position = .{ 3, 0, 0 } };
    try testing.expectEqual(@as(f32, 0), l.place(.{ 3, 0, 0 }, 0, 0).pan);
    // Straight ahead, behind, above and below are all centred.
    try testing.expectEqual(@as(f32, 0), l.place(.{ 3, 0, -20 }, 0, 0).pan);
    try testing.expectEqual(@as(f32, 0), l.place(.{ 3, 0, 20 }, 0, 0).pan);
    try testing.expectEqual(@as(f32, 0), l.place(.{ 3, 20, 0 }, 0, 0).pan);
    try testing.expectEqual(@as(f32, -1), l.place(.{ -7, 0, 0 }, 0, 0).pan);
    try testing.expectEqual(@as(f32, 1), l.place(.{ 13, 0, 0 }, 0, 0).pan);
    // Within near, the pan grows with the offset instead of jumping.
    try testing.expectApproxEqAbs(@as(f32, 0.5), l.place(.{ 3.5, 0, 0 }, 0, 0).pan, 1e-6);
    // On a diagonal it is the right-hand share of the distance.
    try testing.expectApproxEqAbs(@as(f32, -0.6), l.place(.{ 0, 0, -4 }, 0, 0).pan, 1e-6);
    // A zero near does not divide by zero at the listener.
    const flat: Listener = .{ .near = 0 };
    try testing.expectEqual(@as(f32, 0), flat.place(.{ 0, 0, 0 }, 0, 0).pan);
}

test "turning the listener turns the sides" {
    var l: Listener = .{};
    // Facing +Z with +Y up, right is -X.
    l.orient(.{ 0, 0, 1 }, .{ 0, 1, 0 });
    try testing.expectEqual(@as(f32, -1), l.place(.{ 10, 0, 0 }, 0, 0).pan);
    // Facing +X, right is +Z; the vectors need not be unit length.
    l.orient(.{ 4, 0, 0 }, .{ 0, 2, 0 });
    try testing.expectApproxEqAbs(@as(f32, 1), l.place(.{ 0, 0, 10 }, 0, 0).pan, 1e-6);
    // Parallel or zero vectors keep the facing.
    l.orient(.{ 0, 1, 0 }, .{ 0, 1, 0 });
    l.orient(.{ 0, 0, 0 }, .{ 0, 1, 0 });
    try testing.expectApproxEqAbs(@as(f32, 1), l.place(.{ 0, 0, 10 }, 0, 0).pan, 1e-6);
}
