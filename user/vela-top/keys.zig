//! Decode raw terminal input bytes into high-level key actions.

const std = @import("std");

pub const Key = enum {
    quit,
    pause,
    reset,
    faster,
    slower,
    help,
    redraw,
};

/// Parse a chunk of raw bytes into keys. Unknown bytes are ignored.
///
/// Escape handling: a lone ESC quits. If ESC is followed by more bytes it is
/// treated as an escape/CSI/SS3 sequence (arrow keys, function keys, ...) and
/// skipped instead of quitting, so a stray arrow key never kills the UI.
pub fn parseKeys(bytes: []const u8, out: []Key) []Key {
    var n: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b == 0x1b) {
            if (i + 1 >= bytes.len) {
                out[n] = .quit;
                n += 1;
                i += 1;
                continue;
            }
            i += 1;
            if (bytes[i] == '[' or bytes[i] == 'O') {
                i += 1;
                // CSI / SS3: consume parameter bytes until a final byte 0x40..0x7e.
                while (i < bytes.len) : (i += 1) {
                    const c = bytes[i];
                    if (c >= 0x40 and c <= 0x7e) {
                        i += 1;
                        break;
                    }
                }
            } else {
                // Alt+key: skip the ESC and the following byte.
                i += 1;
            }
            continue;
        }
        const key: ?Key = switch (b) {
            'q', 'Q', 0x03 => .quit, // 0x03 = Ctrl-C (raw mode delivers it as a byte)
            'p', 'P', ' ' => .pause,
            'r', 'R' => .reset,
            '+', '=' => .faster,
            '-', '_' => .slower,
            'h', 'H', '?' => .help,
            0x0c => .redraw, // Ctrl-L
            else => null,
        };
        if (key) |k| {
            out[n] = k;
            n += 1;
        }
        i += 1;
    }
    return out[0..n];
}

test "parseKeys maps printable keys" {
    var buf: [16]Key = undefined;
    const keys = parseKeys("q", &buf);
    try std.testing.expectEqualSlices(Key, &.{.quit}, keys);
    const keys2 = parseKeys("Q", &buf);
    try std.testing.expectEqualSlices(Key, &.{.quit}, keys2);
    const keys3 = parseKeys("pr", &buf);
    try std.testing.expectEqualSlices(Key, &.{ .pause, .reset }, keys3);
    const keys4 = parseKeys("+-=h?", &buf);
    try std.testing.expectEqualSlices(Key, &.{ .faster, .slower, .faster, .help, .help }, keys4);
    const keys5 = parseKeys("\x03\x0c", &buf);
    try std.testing.expectEqualSlices(Key, &.{ .quit, .redraw }, keys5);
}

test "parseKeys treats lone ESC as quit but ignores escape sequences" {
    var buf: [16]Key = undefined;
    try std.testing.expectEqualSlices(Key, &.{.quit}, parseKeys("\x1b", &buf));
    try std.testing.expectEqualSlices(Key, &.{}, parseKeys("\x1b[A", &buf));
    try std.testing.expectEqualSlices(Key, &.{}, parseKeys("\x1b[1;5C", &buf));
    try std.testing.expectEqualSlices(Key, &.{}, parseKeys("\x1bOP", &buf));
    // Keys after a sequence still decode.
    try std.testing.expectEqualSlices(Key, &.{ .help, .quit }, parseKeys("\x1b[A?q", &buf));
    // Unknown bytes (non-UTF8, NUL) are ignored.
    try std.testing.expectEqualSlices(Key, &.{}, parseKeys("\x00\xff\xfe", &buf));
}
