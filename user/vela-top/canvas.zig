//! Cell-based frame buffer with a single-buffer ANSI renderer.
//!
//! Every frame is composited into a `cols × rows` grid of cells (one Unicode
//! glyph per cell) and then serialized once into an output buffer, which is
//! written with a single `write(2)` by the caller. That keeps redraws
//! flicker-free. Each glyph is one terminal cell wide (CJK/emoji are never
//! drawn), which makes width math exact.

const std = @import("std");

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn right(self: Rect) i32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) i32 {
        return self.y + self.h;
    }

    pub fn isEmpty(self: Rect) bool {
        return self.w <= 0 or self.h <= 0;
    }

    /// Intersection of two rectangles (may be empty).
    pub fn intersect(self: Rect, other: Rect) Rect {
        const x0 = @max(self.x, other.x);
        const y0 = @max(self.y, other.y);
        const x1 = @min(self.right(), other.right());
        const y1 = @min(self.bottom(), other.bottom());
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }
};

pub const Style = struct {
    fg: u32 = 0xffffff,
    bg: u32 = 0x000000,
    has_bg: bool = false,
    bold: bool = false,
};

pub const Cell = struct {
    glyph: [4]u8 = .{ ' ', 0, 0, 0 },
    glyph_len: u8 = 1,
    fg: u32 = 0xffffff,
    bg: u32 = 0,
    has_bg: bool = false,
    bold: bool = false,
};

const default_cell: Cell = .{};

/// Return a safe single-cell glyph: control bytes become '?', invalid UTF-8
/// sequences become '?', and multi-byte input is cut at the first codepoint.
fn safeGlyph(glyph: []const u8) []const u8 {
    if (glyph.len == 0) return " ";
    if (glyph.len == 1) {
        const b = glyph[0];
        if (b < 0x20 or b == 0x7f) return "?";
        return glyph;
    }
    const seq_len: usize = std.unicode.utf8ByteSequenceLength(glyph[0]) catch return "?";
    if (seq_len > glyph.len) return "?";
    const g = glyph[0..seq_len];
    if (!std.unicode.utf8ValidateSlice(g)) return "?";
    return g;
}

pub const Canvas = struct {
    allocator: std.mem.Allocator,
    cols: usize,
    rows: usize,
    cells: []Cell,

    pub fn init(allocator: std.mem.Allocator, cols_in: usize, rows_in: usize) !Canvas {
        const cols = std.math.clamp(cols_in, 1, 1000);
        const rows = std.math.clamp(rows_in, 1, 500);
        const cells = try allocator.alloc(Cell, cols * rows);
        @memset(cells, default_cell);
        return .{ .allocator = allocator, .cols = cols, .rows = rows, .cells = cells };
    }

    pub fn deinit(self: *Canvas, allocator: std.mem.Allocator) void {
        allocator.free(self.cells);
        self.* = undefined;
    }

    pub fn resize(self: *Canvas, allocator: std.mem.Allocator, cols_in: usize, rows_in: usize) !void {
        const cols = std.math.clamp(cols_in, 1, 1000);
        const rows = std.math.clamp(rows_in, 1, 500);
        if (cols == self.cols and rows == self.rows) return;
        const cells = try allocator.alloc(Cell, cols * rows);
        @memset(cells, default_cell);
        allocator.free(self.cells);
        self.cols = cols;
        self.rows = rows;
        self.cells = cells;
    }

    pub fn clear(self: *Canvas, bg: u32) void {
        for (self.cells) |*cell| {
            cell.* = .{ .bg = bg, .has_bg = true };
        }
    }

    pub fn get(self: *const Canvas, x: i32, y: i32) ?Cell {
        if (x < 0 or y < 0) return null;
        const ux: usize = @intCast(x);
        const uy: usize = @intCast(y);
        if (ux >= self.cols or uy >= self.rows) return null;
        return self.cells[uy * self.cols + ux];
    }

    /// Write one glyph (one cell wide) at (x, y); clipped to the canvas.
    pub fn putGlyph(self: *Canvas, x: i32, y: i32, glyph: []const u8, style: Style) void {
        if (x < 0 or y < 0) return;
        const ux: usize = @intCast(x);
        const uy: usize = @intCast(y);
        if (ux >= self.cols or uy >= self.rows) return;
        const g = safeGlyph(glyph);
        var cell = Cell{
            .glyph = .{ ' ', 0, 0, 0 },
            .glyph_len = @intCast(g.len),
            .fg = style.fg,
            .bg = style.bg,
            .has_bg = style.has_bg,
            .bold = style.bold,
        };
        @memcpy(cell.glyph[0..g.len], g);
        self.cells[uy * self.cols + ux] = cell;
    }

    pub fn putAscii(self: *Canvas, x: i32, y: i32, ch: u8, style: Style) void {
        const one = [_]u8{ch};
        self.putGlyph(x, y, &one, style);
    }

    /// Fill `rect` with a one-cell glyph, clipped to the canvas.
    pub fn fill(self: *Canvas, rect: Rect, glyph: []const u8, style: Style) void {
        if (rect.isEmpty()) return;
        const board = Rect{ .x = 0, .y = 0, .w = @intCast(self.cols), .h = @intCast(self.rows) };
        const r = rect.intersect(board);
        if (r.isEmpty()) return;
        const g = safeGlyph(glyph);
        var y = r.y;
        while (y < r.bottom()) : (y += 1) {
            var x = r.x;
            while (x < r.right()) : (x += 1) {
                const ux: usize = @intCast(x);
                const uy: usize = @intCast(y);
                var cell = Cell{
                    .glyph = .{ ' ', 0, 0, 0 },
                    .glyph_len = @intCast(g.len),
                    .fg = style.fg,
                    .bg = style.bg,
                    .has_bg = style.has_bg,
                    .bold = style.bold,
                };
                @memcpy(cell.glyph[0..g.len], g);
                self.cells[uy * self.cols + ux] = cell;
            }
        }
    }

    /// Draw UTF-8 text (one cell per codepoint) starting at (x, y), consuming
    /// at most `max_w` cells. Returns the number of cells consumed.
    pub fn drawText(self: *Canvas, x: i32, y: i32, max_w: i32, text: []const u8, style: Style) i32 {
        if (max_w <= 0) return 0;
        var i: usize = 0;
        var used: i32 = 0;
        while (i < text.len and used < max_w) {
            const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const n = @min(@as(usize, seq_len), text.len - i);
            self.putGlyph(x + used, y, text[i .. i + n], style);
            used += 1;
            i += n;
        }
        return used;
    }

    /// Draw text right-aligned so that it ends just before `x_end` (exclusive).
    /// Clipped to start no earlier than `min_x`. Returns cells consumed.
    pub fn drawTextRight(self: *Canvas, x_end: i32, min_x: i32, y: i32, text: []const u8, style: Style) i32 {
        const w = textWidth(text);
        const room = x_end - min_x;
        if (room <= 0 or w <= 0) return 0;
        if (w > room) {
            return self.drawText(x_end - room, y, room, text, style);
        }
        return self.drawText(x_end - w, y, w, text, style);
    }

    /// Serialize the canvas.
    ///   * interactive = true: full-screen redraw using cursor positioning and
    ///     synchronized-update markers (color only); no trailing newline.
    ///   * interactive = false: one plain frame, trailing spaces trimmed, rows
    ///     separated by '\n'. With color = false no escape sequences at all.
    pub fn render(
        self: *const Canvas,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        color: bool,
        interactive: bool,
    ) !void {
        out.clearRetainingCapacity();
        if (interactive) {
            if (color) try out.appendSlice(allocator, "\x1b[?2026h");
            var row: usize = 0;
            while (row < self.rows) : (row += 1) {
                var pos_buf: [32]u8 = undefined;
                const pos = std.fmt.bufPrint(&pos_buf, "\x1b[{d};1H", .{row + 1}) catch unreachable;
                try out.appendSlice(allocator, pos);
                try self.emitRow(out, allocator, row, self.cols, color);
            }
            if (color) try out.appendSlice(allocator, "\x1b[0m\x1b[?2026l");
            return;
        }

        var row: usize = 0;
        while (row < self.rows) : (row += 1) {
            var end = self.cols;
            while (end > 0) {
                const cell = self.cells[row * self.cols + end - 1];
                if (cell.glyph_len == 1 and cell.glyph[0] == ' ') {
                    end -= 1;
                } else break;
            }
            try self.emitRow(out, allocator, row, end, color);
            if (color) try out.appendSlice(allocator, "\x1b[0m");
            try out.append(allocator, '\n');
        }
    }

    fn emitRow(
        self: *const Canvas,
        out: *std.ArrayList(u8),
        allocator: std.mem.Allocator,
        row: usize,
        count: usize,
        color: bool,
    ) !void {
        var cur_fg: u32 = 0;
        var cur_bg: u32 = 0;
        var cur_has_bg = false;
        var cur_bold = false;
        var have_style = false;
        var col: usize = 0;
        while (col < count and col < self.cols) : (col += 1) {
            const cell = self.cells[row * self.cols + col];
            if (color) {
                const changed = !have_style or cur_fg != cell.fg or cur_bg != cell.bg or
                    cur_has_bg != cell.has_bg or cur_bold != cell.bold;
                if (changed) {
                    try appendSgr(out, allocator, .{
                        .fg = cell.fg,
                        .bg = cell.bg,
                        .has_bg = cell.has_bg,
                        .bold = cell.bold,
                    });
                    cur_fg = cell.fg;
                    cur_bg = cell.bg;
                    cur_has_bg = cell.has_bg;
                    cur_bold = cell.bold;
                    have_style = true;
                }
            }
            const len: usize = @min(@as(usize, cell.glyph_len), 4);
            try out.appendSlice(allocator, cell.glyph[0..len]);
        }
    }
};

fn appendSgr(out: *std.ArrayList(u8), allocator: std.mem.Allocator, st: Style) !void {
    const r = (st.fg >> 16) & 0xFF;
    const g = (st.fg >> 8) & 0xFF;
    const b = st.fg & 0xFF;
    const bold: []const u8 = if (st.bold) ";1" else "";
    var buf: [80]u8 = undefined;
    const seq = if (st.has_bg) blk: {
        const br = (st.bg >> 16) & 0xFF;
        const bgc = (st.bg >> 8) & 0xFF;
        const bb = st.bg & 0xFF;
        break :blk std.fmt.bufPrint(&buf, "\x1b[0{s};38;2;{d};{d};{d};48;2;{d};{d};{d}m", .{ bold, r, g, b, br, bgc, bb }) catch "";
    } else std.fmt.bufPrint(&buf, "\x1b[0{s};38;2;{d};{d};{d}m", .{ bold, r, g, b }) catch "";
    try out.appendSlice(allocator, seq);
}

/// Number of terminal cells a UTF-8 string occupies (one per codepoint).
/// Invalid bytes count as one cell each (they are rendered as '?').
pub fn textWidth(text: []const u8) i32 {
    var i: usize = 0;
    var cells: i32 = 0;
    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i += @min(@as(usize, seq_len), text.len - i);
        cells += 1;
    }
    return cells;
}

test "canvas clipping and glyph safety" {
    var cv = try Canvas.init(std.testing.allocator, 10, 3);
    defer cv.deinit(std.testing.allocator);
    cv.clear(0x000000);

    cv.putGlyph(-1, 0, "x", .{ .fg = 0x111111 });
    cv.putGlyph(10, 0, "x", .{ .fg = 0x111111 });
    cv.putGlyph(0, 0, "AB", .{ .fg = 0x111111 }); // only first codepoint
    cv.putGlyph(1, 0, "\x1b", .{ .fg = 0x111111 }); // control byte -> '?'
    cv.putGlyph(2, 0, "\xff\xfe", .{ .fg = 0x111111 }); // invalid UTF-8 -> '?'
    cv.putGlyph(3, 0, "⠿", .{ .fg = 0x222222 });
    try std.testing.expectEqualStrings("A", glyphOf(cv.get(0, 0).?));
    try std.testing.expectEqualStrings("?", glyphOf(cv.get(1, 0).?));
    try std.testing.expectEqualStrings("?", glyphOf(cv.get(2, 0).?));
    try std.testing.expectEqualStrings("⠿", glyphOf(cv.get(3, 0).?));
    try std.testing.expect(cv.get(4, 0).?.glyph[0] == ' ');
    try std.testing.expect(cv.get(0, 1).?.glyph[0] == ' ');

    // Fill clips to bounds.
    cv.fill(.{ .x = -2, .y = 1, .w = 5, .h = 5 }, "─", .{ .fg = 0x333333 });
    try std.testing.expectEqualStrings("─", glyphOf(cv.get(0, 1).?));
    try std.testing.expectEqualStrings("─", glyphOf(cv.get(2, 2).?));
}

fn glyphOf(cell: Cell) []const u8 {
    return cell.glyph[0..cell.glyph_len];
}

test "drawText respects max width and utf8" {
    var cv = try Canvas.init(std.testing.allocator, 12, 2);
    defer cv.deinit(std.testing.allocator);
    cv.clear(0);
    const n = cv.drawText(0, 0, 4, "cpu 23.4%", .{ .fg = 0xffffff });
    try std.testing.expectEqual(@as(i32, 4), n);
    try std.testing.expectEqual(@as(i32, 9), textWidth("cpu 23.4%"));
    try std.testing.expectEqual(@as(i32, 4), textWidth("ab⠿…"));
    // drawText clips without adding an ellipsis (callers use truncate helpers).
    try std.testing.expectEqualStrings(" ", glyphOf(cv.get(3, 0).?));
    try std.testing.expectEqualStrings(" ", glyphOf(cv.get(4, 0).?));

    // Right-aligned drawing inside [0, 10): " 42%" (4 cells) lands on columns 6..9.
    const rn = cv.drawTextRight(10, 0, 1, " 42%", .{ .fg = 0xffffff });
    try std.testing.expectEqual(@as(i32, 4), rn);
    try std.testing.expectEqualStrings(" ", glyphOf(cv.get(5, 1).?));
    try std.testing.expectEqualStrings(" ", glyphOf(cv.get(6, 1).?));
    try std.testing.expectEqualStrings("4", glyphOf(cv.get(7, 1).?));
    try std.testing.expectEqualStrings("2", glyphOf(cv.get(8, 1).?));
    try std.testing.expectEqualStrings("%", glyphOf(cv.get(9, 1).?));
    // Too wide for the region: clipped from the left edge.
    try std.testing.expectEqual(@as(i32, 5), cv.drawTextRight(5, 0, 0, "abcdefgh", .{ .fg = 0xffffff }));
}

test "render plain, color and interactive" {
    var cv = try Canvas.init(std.testing.allocator, 6, 2);
    defer cv.deinit(std.testing.allocator);
    cv.clear(0x070B13);
    _ = cv.drawText(1, 0, 5, "hi", .{ .fg = 0xff0000, .bg = 0x070B13, .has_bg = true, .bold = true });
    cv.putGlyph(4, 1, "⠿", .{ .fg = 0x00ff00, .bg = 0x070B13, .has_bg = true });

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    // Plain single-frame: no escapes, trailing spaces trimmed, newline per row.
    try cv.render(&out, std.testing.allocator, false, false);
    try std.testing.expectEqualStrings(" hi\n    ⠿\n", out.items);

    // Color single-frame: 24-bit SGR sequences and reset per row.
    try cv.render(&out, std.testing.allocator, true, false);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[0;1;38;2;255;0;0;48;2;7;11;19m") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[0;38;2;0;255;0;48;2;7;11;19m") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\x1b[0m\n"));

    // Interactive: cursor positioning, sync markers when colored, no newlines.
    try cv.render(&out, std.testing.allocator, true, true);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b[?2026h\x1b[1;1H"));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[2;1H") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\x1b[0m\x1b[?2026l"));
    try std.testing.expect(std.mem.indexOfScalar(u8, out.items, '\n') == null);

    // Interactive without color still positions the cursor but emits no SGR.
    try cv.render(&out, std.testing.allocator, false, true);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[1;1H") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "38;2") == null);
}

test "resize reallocates and clears" {
    var cv = try Canvas.init(std.testing.allocator, 4, 2);
    defer cv.deinit(std.testing.allocator);
    try cv.resize(std.testing.allocator, 8, 3);
    try std.testing.expectEqual(@as(usize, 8), cv.cols);
    try std.testing.expectEqual(@as(usize, 3), cv.rows);
    try std.testing.expectEqual(@as(usize, 24), cv.cells.len);
    try cv.resize(std.testing.allocator, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), cv.cols);
    try std.testing.expectEqual(@as(usize, 1), cv.rows);
}
