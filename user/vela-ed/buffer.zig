//! In-memory text buffer: a list of byte lines, always containing at least one
//! line.  Line endings are represented implicitly by the line list; the
//! `trailing_newline` flag remembers whether the loaded file ended with `\n`
//! so that load/save round trips are byte-exact.

const std = @import("std");

pub const Line = struct {
    bytes: std.ArrayList(u8) = .empty,

    pub fn initCopy(alloc: std.mem.Allocator, data: []const u8) std.mem.Allocator.Error!Line {
        var line: Line = .{};
        errdefer line.bytes.deinit(alloc);
        try line.bytes.appendSlice(alloc, data);
        return line;
    }

    pub fn clone(self: *const Line, alloc: std.mem.Allocator) std.mem.Allocator.Error!Line {
        return initCopy(alloc, self.bytes.items);
    }

    pub fn deinit(self: *Line, alloc: std.mem.Allocator) void {
        self.bytes.deinit(alloc);
        self.* = undefined;
    }

    pub fn slice(self: *const Line) []const u8 {
        return self.bytes.items;
    }
};

pub const Buffer = struct {
    alloc: std.mem.Allocator,
    lines: std.ArrayList(Line) = .empty,
    trailing_newline: bool = false,

    /// Creates an empty buffer with a single empty line.
    pub fn init(alloc: std.mem.Allocator) std.mem.Allocator.Error!Buffer {
        var buf: Buffer = .{ .alloc = alloc };
        errdefer buf.deinit();
        try buf.lines.append(alloc, Line{});
        return buf;
    }

    /// Parse raw file bytes into lines.  A single trailing newline is stored
    /// in `trailing_newline` instead of producing an extra empty line, which
    /// matches how Vim models files.
    pub fn fromBytes(alloc: std.mem.Allocator, data: []const u8) std.mem.Allocator.Error!Buffer {
        var buf: Buffer = .{ .alloc = alloc };
        errdefer buf.deinit();

        if (data.len == 0) {
            try buf.lines.append(alloc, Line{});
            buf.trailing_newline = false;
            return buf;
        }

        const eol = data[data.len - 1] == '\n';
        const body = if (eol) data[0 .. data.len - 1] else data;
        buf.trailing_newline = eol;

        if (body.len == 0) {
            // A file containing just "\n" is one empty line.
            try buf.lines.append(alloc, Line{});
            return buf;
        }

        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |part| {
            var new_line = try Line.initCopy(alloc, part);
            errdefer new_line.deinit(alloc);
            try buf.lines.append(alloc, new_line);
        }
        if (buf.lines.items.len == 0) {
            try buf.lines.append(alloc, Line{});
        }
        return buf;
    }

    pub fn deinit(self: *Buffer) void {
        for (self.lines.items) |*ln| ln.deinit(self.alloc);
        self.lines.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn clone(self: *const Buffer, alloc: std.mem.Allocator) std.mem.Allocator.Error!Buffer {
        var out: Buffer = .{ .alloc = alloc, .trailing_newline = self.trailing_newline };
        errdefer out.deinit();
        try out.lines.ensureTotalCapacity(alloc, self.lines.items.len);
        for (self.lines.items) |*ln| {
            var copy = try ln.clone(alloc);
            errdefer copy.deinit(alloc);
            out.lines.appendAssumeCapacity(copy);
        }
        if (out.lines.items.len == 0) try out.lines.append(alloc, Line{});
        return out;
    }

    /// Serialize all lines, joining with `\n` and appending a final newline
    /// when the buffer remembers one.  Caller owns the returned slice.
    pub fn toBytes(self: *const Buffer, alloc: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        var total: usize = if (self.trailing_newline) 1 else 0;
        for (self.lines.items, 0..) |*ln, i| {
            total += ln.bytes.items.len;
            if (i + 1 < self.lines.items.len) total += 1;
        }
        const out = try alloc.alloc(u8, total);
        errdefer alloc.free(out);
        var pos: usize = 0;
        for (self.lines.items, 0..) |*ln, i| {
            @memcpy(out[pos..][0..ln.bytes.items.len], ln.bytes.items);
            pos += ln.bytes.items.len;
            if (i + 1 < self.lines.items.len) {
                out[pos] = '\n';
                pos += 1;
            }
        }
        if (self.trailing_newline) {
            out[pos] = '\n';
            pos += 1;
        }
        std.debug.assert(pos == total);
        return out;
    }

    pub fn byteCount(self: *const Buffer) usize {
        var n: usize = if (self.trailing_newline) 1 else 0;
        for (self.lines.items, 0..) |*ln, i| {
            n += ln.bytes.items.len;
            if (i + 1 < self.lines.items.len) n += 1;
        }
        return n;
    }

    pub fn lineCount(self: *const Buffer) usize {
        return self.lines.items.len;
    }

    /// Returns the immutable bytes of `row`.  Asserts row is in range.
    pub fn line(self: *const Buffer, row: usize) []const u8 {
        return self.lines.items[row].bytes.items;
    }

    /// Mutable line handle, used by editing primitives below.
    pub fn lineMut(self: *Buffer, row: usize) *Line {
        return &self.lines.items[row];
    }

    /// Insert an owned line at `row` (0..=lineCount).
    pub fn insertLine(self: *Buffer, row: usize, new_line: Line) std.mem.Allocator.Error!void {
        std.debug.assert(row <= self.lines.items.len);
        try self.lines.insert(self.alloc, row, new_line);
    }

    /// Insert a copy of `data` as a new line at `row`.
    pub fn insertLineCopy(self: *Buffer, row: usize, data: []const u8) std.mem.Allocator.Error!void {
        var new_line = try Line.initCopy(self.alloc, data);
        errdefer new_line.deinit(self.alloc);
        try self.insertLine(row, new_line);
    }

    /// Remove `row` and return the owned line.  Caller must ensure the buffer
    /// keeps at least one line (see `removeLineKeepOne`).
    pub fn removeLine(self: *Buffer, row: usize) Line {
        std.debug.assert(row < self.lines.items.len);
        return self.lines.orderedRemove(row);
    }

    /// Remove `row`, leaving one empty line if it was the only line.
    /// The caller must already have copied any data it needs (e.g. yank).
    pub fn removeLineKeepOne(self: *Buffer, row: usize) void {
        if (self.lines.items.len == 1) {
            self.lines.items[0].bytes.clearRetainingCapacity();
            return;
        }
        var removed = self.lines.orderedRemove(row);
        removed.deinit(self.alloc);
    }

    /// Replace line `row` with a copy of `data`.
    pub fn replaceLine(self: *Buffer, row: usize, data: []const u8) std.mem.Allocator.Error!void {
        var fresh = try Line.initCopy(self.alloc, data);
        errdefer fresh.deinit(self.alloc);
        self.lines.items[row].deinit(self.alloc);
        self.lines.items[row] = fresh;
    }

    /// Insert bytes into a line at byte offset `col`.
    pub fn insertBytes(self: *Buffer, row: usize, col: usize, data: []const u8) std.mem.Allocator.Error!void {
        const line_ref = &self.lines.items[row];
        std.debug.assert(col <= line_ref.bytes.items.len);
        try line_ref.bytes.insertSlice(self.alloc, col, data);
    }

    /// Delete `count` bytes from a line starting at byte offset `col`.
    pub fn deleteBytes(self: *Buffer, row: usize, col: usize, count: usize) void {
        const line_ref = &self.lines.items[row];
        const len = line_ref.bytes.items.len;
        if (col >= len or count == 0) return;
        const n = @min(count, len - col);
        line_ref.bytes.replaceRangeAssumeCapacity(col, n, &.{});
    }

    /// Split line `row` at byte offset `col`; the suffix becomes the new line
    /// at `row + 1` and the cursor logically stays at `(row + 1, 0)`.
    pub fn splitLine(self: *Buffer, row: usize, col: usize) std.mem.Allocator.Error!void {
        const line_ref = &self.lines.items[row];
        std.debug.assert(col <= line_ref.bytes.items.len);
        const suffix = line_ref.bytes.items[col..];
        var new_line = try Line.initCopy(self.alloc, suffix);
        errdefer new_line.deinit(self.alloc);
        try self.lines.insert(self.alloc, row + 1, new_line);
        // Only shrink the original after the insertion succeeded so that an
        // allocation failure leaves the buffer unchanged.  Re-index the line
        // after `insert` because growing `lines` may have moved it in memory.
        self.lines.items[row].bytes.shrinkRetainingCapacity(col);
    }

    /// Delete a character-wise range `[ (r1, c1), (r2, c2) )` where the end
    /// position is exclusive and may be `(r, line.len)` or, for multi-line
    /// ranges, `(r, 0)` to delete the line break before row `r`.  On OOM the
    /// buffer is left unchanged.
    pub fn deleteCharRange(self: *Buffer, r1: usize, c1: usize, r2: usize, c2: usize) std.mem.Allocator.Error!void {
        std.debug.assert(r1 <= r2 and r2 < self.lines.items.len);
        std.debug.assert(c1 <= self.lines.items[r1].bytes.items.len);
        std.debug.assert(c2 <= self.lines.items[r2].bytes.items.len);
        if (r1 == r2) {
            if (c2 > c1) self.deleteBytes(r1, c1, c2 - c1);
            return;
        }
        const prefix = self.lines.items[r1].bytes.items[0..c1];
        const suffix = self.lines.items[r2].bytes.items[c2..];
        var merged: Line = .{};
        errdefer merged.deinit(self.alloc);
        try merged.bytes.ensureTotalCapacity(self.alloc, prefix.len + suffix.len);
        merged.bytes.appendSliceAssumeCapacity(prefix);
        merged.bytes.appendSliceAssumeCapacity(suffix);

        // All fallible work is done; commit by removing rows r1+1..=r2 and
        // replacing row r1 with the merged line.
        var remove_count = r2 - r1;
        while (remove_count > 0) : (remove_count -= 1) {
            var removed = self.lines.orderedRemove(r1 + 1);
            removed.deinit(self.alloc);
        }
        self.lines.items[r1].deinit(self.alloc);
        self.lines.items[r1] = merged;
    }

    /// Append line `row + 1` to line `row` and remove the former.  Returns the
    /// byte offset where the join happened.  On OOM the buffer is unchanged.
    pub fn joinWithNext(self: *Buffer, row: usize) std.mem.Allocator.Error!usize {
        std.debug.assert(row + 1 < self.lines.items.len);
        const join_col = self.lines.items[row].bytes.items.len;
        try self.lines.items[row].bytes.appendSlice(self.alloc, self.lines.items[row + 1].bytes.items);
        var removed = self.lines.orderedRemove(row + 1);
        removed.deinit(self.alloc);
        return join_col;
    }

    pub fn contentEql(self: *const Buffer, other: *const Buffer) bool {
        if (self.trailing_newline != other.trailing_newline) return false;
        if (self.lines.items.len != other.lines.items.len) return false;
        for (self.lines.items, other.lines.items) |*a, *b| {
            if (!std.mem.eql(u8, a.bytes.items, b.bytes.items)) return false;
        }
        return true;
    }
};

fn expectLines(buf: *const Buffer, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, buf.lineCount());
    for (expected, 0..) |want, i| {
        try std.testing.expectEqualStrings(want, buf.line(i));
    }
}

test "buffer init always has one line" {
    var buf = try Buffer.init(std.testing.allocator);
    defer buf.deinit();
    try std.testing.expectEqual(@as(usize, 1), buf.lineCount());
    try std.testing.expectEqualStrings("", buf.line(0));
    const bytes = try buf.toBytes(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("", bytes);
}

test "fromBytes and toBytes roundtrip edge cases" {
    const cases = [_][]const u8{
        "",
        "\n",
        "a",
        "a\n",
        "a\nb",
        "a\nb\n",
        "a\n\nb\n",
        "\n\n",
        "héllo 世界\nsecond line",
        "no final newline\nlast",
    };
    for (cases) |raw| {
        var buf = try Buffer.fromBytes(std.testing.allocator, raw);
        defer buf.deinit();
        const out = try buf.toBytes(std.testing.allocator);
        defer std.testing.allocator.free(out);
        try std.testing.expectEqualStrings(raw, out);
    }
}

test "fromBytes line structure" {
    var b1 = try Buffer.fromBytes(std.testing.allocator, "one\ntwo\n");
    defer b1.deinit();
    try expectLines(&b1, &.{ "one", "two" });
    try std.testing.expect(b1.trailing_newline);

    var b2 = try Buffer.fromBytes(std.testing.allocator, "one\ntwo");
    defer b2.deinit();
    try expectLines(&b2, &.{ "one", "two" });
    try std.testing.expect(!b2.trailing_newline);

    var b3 = try Buffer.fromBytes(std.testing.allocator, "\n");
    defer b3.deinit();
    try expectLines(&b3, &.{""});
    try std.testing.expect(b3.trailing_newline);

    var b4 = try Buffer.fromBytes(std.testing.allocator, "a\n\nb\n");
    defer b4.deinit();
    try expectLines(&b4, &.{ "a", "", "b" });
    try std.testing.expect(b4.trailing_newline);
}

test "clone is independent and equality works" {
    var a = try Buffer.fromBytes(std.testing.allocator, "alpha\nbeta\n");
    defer a.deinit();
    var b = try a.clone(std.testing.allocator);
    defer b.deinit();
    try std.testing.expect(a.contentEql(&b));
    try b.insertBytes(0, 5, "!");
    try std.testing.expect(!a.contentEql(&b));
    try std.testing.expectEqualStrings("alpha", a.line(0));
    try std.testing.expectEqualStrings("alpha!", b.line(0));
}

test "split, join and byte edits" {
    var buf = try Buffer.fromBytes(std.testing.allocator, "hello world\nnext");
    defer buf.deinit();
    try buf.splitLine(0, 5);
    try expectLines(&buf, &.{ "hello", " world", "next" });
    try buf.insertBytes(1, 0, "big");
    try expectLines(&buf, &.{ "hello", "big world", "next" });
    buf.deleteBytes(1, 3, 1);
    try expectLines(&buf, &.{ "hello", "bigworld", "next" });
    const jc = try buf.joinWithNext(0);
    try std.testing.expectEqual(@as(usize, 5), jc);
    try expectLines(&buf, &.{ "hellobigworld", "next" });
    _ = try buf.joinWithNext(0);
    try expectLines(&buf, &.{"hellobigworldnext"});
}

test "splitLine in the middle remains correct across list growth" {
    var buf = try Buffer.fromBytes(std.testing.allocator, "abcdef");
    defer buf.deinit();
    try buf.splitLine(0, 3);
    try expectLines(&buf, &.{ "abc", "def" });
    try buf.splitLine(1, 2);
    try expectLines(&buf, &.{ "abc", "de", "f" });
    try buf.splitLine(0, 1);
    try expectLines(&buf, &.{ "a", "bc", "de", "f" });
    try buf.splitLine(3, 0);
    try expectLines(&buf, &.{ "a", "bc", "de", "", "f" });
    try buf.splitLine(3, 0); // splitting an empty line twice should stay empty
    try expectLines(&buf, &.{ "a", "bc", "de", "", "", "f" });
}

test "deleteCharRange single and multi-line" {
    var buf = try Buffer.fromBytes(std.testing.allocator, "hello world\nsecond line\nthird");
    defer buf.deinit();
    try buf.deleteCharRange(0, 5, 0, 11); // remove " world"
    try expectLines(&buf, &.{ "hello", "second line", "third" });
    try buf.deleteCharRange(0, 2, 1, 6); // "he" + " line" -> "he line"
    try expectLines(&buf, &.{ "he line", "third" });
    try buf.deleteCharRange(0, 2, 1, 0); // delete newline after "he"
    try expectLines(&buf, &.{"hethird"});
    // End at line start removes the newline into an empty line.
    var b2 = try Buffer.fromBytes(std.testing.allocator, "abc\n\nxyz");
    defer b2.deinit();
    try b2.deleteCharRange(0, 0, 1, 0);
    try expectLines(&b2, &.{ "", "xyz" });
}

test "removeLineKeepOne keeps the invariant" {
    var buf = try Buffer.fromBytes(std.testing.allocator, "only");
    defer buf.deinit();
    buf.removeLineKeepOne(0);
    try std.testing.expectEqual(@as(usize, 1), buf.lineCount());
    try std.testing.expectEqualStrings("", buf.line(0));

    var b2 = try Buffer.fromBytes(std.testing.allocator, "a\nb");
    defer b2.deinit();
    b2.removeLineKeepOne(1);
    try expectLines(&b2, &.{"a"});
    b2.removeLineKeepOne(0);
    try expectLines(&b2, &.{""});
}

test "reverse split bytes and restore" {
    var buf = try Buffer.fromBytes(std.testing.allocator, "a中b\n");
    defer buf.deinit();
    try buf.splitLine(0, 4); // after 中 (1 + 3 bytes)
    try expectLines(&buf, &.{ "a中", "b" });
    _ = try buf.joinWithNext(0);
    try expectLines(&buf, &.{"a中b"});
    const out = try buf.toBytes(std.testing.allocator);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("a中b\n", out);
}
