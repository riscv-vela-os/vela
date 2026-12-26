//! Cell-based screen buffer and ANSI serializer.
//!
//! The editor draws an entire frame into this grid and only then serializes
//! it into one output buffer which is written to the terminal in a single
//! `write(2)` call.  This avoids flicker and tearing compared to printing
//! partial updates directly from the editing code.

const std = @import("std");
const unicode = @import("unicode.zig");

pub const Color = union(enum) {
    default,
    idx: u8,
};

pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    reverse: bool = false,

    pub fn eql(a: Style, b: Style) bool {
        return a.bold == b.bold and a.dim == b.dim and a.italic == b.italic and
            a.underline == b.underline and a.reverse == b.reverse and
            colorEql(a.fg, b.fg) and colorEql(a.bg, b.bg);
    }

    pub fn withBg(self: Style, bg: Color) Style {
        var s = self;
        s.bg = bg;
        return s;
    }

    pub fn withFg(self: Style, fg: Color) Style {
        var s = self;
        s.fg = fg;
        return s;
    }
};

fn colorEql(a: Color, b: Color) bool {
    return switch (a) {
        .default => b == .default,
        .idx => |v| switch (b) {
            .idx => |w| v == w,
            .default => false,
        },
    };
}

pub const Cell = struct {
    bytes: [8]u8 = .{ ' ', 0, 0, 0, 0, 0, 0, 0 },
    len: u8 = 1,
    /// 1 normal cell, 2 leading cell of a double-width glyph, 0 continuation.
    width: u8 = 1,
    style: Style = .{},
};

pub const CursorPos = struct {
    x: usize,
    y: usize,
};

pub const Screen = struct {
    alloc: std.mem.Allocator,
    rows: usize = 0,
    cols: usize = 0,
    cells: []Cell = &.{},

    pub fn init(alloc: std.mem.Allocator, rows: usize, cols: usize) std.mem.Allocator.Error!Screen {
        var s: Screen = .{ .alloc = alloc };
        errdefer s.deinit();
        try s.resize(rows, cols);
        return s;
    }

    pub fn deinit(self: *Screen) void {
        if (self.cells.len > 0) self.alloc.free(self.cells);
        self.cells = &.{};
        self.rows = 0;
        self.cols = 0;
        self.* = undefined;
    }

    pub fn resize(self: *Screen, rows: usize, cols: usize) std.mem.Allocator.Error!void {
        if (rows == self.rows and cols == self.cols) return;
        const new_cells = try self.alloc.alloc(Cell, rows * cols);
        if (self.cells.len > 0) self.alloc.free(self.cells);
        self.cells = new_cells;
        self.rows = rows;
        self.cols = cols;
        self.clear(.{});
    }

    pub fn index(self: *const Screen, x: usize, y: usize) usize {
        return y * self.cols + x;
    }

    pub fn clear(self: *Screen, style: Style) void {
        @memset(self.cells, Cell{ .style = style });
    }

    fn blankCell(style: Style) Cell {
        return .{ .style = style };
    }

    /// If (x, y) is part of a double-width glyph, replace the whole glyph with
    /// blanks so that overwriting one half never leaves a dangling half-cell.
    fn unlinkWide(self: *Screen, x: usize, y: usize) void {
        if (x >= self.cols or y >= self.rows) return;
        const idx = self.index(x, y);
        const c = self.cells[idx];
        if (c.width == 0 and x > 0) {
            const prev = self.cells[idx - 1];
            self.cells[idx - 1] = blankCell(prev.style);
            self.cells[idx] = blankCell(c.style);
        } else if (c.width == 2 and x + 1 < self.cols) {
            const next = self.cells[idx + 1];
            self.cells[idx] = blankCell(c.style);
            self.cells[idx + 1] = blankCell(next.style);
        }
    }

    /// Place a pre-encoded glyph cell at (x, y).  `width` is 1 or 2.  Glyphs
    /// that would straddle the right edge are replaced by a single blank.
    pub fn putGlyph(self: *Screen, x: usize, y: usize, bytes: []const u8, width: usize, style: Style) void {
        if (x >= self.cols or y >= self.rows) return;
        if (bytes.len == 0 or bytes.len > 8) return;
        if (width == 0) {
            self.appendCombining(x, y, bytes, style);
            return;
        }
        if (width == 2 and x + 1 >= self.cols) {
            // A double-width glyph cannot straddle the right edge (the
            // terminal would wrap or corrupt the frame), so show a blank.
            self.unlinkWide(x, y);
            self.cells[self.index(x, y)] = blankCell(style);
            return;
        }
        self.unlinkWide(x, y);
        if (width == 2) self.unlinkWide(x + 1, y);
        const idx = self.index(x, y);
        var cell = Cell{ .len = @intCast(bytes.len), .width = @intCast(width), .style = style };
        @memcpy(cell.bytes[0..bytes.len], bytes);
        if (width == 2) {
            self.cells[idx] = cell;
            self.cells[idx + 1] = .{ .width = 0, .style = style };
        } else {
            self.cells[idx] = cell;
        }
    }

    /// Attach a combining mark to the glyph immediately to the left of `x`.
    pub fn appendCombining(self: *Screen, x: usize, y: usize, bytes: []const u8, style: Style) void {
        _ = style;
        if (x == 0 or y >= self.rows) return;
        var base_x = @min(x, self.cols) - 1;
        if (self.cells[self.index(base_x, y)].width == 0 and base_x > 0) base_x -= 1;
        const cell = &self.cells[self.index(base_x, y)];
        if (cell.width == 0) return;
        const old_len: usize = cell.len;
        if (old_len + bytes.len > 8) return;
        @memcpy(cell.bytes[old_len..][0..bytes.len], bytes);
        cell.len = @intCast(old_len + bytes.len);
    }

    /// Fill `w` cells starting at (x, y) with blank cells in `style`.
    pub fn fill(self: *Screen, x: usize, y: usize, w: usize, style: Style) void {
        if (y >= self.rows) return;
        var i: usize = 0;
        const end = @min(self.cols, x + w);
        while (x + i < end) : (i += 1) {
            const cx = x + i;
            self.unlinkWide(cx, y);
            self.cells[self.index(cx, y)] = blankCell(style);
        }
    }

    pub fn putAscii(self: *Screen, x: usize, y: usize, text: []const u8, style: Style) usize {
        var cx = x;
        for (text) |ch| {
            if (cx >= self.cols) break;
            self.putGlyph(cx, y, &[_]u8{ch}, 1, style);
            cx += 1;
        }
        return cx;
    }

    fn appendSgr(out: *std.ArrayList(u8), alloc: std.mem.Allocator, style: Style) !void {
        try out.appendSlice(alloc, "\x1b[0");
        if (style.bold) try out.appendSlice(alloc, ";1");
        if (style.dim) try out.appendSlice(alloc, ";2");
        if (style.italic) try out.appendSlice(alloc, ";3");
        if (style.underline) try out.appendSlice(alloc, ";4");
        if (style.reverse) try out.appendSlice(alloc, ";7");
        switch (style.fg) {
            .default => {},
            .idx => |n| try out.print(alloc, ";38;5;{d}", .{n}),
        }
        switch (style.bg) {
            .default => {},
            .idx => |n| try out.print(alloc, ";48;5;{d}", .{n}),
        }
        try out.append(alloc, 'm');
    }

    /// Serialize the whole frame into `out` (which is cleared first).
    /// Cursor positioning and visibility are included in the same byte stream
    /// so the terminal sees one atomic update per frame.
    pub fn serialize(self: *const Screen, out: *std.ArrayList(u8), alloc: std.mem.Allocator, cursor: ?CursorPos, show_cursor: bool) !void {
        out.clearRetainingCapacity();
        try out.appendSlice(alloc, "\x1b[?25l"); // hide during redraw
        var y: usize = 0;
        while (y < self.rows) : (y += 1) {
            try out.print(alloc, "\x1b[{d};1H", .{y + 1});
            var current: Style = .{};
            var force_sgr = true;
            var x: usize = 0;
            while (x < self.cols) : (x += 1) {
                const cell = self.cells[self.index(x, y)];
                if (cell.width == 0) continue; // continuation of wide glyph
                if (force_sgr or !cell.style.eql(current)) {
                    try appendSgr(out, alloc, cell.style);
                    current = cell.style;
                    force_sgr = false;
                }
                try out.appendSlice(alloc, cell.bytes[0..cell.len]);
            }
            try out.appendSlice(alloc, "\x1b[0m\x1b[K");
        }
        if (cursor) |c| {
            const cy = @min(c.y, if (self.rows > 0) self.rows - 1 else 0);
            const cx = @min(c.x, if (self.cols > 0) self.cols - 1 else 0);
            try out.print(alloc, "\x1b[{d};{d}H", .{ cy + 1, cx + 1 });
        }
        if (show_cursor) {
            try out.appendSlice(alloc, "\x1b[?25h");
        }
    }
};

test "screen clear and putAscii" {
    const alloc = std.testing.allocator;
    var s = try Screen.init(alloc, 3, 10);
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 30), s.cells.len);
    _ = s.putAscii(1, 1, "hi", .{ .bold = true });
    try std.testing.expectEqual(@as(u8, 'h'), s.cells[s.index(1, 1)].bytes[0]);
    try std.testing.expectEqual(@as(u8, 'i'), s.cells[s.index(2, 1)].bytes[0]);
    try std.testing.expect(s.cells[s.index(1, 1)].style.bold);
    // Writing past the edge is clipped, not an error.
    const end_x = s.putAscii(8, 1, "abcdef", .{});
    try std.testing.expectEqual(@as(usize, 10), end_x);
    try std.testing.expectEqual(@as(u8, 'b'), s.cells[s.index(9, 1)].bytes[0]);
}

test "wide glyphs and overwriting half a wide glyph" {
    const alloc = std.testing.allocator;
    var s = try Screen.init(alloc, 2, 6);
    defer s.deinit();
    var buf: [4]u8 = undefined;
    const z = unicode.encodeUtf8(0x4E2D, &buf);
    s.putGlyph(1, 0, z, 2, .{});
    try std.testing.expectEqual(@as(u8, 2), s.cells[s.index(1, 0)].width);
    try std.testing.expectEqual(@as(u8, 0), s.cells[s.index(2, 0)].width);
    // Overwriting the continuation cell blanks the leading half too.
    _ = s.putAscii(2, 0, "x", .{});
    try std.testing.expectEqual(@as(u8, ' '), s.cells[s.index(1, 0)].bytes[0]);
    try std.testing.expectEqual(@as(u8, 1), s.cells[s.index(1, 0)].width);
    try std.testing.expectEqual(@as(u8, 'x'), s.cells[s.index(2, 0)].bytes[0]);
    // A wide glyph at the last column falls back to a blank.
    s.putGlyph(5, 0, z, 2, .{});
    try std.testing.expectEqual(@as(u8, 1), s.cells[s.index(5, 0)].width);
    try std.testing.expectEqual(@as(u8, ' '), s.cells[s.index(5, 0)].bytes[0]);
}

test "combining marks attach to previous cell" {
    const alloc = std.testing.allocator;
    var s = try Screen.init(alloc, 1, 4);
    defer s.deinit();
    s.putGlyph(0, 0, "e", 1, .{});
    s.appendCombining(1, 0, "\xcc\x81", .{});
    const c = s.cells[s.index(0, 0)];
    try std.testing.expectEqual(@as(u8, 3), c.len);
    try std.testing.expectEqualStrings("e\xcc\x81", c.bytes[0..c.len]);
    // Attaching after a wide glyph lands on its leading cell.
    var buf: [4]u8 = undefined;
    const z = unicode.encodeUtf8(0x4E2D, &buf);
    s.putGlyph(1, 0, z, 2, .{});
    s.appendCombining(3, 0, "\xcc\x81", .{});
    try std.testing.expectEqual(@as(u8, 5), s.cells[s.index(1, 0)].len);
    try std.testing.expectEqualStrings("中\xcc\x81", s.cells[s.index(1, 0)].bytes[0..5]);
}

test "fill replaces wide pairs with blanks" {
    const alloc = std.testing.allocator;
    var s = try Screen.init(alloc, 1, 5);
    defer s.deinit();
    s.putGlyph(0, 0, "中", 2, .{});
    s.fill(0, 0, 5, .{ .bg = .{ .idx = 24 } });
    for (0..5) |x| {
        const c = s.cells[s.index(x, 0)];
        try std.testing.expectEqual(@as(u8, ' '), c.bytes[0]);
        try std.testing.expectEqual(@as(u8, 1), c.width);
        try std.testing.expectEqual(Color{ .idx = 24 }, c.style.bg);
    }
}

test "serialize emits sgr styles, line clears and cursor placement" {
    const alloc = std.testing.allocator;
    var s = try Screen.init(alloc, 2, 4);
    defer s.deinit();
    _ = s.putAscii(0, 0, "ab", .{ .fg = .{ .idx = 1 }, .bold = true });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try s.serialize(&out, alloc, .{ .x = 1, .y = 1 }, true);
    const text = out.items;
    try std.testing.expect(std.mem.indexOf(u8, text, "\x1b[?25l") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\x1b[?25h") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ";38;5;1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ";1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ab") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\x1b[K") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "\x1b[2;2H\x1b[?25h"));

    // Hidden cursor omits the show sequence.
    try s.serialize(&out, alloc, null, false);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[?25h") == null);
}

test "resize reallocates and clears" {
    const alloc = std.testing.allocator;
    var s = try Screen.init(alloc, 2, 3);
    defer s.deinit();
    _ = s.putAscii(0, 0, "x", .{});
    try s.resize(4, 5);
    try std.testing.expectEqual(@as(usize, 20), s.cells.len);
    try std.testing.expectEqual(@as(u8, ' '), s.cells[0].bytes[0]);
    try s.resize(0, 0);
    try std.testing.expectEqual(@as(usize, 0), s.cells.len);
}
