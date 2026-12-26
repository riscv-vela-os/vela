//! Fixed-capacity history ring buffer for time-series graphs.

const std = @import("std");

pub fn Ring(comptime capacity: usize) type {
    comptime {
        if (capacity == 0) @compileError("Ring capacity must be > 0");
    }
    return struct {
        const Self = @This();

        buf: [capacity]f32 = @splat(0),
        /// Next write position.
        head: usize = 0,
        /// Number of valid samples (<= capacity).
        len: usize = 0,

        pub fn push(self: *Self, v: f32) void {
            self.buf[self.head] = if (std.math.isNan(v) or std.math.isInf(v)) 0 else v;
            self.head = (self.head + 1) % capacity;
            if (self.len < capacity) self.len += 1;
        }

        pub fn clear(self: *Self) void {
            self.* = .{};
        }

        /// Copy samples oldest -> newest into `out`, returning the filled prefix.
        pub fn copyOldest(self: *const Self, out: *[capacity]f32) []const f32 {
            const start = if (self.len < capacity) 0 else self.head;
            const first_chunk = @min(self.len, capacity - start);
            @memcpy(out[0..first_chunk], self.buf[start .. start + first_chunk]);
            const remaining = self.len - first_chunk;
            if (remaining > 0) {
                @memcpy(out[first_chunk .. first_chunk + remaining], self.buf[0..remaining]);
            }
            return out[0..self.len];
        }

        pub fn newest(self: *const Self) f32 {
            if (self.len == 0) return 0;
            const idx = (self.head + capacity - 1) % capacity;
            return self.buf[idx];
        }

        pub fn maxValue(self: *const Self) f32 {
            var m: f32 = 0;
            for (self.buf[0..self.len]) |v| {
                if (v > m) m = v;
            }
            return m;
        }
    };
}

test "ring keeps newest samples in chronological order" {
    const R = Ring(4);
    var r: R = .{};
    try std.testing.expectEqual(@as(usize, 0), r.len);
    try std.testing.expectEqual(@as(f32, 0), r.newest());

    r.push(1);
    r.push(2);
    r.push(3);
    var out: [4]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &[_]f32{ 1, 2, 3 }, r.copyOldest(&out));
    try std.testing.expectEqual(@as(f32, 3), r.newest());

    r.push(4);
    r.push(5); // overwrites 1
    try std.testing.expectEqualSlices(f32, &[_]f32{ 2, 3, 4, 5 }, r.copyOldest(&out));
    try std.testing.expectEqual(@as(f32, 5), r.newest());
    try std.testing.expectEqual(@as(f32, 5), r.maxValue());

    r.clear();
    try std.testing.expectEqual(@as(usize, 0), r.len);
    try std.testing.expectEqual(@as(usize, 0), r.copyOldest(&out).len);
}

test "ring sanitizes NaN and infinity" {
    const R = Ring(3);
    var r: R = .{};
    r.push(std.math.nan(f32));
    r.push(std.math.inf(f32));
    r.push(7.0);
    var out: [3]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &[_]f32{ 0, 0, 7 }, r.copyOldest(&out));
}
