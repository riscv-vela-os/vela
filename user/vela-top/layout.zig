//! Responsive dashboard layout. Pure geometry, unit tested for bounds and
//! non-overlap.
//!
//! Two modes:
//!   * two_col (cols >= 80, rows >= 24): left column CPU+memory, right column
//!     network+storage, full-width process table below.
//!   * stacked (cols >= MIN_COLS, rows >= MIN_ROWS): CPU, memory, optional
//!     compact network, process table; storage is hidden.
//!
//! Below MIN_COLS × MIN_ROWS the UI draws a "terminal too small" notice.

const std = @import("std");
const canvas = @import("canvas.zig");

pub const Rect = canvas.Rect;

pub const MIN_COLS: i32 = 64;
pub const MIN_ROWS: i32 = 20;

pub const TWO_COL_MIN_COLS: i32 = 80;
pub const TWO_COL_MIN_ROWS: i32 = 24;

pub const Mode = enum { two_col, stacked };

pub const Layout = struct {
    mode: Mode = .stacked,
    header: Rect = .{},
    cpu: Rect = .{},
    mem: Rect = .{},
    /// Hidden panels have an empty rect (`w == 0 or h == 0`).
    net: Rect = .{},
    fs: Rect = .{},
    proc: Rect = .{},
    footer: Rect = .{},

    pub fn netVisible(self: Layout) bool {
        return !self.net.isEmpty();
    }

    pub fn fsVisible(self: Layout) bool {
        return !self.fs.isEmpty();
    }
};

pub fn isTooSmall(cols: i32, rows: i32) bool {
    return cols < MIN_COLS or rows < MIN_ROWS;
}

pub fn modeFor(cols: i32, rows: i32) Mode {
    if (cols >= TWO_COL_MIN_COLS and rows >= TWO_COL_MIN_ROWS) return .two_col;
    return .stacked;
}

pub const CoreGrid = struct {
    cols_per_row: i32,
    gauge_w: i32,
    gap: i32,
};

/// Grid geometry for per-core gauges inside `inner_w` content columns.
/// Gauges are at least 12 cells wide ("c0 ████  42%"); wider gauges switch
/// to full "cpuN" labels and longer bars.
pub const gauge_min_w: i32 = 12;
pub const gauge_gap: i32 = 2;

pub fn coreGrid(inner_w: i32, core_count: usize) CoreGrid {
    const w = @max(inner_w, 1);
    var per_row = @divFloor(w + gauge_gap, gauge_min_w + gauge_gap);
    per_row = @max(per_row, 1);
    // Never compute more columns than there are cores (keeps gauges wide when
    // a machine has only a few cores). Clamp the count so absurd inputs cannot
    // overflow the i32 conversion.
    const n: i32 = @intCast(@min(core_count, 1024));
    if (n > 0) {
        per_row = @min(per_row, n);
    }
    const used_gaps = gauge_gap * (per_row - 1);
    const gauge_w = @max(1, @divFloor(w - used_gaps, per_row));
    return .{ .cols_per_row = per_row, .gauge_w = gauge_w, .gap = gauge_gap };
}

fn coreGridRows(inner_w: i32, core_count: usize) i32 {
    const n: i32 = @intCast(@min(core_count, 1024));
    if (n <= 0) return 1;
    const grid = coreGrid(inner_w, core_count);
    return @divFloor(n + grid.cols_per_row - 1, grid.cols_per_row);
}

pub fn compute(cols: i32, rows: i32, core_count: usize) Layout {
    const header = Rect{ .x = 0, .y = 0, .w = cols, .h = 3 };
    const footer = Rect{ .x = 0, .y = rows - 1, .w = cols, .h = 1 };
    const body_y: i32 = 3;
    const body_h: i32 = rows - 4;
    var lay: Layout = .{ .mode = modeFor(cols, rows), .header = header, .footer = footer };

    if (lay.mode == .two_col) {
        // Process table gets 36% of the body, clamped so the panels above keep
        // at least 14 rows and the table keeps 4..16 rows.
        const proc_hi = @max(6, @min(body_h - 14, 16));
        const proc_h = std.math.clamp(@divFloor(body_h * 36, 100), 6, proc_hi);
        const mid_h = body_h - proc_h; // >= 14

        // Left column (CPU + memory) is slightly wider than the right one.
        const left_w = @divFloor(cols * 55, 100);
        const right_w = cols - left_w;

        // CPU panel: needs border(2) + graph(2) + stats(1) + core rows, but
        // grows to at least half of the column so its graph gets tall.
        const cpu_need: i32 = 2 + 2 + 1 + coreGridRows(left_w - 4, core_count);
        const cpu_upper = @max(7, mid_h - 5);
        const cpu_h = std.math.clamp(@max(cpu_need, @divFloor(mid_h * 52, 100)), 7, cpu_upper);
        const mem_h = mid_h - cpu_h; // >= 5

        // Right column: network gets 46% (7..12 rows), storage the rest.
        const net_upper = @max(7, @min(mid_h - 5, 12));
        const net_h = std.math.clamp(@divFloor(mid_h * 46, 100), 7, net_upper);
        const fs_h = mid_h - net_h; // >= 5

        lay.cpu = .{ .x = 0, .y = body_y, .w = left_w, .h = cpu_h };
        lay.mem = .{ .x = 0, .y = body_y + cpu_h, .w = left_w, .h = mem_h };
        lay.net = .{ .x = left_w, .y = body_y, .w = right_w, .h = net_h };
        lay.fs = .{ .x = left_w, .y = body_y + net_h, .w = right_w, .h = fs_h };
        lay.proc = .{ .x = 0, .y = body_y + mid_h, .w = cols, .h = proc_h };
        return lay;
    }

    // Stacked compact mode.
    const proc_hi = @max(6, @min(body_h - 9, 10));
    const proc_h = std.math.clamp(@divFloor(body_h * 38, 100), 6, proc_hi);
    const top = body_h - proc_h; // >= 9 (given rows >= MIN_ROWS and body >= 16)

    var net_h: i32 = 0;
    if (top >= 13) net_h = 4;
    const rem = top - net_h; // >= 9
    const mem_h = std.math.clamp(@divFloor(rem * 38, 100), 4, 6);
    const cpu_h = @max(5, rem - mem_h);

    lay.cpu = .{ .x = 0, .y = body_y, .w = cols, .h = cpu_h };
    lay.mem = .{ .x = 0, .y = body_y + cpu_h, .w = cols, .h = mem_h };
    if (net_h > 0) {
        lay.net = .{ .x = 0, .y = body_y + cpu_h + mem_h, .w = cols, .h = net_h };
    }
    lay.fs = .{}; // hidden in stacked mode
    lay.proc = .{ .x = 0, .y = body_y + top, .w = cols, .h = proc_h };
    return lay;
}

fn rects(lay: Layout) [6]Rect {
    return .{ lay.header, lay.cpu, lay.mem, lay.net, lay.fs, lay.proc };
}

fn checkLayout(cols: i32, rows: i32, lay: Layout) !void {
    const board = Rect{ .x = 0, .y = 0, .w = cols, .h = rows };
    const all = rects(lay);
    for (all, 0..) |r, i| {
        if (r.isEmpty()) continue;
        try std.testing.expect(r.x >= 0);
        try std.testing.expect(r.y >= 0);
        try std.testing.expect(r.right() <= cols);
        try std.testing.expect(r.bottom() <= rows);
        _ = board;
        for (all[i + 1 ..]) |other| {
            if (other.isEmpty()) continue;
            const inter = r.intersect(other);
            try std.testing.expect(inter.isEmpty());
        }
    }
    // Required panels always visible and non-overlapping with footer.
    try std.testing.expect(!lay.header.isEmpty());
    try std.testing.expect(!lay.cpu.isEmpty());
    try std.testing.expect(!lay.mem.isEmpty());
    try std.testing.expect(!lay.proc.isEmpty());
    try std.testing.expectEqual(@as(i32, rows - 1), lay.footer.y);
    try std.testing.expect(lay.proc.bottom() <= lay.footer.y);
}

test "two column layout at 80x24" {
    const lay = compute(80, 24, 10);
    try std.testing.expectEqual(Mode.two_col, lay.mode);
    try checkLayout(80, 24, lay);
    try std.testing.expect(lay.netVisible());
    try std.testing.expect(lay.fsVisible());
    try std.testing.expectEqual(@as(i32, 44), lay.cpu.w);
    try std.testing.expectEqual(@as(i32, 44), lay.net.x);
    try std.testing.expectEqual(@as(i32, 36), lay.net.w);
    try std.testing.expect(lay.cpu.h >= 8);
    try std.testing.expect(lay.mem.h >= 4);
    try std.testing.expect(lay.proc.h >= 6);
    // Columns tile exactly.
    try std.testing.expectEqual(lay.cpu.y + lay.cpu.h + lay.mem.h, lay.proc.y);
    try std.testing.expectEqual(lay.net.y + lay.net.h + lay.fs.h, lay.proc.y);
    try std.testing.expectEqual(lay.proc.y + lay.proc.h, lay.footer.y);
}

test "two column layout across sizes and core counts" {
    const sizes = [_][2]i32{
        .{ 80, 24 },  .{ 81, 25 },  .{ 100, 32 }, .{ 120, 40 },
        .{ 160, 45 }, .{ 240, 70 }, .{ 80, 60 },  .{ 200, 24 },
    };
    for (sizes) |sz| {
        for ([_]usize{ 0, 1, 2, 4, 10, 32, 128 }) |cores| {
            const lay = compute(sz[0], sz[1], cores);
            try std.testing.expectEqual(Mode.two_col, lay.mode);
            try checkLayout(sz[0], sz[1], lay);
            try std.testing.expect(lay.netVisible());
            try std.testing.expect(lay.fsVisible());
            try std.testing.expect(lay.fs.h >= 5);
            try std.testing.expect(lay.net.w >= 30);
        }
    }
}

test "stacked layout at 72x24 and 64x20" {
    const lay = compute(72, 24, 10);
    try std.testing.expectEqual(Mode.stacked, lay.mode);
    try checkLayout(72, 24, lay);
    try std.testing.expect(!lay.fsVisible());
    try std.testing.expect(lay.netVisible());
    try std.testing.expectEqual(@as(i32, 4), lay.net.h);
    try std.testing.expectEqual(@as(i32, 72), lay.cpu.w);

    // Minimum supported size: no network panel, CPU + memory + processes remain.
    const small = compute(64, 20, 10);
    try std.testing.expectEqual(Mode.stacked, small.mode);
    try checkLayout(64, 20, small);
    try std.testing.expect(!small.netVisible());
    try std.testing.expect(!small.fsVisible());
    try std.testing.expect(small.cpu.h >= 5);
    try std.testing.expect(small.mem.h >= 4);
    try std.testing.expectEqual(@as(i32, 6), small.proc.h);

    // 79 columns stays stacked even though rows are plentiful.
    const tall_narrow = compute(79, 50, 8);
    try std.testing.expectEqual(Mode.stacked, tall_narrow.mode);
    try checkLayout(79, 50, tall_narrow);
    try std.testing.expect(tall_narrow.netVisible());
    try std.testing.expect(!tall_narrow.fsVisible());
}

test "stacked layout across the whole supported range" {
    var cols: i32 = MIN_COLS;
    while (cols < TWO_COL_MIN_COLS) : (cols += 1) {
        var rows: i32 = MIN_ROWS;
        while (rows <= 40) : (rows += 1) {
            const lay = compute(cols, rows, 10);
            try checkLayout(cols, rows, lay);
            try std.testing.expectEqual(Mode.stacked, lay.mode);
            // The process table always leaves room for at least one row.
            try std.testing.expect(lay.proc.h >= 6);
        }
    }
    // Two-column range including the thresholds.
    var c2: i32 = TWO_COL_MIN_COLS;
    while (c2 <= 140) : (c2 += 3) {
        var r2: i32 = TWO_COL_MIN_ROWS;
        while (r2 <= 50) : (r2 += 3) {
            const lay = compute(c2, r2, 10);
            try checkLayout(c2, r2, lay);
            try std.testing.expectEqual(Mode.two_col, lay.mode);
        }
    }
}

test "too small and mode thresholds" {
    try std.testing.expect(isTooSmall(63, 24));
    try std.testing.expect(isTooSmall(80, 19));
    try std.testing.expect(!isTooSmall(64, 20));
    try std.testing.expect(!isTooSmall(80, 24));
    try std.testing.expectEqual(Mode.stacked, modeFor(79, 24));
    try std.testing.expectEqual(Mode.stacked, modeFor(80, 23));
    try std.testing.expectEqual(Mode.two_col, modeFor(80, 24));
}

test "coreGrid geometry" {
    const g1 = coreGrid(40, 10);
    try std.testing.expectEqual(@as(i32, 3), g1.cols_per_row);
    try std.testing.expectEqual(@as(i32, 12), g1.gauge_w);
    // Fits exactly: 3*12 + 2*2 = 40.
    try std.testing.expectEqual(@as(i32, 40), g1.cols_per_row * g1.gauge_w + (g1.cols_per_row - 1) * g1.gap);

    const g2 = coreGrid(32, 10);
    try std.testing.expectEqual(@as(i32, 2), g2.cols_per_row);
    try std.testing.expectEqual(@as(i32, 15), g2.gauge_w);

    // Few cores: gauges do not become narrower than needed for one row.
    const g3 = coreGrid(80, 2);
    try std.testing.expectEqual(@as(i32, 2), g3.cols_per_row);
    try std.testing.expectEqual(@as(i32, 39), g3.gauge_w);

    // Many cores on a narrow panel: always at least one usable column.
    const g4 = coreGrid(8, 128);
    try std.testing.expectEqual(@as(i32, 1), g4.cols_per_row);
    try std.testing.expect(g4.gauge_w >= 8);
    const g5 = coreGrid(4, 0);
    try std.testing.expectEqual(@as(i32, 1), g5.cols_per_row);
}
