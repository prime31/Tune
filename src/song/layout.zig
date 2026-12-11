//! How the song core lays out the buffers of one allocation. A plan counts
//! the bytes of every buffer before anything is allocated; a fixed-buffer
//! allocator then hands them out of one block of that size.
const std = @import("std");

/// Buffers are laid out on this boundary, so a plan can count bytes without
/// knowing where each buffer will start.
pub const alignment = 16;

/// The bytes `count` values of `T` take in a block-aligned allocator.
pub fn bytes(comptime T: type, count: usize) usize {
    comptime std.debug.assert(@alignOf(T) <= alignment);
    return std.mem.alignForward(usize, count * @sizeOf(T), alignment);
}
