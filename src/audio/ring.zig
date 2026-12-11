//! A fixed-capacity single-producer, single-consumer queue. The game thread
//! sends commands to the audio thread through one, and the audio thread sends
//! events back through another. Neither side locks or allocates.

const std = @import("std");

pub fn Ring(comptime T: type, comptime capacity: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity));
    const mask = capacity - 1;

    return struct {
        const Self = @This();

        items: [capacity]T = undefined,
        // Monotonic counters; their difference is the fill level.
        head: std.atomic.Value(usize) = .init(0),
        tail: std.atomic.Value(usize) = .init(0),

        /// Producer side. False when the queue is full.
        pub fn push(self: *Self, item: T) bool {
            const head = self.head.load(.monotonic);
            if (head -% self.tail.load(.acquire) == capacity) return false;
            self.items[head & mask] = item;
            self.head.store(head +% 1, .release);
            return true;
        }

        /// Consumer side.
        pub fn pop(self: *Self) ?T {
            const tail = self.tail.load(.monotonic);
            if (tail == self.head.load(.acquire)) return null;
            const item = self.items[tail & mask];
            self.tail.store(tail +% 1, .release);
            return item;
        }

        /// How many items the producer has pushed in total.
        pub fn pushed(self: *const Self) usize {
            return self.head.load(.monotonic);
        }
    };
}

test "a ring keeps order and reports full" {
    var ring: Ring(u32, 4) = .{};
    for (0..4) |i| try std.testing.expect(ring.push(@intCast(i)));
    try std.testing.expect(!ring.push(99));
    for (0..4) |i| try std.testing.expectEqual(@as(?u32, @intCast(i)), ring.pop());
    try std.testing.expectEqual(@as(?u32, null), ring.pop());
    try std.testing.expect(ring.push(7));
    try std.testing.expectEqual(@as(?u32, 7), ring.pop());
}
