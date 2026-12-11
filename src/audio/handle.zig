//! Generational handles. A handle packs a slot index and the slot's
//! generation into a u64, so a stale handle (its slot freed and reused) is
//! rejected instead of reaching the new occupant. Zero is never valid.

const std = @import("std");

/// A distinct handle type per resource kind, so a sound cannot be passed
/// where a voice is expected.
pub fn Handle(comptime kind: @EnumLiteral()) type {
    _ = kind;
    return enum(u64) {
        none = 0,
        _,

        const Self = @This();

        pub fn make(slot: u32, gen: u32) Self {
            return @fromBackingInt(@intCast(@as(u64, gen) << 32 | slot));
        }

        pub fn index(self: Self) u32 {
            return @truncate(@backingInt(self));
        }

        pub fn generation(self: Self) u32 {
            return @truncate(@backingInt(self) >> 32);
        }
    };
}

/// Game-thread bookkeeping for a fixed set of slots: which are in use and at
/// which generation. The slot data itself lives wherever the owner keeps it.
pub fn Slots(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        generations: [capacity]u32 = @splat(0),
        used: [capacity]bool = @splat(false),
        free_stack: [capacity]u32 = undefined,
        free_count: usize = 0,

        pub fn init(self: *Self, count: usize) void {
            std.debug.assert(count <= capacity);
            self.* = .{};
            // Pop order hands out low indices first.
            var i = count;
            while (i > 0) {
                i -= 1;
                self.free_stack[self.free_count] = @intCast(i);
                self.free_count += 1;
            }
        }

        pub fn alloc(self: *Self) ?struct { index: u32, generation: u32 } {
            if (self.free_count == 0) return null;
            self.free_count -= 1;
            const index = self.free_stack[self.free_count];
            // Skip 0 so a fresh slot never encodes the null handle.
            self.generations[index] +%= 1;
            if (self.generations[index] == 0) self.generations[index] = 1;
            self.used[index] = true;
            return .{ .index = index, .generation = self.generations[index] };
        }

        pub fn free(self: *Self, index: u32) void {
            std.debug.assert(self.used[index]);
            self.used[index] = false;
            self.free_stack[self.free_count] = index;
            self.free_count += 1;
        }

        /// The slot index if the handle is current.
        pub fn resolve(self: *const Self, index: u32, generation: u32) ?u32 {
            if (index >= capacity or generation == 0) return null;
            if (!self.used[index] or self.generations[index] != generation) return null;
            return index;
        }
    };
}

test "a stale handle does not resolve after its slot is reused" {
    var slots: Slots(2) = .{};
    slots.init(2);
    const a = slots.alloc().?;
    slots.free(a.index);
    const b = slots.alloc().?;
    try std.testing.expectEqual(a.index, b.index);
    try std.testing.expect(slots.resolve(a.index, a.generation) == null);
    try std.testing.expect(slots.resolve(b.index, b.generation) != null);

    const Sound = Handle(.sound);
    const h = Sound.make(b.index, b.generation);
    try std.testing.expect(h != .none);
    try std.testing.expectEqual(b.index, h.index());
    try std.testing.expectEqual(b.generation, h.generation());
}
