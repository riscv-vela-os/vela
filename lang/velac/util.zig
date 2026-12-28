//! Small shared utilities for the VelaLang compiler.
const std = @import("std");

pub const Allocator = std.mem.Allocator;
pub const Error = error{ OutOfMemory, CompileFailed };

pub fn alignUp(v: u64, a: u64) u64 {
    if (a <= 1) return v;
    return (v + (a - 1)) & ~(a - 1);
}

pub fn isPowerOfTwo(v: u64) bool {
    return v != 0 and (v & (v - 1)) == 0;
}

/// Append an unsigned decimal integer to a fixed buffer; returns the slice.
pub fn fmtU64(buf: []u8, v: u64) []const u8 {
    var i: usize = buf.len;
    var x = v;
    if (x == 0) {
        if (buf.len == 0) return buf;
        i -= 1;
        buf[i] = '0';
        return buf[i..];
    }
    while (x != 0 and i > 0) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(x % 10));
        x /= 10;
    }
    return buf[i..];
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
