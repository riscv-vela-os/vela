//! Keyboard input decoder: turns raw terminal bytes into semantic `Key`
//! values.  It understands CSI/SS3 cursor and editing sequences, bracketed
//! paste markers, Ctrl keys, and UTF-8 split across reads.  A lone ESC is
//! resolved by the caller using a short poll timeout (`flush == true`).

const std = @import("std");
const unicode = @import("unicode.zig");

pub const Key = union(enum) {
    char: u21,
    ctrl: u8,
    enter,
    backspace,
    tab,
    escape,
    delete,
    insert,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    backtab,
    paste_start,
    paste_end,
    unknown,

    /// True for Ctrl-<letter>, e.g. `isCtrl('u')` matches byte 0x15.
    pub fn isCtrl(self: Key, letter: u8) bool {
        if (letter < 'a' or letter > 'z') return false;
        return switch (self) {
            .ctrl => |c| c == letter - 'a' + 1,
            else => false,
        };
    }

    pub fn isChar(self: Key, c: u8) bool {
        return switch (self) {
            .char => |cp| cp == c,
            else => false,
        };
    }
};

const Parse = struct {
    key: ?Key = null,
    consumed: usize = 0,
    incomplete: bool = false,
};

fn parseCsi(seq: []const u8) Key {
    // seq = bytes after "ESC [", including the final byte.
    const final = seq[seq.len - 1];
    const params = seq[0 .. seq.len - 1];
    switch (final) {
        'A' => return .up,
        'B' => return .down,
        'C' => return .right,
        'D' => return .left,
        'H' => return .home,
        'F' => return .end,
        'Z' => return .backtab,
        '~' => {
            var end: usize = 0;
            while (end < params.len and params[end] != ';') : (end += 1) {}
            const num = std.fmt.parseInt(u32, params[0..end], 10) catch return .unknown;
            return switch (num) {
                1, 7 => .home,
                4, 8 => .end,
                2 => .insert,
                3 => .delete,
                5 => .page_up,
                6 => .page_down,
                200 => .paste_start,
                201 => .paste_end,
                else => .unknown,
            };
        },
        else => return .unknown,
    }
}

fn parseOne(bytes: []const u8, flush: bool) Parse {
    if (bytes.len == 0) return .{ .incomplete = !flush };
    const b0 = bytes[0];

    if (b0 == 0x1b) {
        if (bytes.len == 1) {
            if (flush) return .{ .key = .escape, .consumed = 1 };
            return .{ .incomplete = true };
        }
        const b1 = bytes[1];
        if (b1 == '[') {
            var i: usize = 2;
            while (i < bytes.len) : (i += 1) {
                const b = bytes[i];
                if (b >= 0x40 and b <= 0x7E) {
                    return .{ .key = parseCsi(bytes[2 .. i + 1]), .consumed = i + 1 };
                }
                if (b < 0x20 or b > 0x3F) {
                    // Malformed CSI: treat the ESC as a standalone Escape and
                    // let the following bytes be decoded on their own.
                    return .{ .key = .escape, .consumed = 1 };
                }
            }
            if (flush) return .{ .key = .escape, .consumed = 1 };
            return .{ .incomplete = true };
        }
        if (b1 == 'O') {
            if (bytes.len < 3) {
                if (flush) return .{ .key = .escape, .consumed = 1 };
                return .{ .incomplete = true };
            }
            const key: Key = switch (bytes[2]) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                'H' => .home,
                'F' => .end,
                else => .unknown,
            };
            return .{ .key = key, .consumed = 3 };
        }
        // ESC followed by another byte: standalone Escape (Alt+key is not
        // mapped; the next byte is decoded normally).
        return .{ .key = .escape, .consumed = 1 };
    }

    switch (b0) {
        0x0d, 0x0a => return .{ .key = .enter, .consumed = 1 },
        0x09 => return .{ .key = .tab, .consumed = 1 },
        0x7f, 0x08 => return .{ .key = .backspace, .consumed = 1 },
        0x00...0x07, 0x0b, 0x0c, 0x0e...0x1a, 0x1c...0x1f => return .{ .key = .{ .ctrl = b0 }, .consumed = 1 },
        0x20...0x7e => return .{ .key = .{ .char = @intCast(b0) }, .consumed = 1 },
        else => {},
    }

    // UTF-8 multibyte sequence.
    const expected: usize = switch (b0) {
        0xC2...0xDF => 2,
        0xE0...0xEF => 3,
        0xF0...0xF4 => 4,
        else => return .{ .key = .{ .char = unicode.replacement }, .consumed = 1 },
    };
    var i: usize = 1;
    while (i < expected) : (i += 1) {
        if (i >= bytes.len) {
            if (flush) return .{ .key = .{ .char = unicode.replacement }, .consumed = 1 };
            return .{ .incomplete = true };
        }
        if ((bytes[i] & 0xC0) != 0x80) {
            // Invalid continuation: emit a replacement for the lead byte now;
            // the offending byte will be handled on the next call.
            return .{ .key = .{ .char = unicode.replacement }, .consumed = 1 };
        }
    }
    const d = unicode.decodeAt(bytes, 0);
    if (d.valid and d.len == expected) {
        return .{ .key = .{ .char = d.cp }, .consumed = expected };
    }
    return .{ .key = .{ .char = unicode.replacement }, .consumed = 1 };
}

pub const Decoder = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(alloc: std.mem.Allocator) Decoder {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Decoder) void {
        self.buf.deinit(self.alloc);
        self.* = undefined;
    }

    pub const max_pending = 64 * 1024;

    pub fn feed(self: *Decoder, bytes: []const u8) std.mem.Allocator.Error!void {
        // A normal read is at most a few KiB and every complete key is consumed
        // immediately.  Only a malformed/incomplete ESC or UTF-8 prefix stays
        // buffered; cap that pathological case so input can never grow memory
        // without bound.
        if (bytes.len >= max_pending) {
            self.buf.clearRetainingCapacity();
            try self.buf.appendSlice(self.alloc, bytes[bytes.len - max_pending ..]);
            return;
        }
        if (self.buf.items.len + bytes.len > max_pending) {
            self.buf.clearRetainingCapacity();
        }
        try self.buf.appendSlice(self.alloc, bytes);
    }

    pub fn pendingLen(self: *const Decoder) usize {
        return self.buf.items.len;
    }

    /// Decode the next key.  Returns null when more bytes are needed and
    /// `flush` is false.  With `flush == true`, an incomplete escape or UTF-8
    /// prefix is resolved immediately (ESC or U+FFFD) instead of waiting.
    pub fn next(self: *Decoder, flush: bool) ?Key {
        const p = parseOne(self.buf.items, flush);
        if (p.consumed > 0) {
            const remaining = self.buf.items.len - p.consumed;
            if (remaining > 0) {
                std.mem.copyForwards(u8, self.buf.items[0..remaining], self.buf.items[p.consumed..]);
            }
            self.buf.shrinkRetainingCapacity(remaining);
        }
        return p.key;
    }

    /// Clear any buffered partial input (e.g. after an error or paste).
    pub fn reset(self: *Decoder) void {
        self.buf.clearRetainingCapacity();
    }
};

fn collectKeys(alloc: std.mem.Allocator, input: []const u8, flush: bool) ![]Key {
    var dec = Decoder.init(alloc);
    defer dec.deinit();
    try dec.feed(input);
    var list: std.ArrayList(Key) = .empty;
    errdefer list.deinit(alloc);
    while (dec.next(flush)) |k| try list.append(alloc, k);
    return list.toOwnedSlice(alloc);
}

test "basic keys and ctrl keys" {
    const alloc = std.testing.allocator;
    const keys = try collectKeys(alloc, "a\r\n\t\x7f\x08\x01\x15\x03\x1b", true);
    defer alloc.free(keys);
    try std.testing.expectEqual(@as(usize, 10), keys.len);
    try std.testing.expect(keys[0].isChar('a'));
    try std.testing.expectEqual(Key.enter, keys[1]);
    try std.testing.expectEqual(Key.enter, keys[2]);
    try std.testing.expectEqual(Key.tab, keys[3]);
    try std.testing.expectEqual(Key.backspace, keys[4]);
    try std.testing.expectEqual(Key.backspace, keys[5]);
    try std.testing.expect(keys[6].isCtrl('a'));
    try std.testing.expect(keys[7].isCtrl('u'));
    try std.testing.expect(keys[8].isCtrl('c'));
    try std.testing.expectEqual(Key.escape, keys[9]);
}

test "CSI arrow, navigation and editing keys" {
    const alloc = std.testing.allocator;
    const input = "\x1b[A\x1b[B\x1b[C\x1b[D\x1b[H\x1b[F\x1b[1~\x1b[4~\x1b[7~\x1b[8~\x1b[2~\x1b[3~\x1b[5~\x1b[6~\x1b[Z";
    const keys = try collectKeys(alloc, input, true);
    defer alloc.free(keys);
    const expected = [_]Key{
        .up,     .down,   .right,   .left,      .home,
        .end,    .home,   .end,     .home,      .end,
        .insert, .delete, .page_up, .page_down, .backtab,
    };
    try std.testing.expectEqual(expected.len, keys.len);
    for (expected, keys) |e, k| try std.testing.expectEqual(e, k);
}

test "SS3 sequences and modified CSI" {
    const alloc = std.testing.allocator;
    const keys = try collectKeys(alloc, "\x1bOA\x1bOB\x1bOC\x1bOD\x1bOH\x1bOF\x1bOP\x1b[1;5C\x1b[3;2~", true);
    defer alloc.free(keys);
    const expected = [_]Key{ .up, .down, .right, .left, .home, .end, .unknown, .right, .delete };
    try std.testing.expectEqual(expected.len, keys.len);
    for (expected, keys) |e, k| try std.testing.expectEqual(e, k);
}

test "standalone escape waits and is resolved by flush" {
    const alloc = std.testing.allocator;
    var dec = Decoder.init(alloc);
    defer dec.deinit();
    try dec.feed("\x1b");
    try std.testing.expect(dec.next(false) == null);
    try std.testing.expectEqual(Key.escape, dec.next(true).?);
    // ESC followed by a printable key is Escape then the key.
    try dec.feed("\x1bx");
    try std.testing.expectEqual(Key.escape, dec.next(false).?);
    try std.testing.expect(dec.next(false).?.isChar('x'));
    // Incomplete CSI flushes as Escape, leaving the rest to be decoded as
    // ordinary characters.
    try dec.feed("\x1b[");
    try std.testing.expect(dec.next(false) == null);
    try std.testing.expectEqual(Key.escape, dec.next(true).?);
    try std.testing.expect(dec.next(false).?.isChar('['));
    // A complete CSI sequence decodes normally.
    try dec.feed("A\x1b[A");
    try std.testing.expect(dec.next(false).?.isChar('A'));
    try std.testing.expectEqual(Key.up, dec.next(false).?);
}

test "split UTF-8 across reads" {
    const alloc = std.testing.allocator;
    var dec = Decoder.init(alloc);
    defer dec.deinit();
    try dec.feed(&[_]u8{ 0xE4, 0xB8 }); // first two bytes of 中
    try std.testing.expect(dec.next(false) == null);
    try dec.feed(&[_]u8{0xAD}); // final byte
    const k = dec.next(false).?;
    try std.testing.expectEqual(@as(u21, 0x4E2D), k.char);
    try std.testing.expectEqual(@as(usize, 0), dec.pendingLen());

    // Emoji across three feeds.
    try dec.feed(&[_]u8{0xF0});
    try std.testing.expect(dec.next(false) == null);
    try dec.feed(&[_]u8{ 0x9F, 0x98 });
    try std.testing.expect(dec.next(false) == null);
    try dec.feed(&[_]u8{0x80});
    try std.testing.expectEqual(@as(u21, 0x1F600), dec.next(false).?.char);

    // Truncated sequence on flush becomes U+FFFD and does not eat the suffix.
    try dec.feed(&[_]u8{ 0xE4, 0xB8 });
    const r = dec.next(true).?;
    try std.testing.expectEqual(@as(u21, unicode.replacement), r.char);
    const r2 = dec.next(true).?;
    try std.testing.expectEqual(@as(u21, unicode.replacement), r2.char);
    try std.testing.expectEqual(@as(usize, 0), dec.pendingLen());
}

test "invalid UTF-8 bytes become replacement characters" {
    const alloc = std.testing.allocator;
    const keys = try collectKeys(alloc, &[_]u8{ 0xFF, 0x80, 0xC0, 'A', 0xE4, 'B' }, true);
    defer alloc.free(keys);
    try std.testing.expectEqual(@as(usize, 6), keys.len);
    try std.testing.expectEqual(@as(u21, unicode.replacement), keys[0].char);
    try std.testing.expectEqual(@as(u21, unicode.replacement), keys[1].char);
    try std.testing.expectEqual(@as(u21, unicode.replacement), keys[2].char);
    try std.testing.expect(keys[3].isChar('A'));
    try std.testing.expectEqual(@as(u21, unicode.replacement), keys[4].char);
    try std.testing.expect(keys[5].isChar('B'));
}

test "bracketed paste markers" {
    const alloc = std.testing.allocator;
    const keys = try collectKeys(alloc, "\x1b[200~hi\x1b[201~", true);
    defer alloc.free(keys);
    try std.testing.expectEqual(Key.paste_start, keys[0]);
    try std.testing.expect(keys[1].isChar('h'));
    try std.testing.expect(keys[2].isChar('i'));
    try std.testing.expectEqual(Key.paste_end, keys[3]);
}

test "malformed CSI releases escape and does not loop" {
    const alloc = std.testing.allocator;
    // ESC [ then a UTF-8 lead byte is not a valid CSI parameter/final byte.
    const keys = try collectKeys(alloc, "\x1b[\xE4\xB8\xAD", true);
    defer alloc.free(keys);
    try std.testing.expectEqual(Key.escape, keys[0]);
    try std.testing.expect(keys[1].isChar('['));
    try std.testing.expectEqual(@as(u21, 0x4E2D), keys[2].char);
}

test "Decoder.feed caps pathological pending input" {
    const alloc = std.testing.allocator;
    var dec = Decoder.init(alloc);
    defer dec.deinit();
    const huge = try alloc.alloc(u8, Decoder.max_pending + 4096);
    defer alloc.free(huge);
    @memset(huge, '0');
    huge[0] = 0x1b;
    huge[1] = '[';
    try dec.feed(huge);
    try std.testing.expect(dec.pendingLen() <= Decoder.max_pending);
    try dec.feed("\x1b[");
    try std.testing.expect(dec.pendingLen() <= Decoder.max_pending);
}
