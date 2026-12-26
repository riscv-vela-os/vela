//! Rolling history of derived metrics for the braille graphs.

const std = @import("std");
const model = @import("model.zig");
const ring = @import("ring.zig");

/// Number of samples kept per series (4 minutes at the default 1 s interval,
/// 24 s at the fastest 100 ms interval).
pub const HISTORY_LEN = 240;

pub const Ring = ring.Ring(HISTORY_LEN);

pub const History = struct {
    cpu: Ring = .{}, // total CPU usage, percent
    mem: Ring = .{}, // RAM used, percent
    swap: Ring = .{}, // swap used, percent
    net_rx: Ring = .{}, // aggregate receive rate, bytes/s
    net_tx: Ring = .{}, // aggregate transmit rate, bytes/s

    pub fn clear(self: *History) void {
        self.cpu.clear();
        self.mem.clear();
        self.swap.clear();
        self.net_rx.clear();
        self.net_tx.clear();
    }

    /// Append one sample derived from the latest snapshot.
    pub fn push(self: *History, snap: *const model.Snapshot) void {
        self.cpu.push(snap.cpu_total.total);
        self.mem.push(snap.mem.usedPct());
        self.swap.push(snap.mem.swapPct());

        var rx: f64 = 0;
        var tx: f64 = 0;
        for (snap.nets.items) |net| {
            rx += net.rx_bps;
            tx += net.tx_bps;
        }
        self.net_rx.push(f64ToF32(rx));
        self.net_tx.push(f64ToF32(tx));
    }

    /// Peak aggregate RX rate in the stored window (bytes/s).
    pub fn rxPeak(self: *const History) f64 {
        return @floatCast(self.net_rx.maxValue());
    }

    pub fn txPeak(self: *const History) f64 {
        return @floatCast(self.net_tx.maxValue());
    }
};

fn f64ToF32(v: f64) f32 {
    if (std.math.isNan(v) or std.math.isInf(v) or v <= 0) return 0;
    const cap: f64 = @floatCast(std.math.floatMax(f32));
    return @floatCast(@min(v, cap));
}

test "history pushes CPU, memory, swap and network aggregates" {
    var snap: model.Snapshot = .{};
    defer snap.deinit(std.testing.allocator);

    snap.cpu_total = .{ .total = 42.5, .valid = true };
    snap.mem = .{ .total_kb = 1000, .available_kb = 400, .swap_total_kb = 100, .swap_free_kb = 50 };
    try snap.nets.append(std.testing.allocator, .{ .rx_bps = 1000, .tx_bps = 500 });
    try snap.nets.append(std.testing.allocator, .{ .rx_bps = 500, .tx_bps = 250 });

    var hist: History = .{};
    hist.push(&snap);
    hist.push(&snap);

    var tmp: [HISTORY_LEN]f32 = undefined;
    try std.testing.expectEqualSlices(f32, &[_]f32{ 42.5, 42.5 }, hist.cpu.copyOldest(&tmp));
    try std.testing.expectEqualSlices(f32, &[_]f32{ 60.0, 60.0 }, hist.mem.copyOldest(&tmp));
    try std.testing.expectEqualSlices(f32, &[_]f32{ 50.0, 50.0 }, hist.swap.copyOldest(&tmp));
    try std.testing.expectEqualSlices(f32, &[_]f32{ 1500.0, 1500.0 }, hist.net_rx.copyOldest(&tmp));
    try std.testing.expectEqualSlices(f32, &[_]f32{ 750.0, 750.0 }, hist.net_tx.copyOldest(&tmp));
    try std.testing.expectApproxEqAbs(@as(f64, 1500.0), hist.rxPeak(), 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 750.0), hist.txPeak(), 0.01);

    // A sample with no interfaces resets the aggregate rate to zero.
    snap.nets.clearRetainingCapacity();
    hist.push(&snap);
    try std.testing.expectEqualSlices(f32, &[_]f32{0.0}, hist.net_rx.copyOldest(&tmp)[2..]);

    hist.clear();
    try std.testing.expectEqual(@as(usize, 0), hist.cpu.len);
    try std.testing.expectEqual(@as(usize, 0), hist.mem.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), hist.rxPeak(), 0.001);
}
