//! The shapes Goose passes across `extern fn`: a slice is `{ data, len }`
//! with an i64 length. Handles are u64, and 0 is null. An options struct
//! crosses by value, as an `extern struct` that mirrors the Goose one; see
//! `checkByValue`.

const std = @import("std");

pub const U8Slice = extern struct {
    data: ?[*]u8,
    len: i64,

    /// The bytes, or null for a null or empty slice.
    pub fn bytes(self: U8Slice) ?[]u8 {
        const p = self.data orelse return null;
        if (self.len <= 0) return null;
        return p[0..@intCast(self.len)];
    }
};

pub const F32Slice = extern struct {
    data: ?[*]f32,
    len: i64,

    pub fn floats(self: F32Slice) ?[]f32 {
        const p = self.data orelse return null;
        if (self.len <= 0) return null;
        return p[0..@intCast(self.len)];
    }
};

/// Copies as much of `text` as fits, without a terminator, and returns the
/// full length so a caller can tell it was cut.
pub fn copyText(out: U8Slice, text: []const u8) i64 {
    if (out.bytes()) |dst| {
        const n = @min(dst.len, text.len);
        @memcpy(dst[0..n], text[0..n]);
    }
    return @intCast(text.len);
}

/// Checks the mirror of a Goose struct that crosses by value. Goose packs
/// its structs, so the mirror declares every field `align(1)`, in the Goose
/// order, and `size` is the sum of its fields.
///
/// It must be over 16 bytes. Every C ABI we build for passes such a struct
/// in memory, packed or not. Smaller ones go in registers under rules that
/// differ for unaligned fields, so pass one that small as scalars instead.
pub fn checkByValue(comptime T: type, comptime size: usize) void {
    if (@sizeOf(T) != size or @alignOf(T) != 1)
        @compileError(@typeName(T) ++ " does not have its packed Goose layout");
    if (size <= 16)
        @compileError(@typeName(T) ++ " is too small to cross by value");
}
