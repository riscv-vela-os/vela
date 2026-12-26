//! Formatting and text helpers shared by the UI and tests.
//!
//! Every function writes into a caller-provided buffer so rendering never
//! allocates. All numeric inputs are validated: NaN / infinity / negatives are
//! treated as zero.

const std = @import("std");

pub fn clamp01(f: f32) f32 {
    if (std.math.isNan(f)) return 0;
    return std.math.clamp(f, 0.0, 1.0);
}

/// Clamp a ratio that is already in percent (0..100).
pub fn clampPct(v: f64) f32 {
    if (std.math.isNan(v) or std.math.isInf(v) or v <= 0) return 0;
    if (v >= 100) return 100;
    return @floatCast(v);
}

fn cleanNonNeg(v: f64) f64 {
    if (std.math.isNan(v) or std.math.isInf(v) or v <= 0) return 0;
    return v;
}

const unit_names = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB", "PiB" };

fn scaleBytes(bytes: f64) struct { value: f64, unit: []const u8, idx: usize } {
    var v = cleanNonNeg(bytes);
    var idx: usize = 0;
    while (v >= 1024.0 and idx + 1 < unit_names.len) : (idx += 1) {
        v /= 1024.0;
    }
    return .{ .value = v, .unit = unit_names[idx], .idx = idx };
}

/// Human-readable byte count, e.g. "0 B", "512 B", "1.50 KiB", "12.4 MiB".
pub fn fmtBytes(buf: []u8, bytes: f64) []const u8 {
    const su = scaleBytes(bytes);
    const v = su.value;
    if (su.idx == 0) {
        return std.fmt.bufPrint(buf, "{d:.0} {s}", .{ v, su.unit }) catch "";
    } else if (v >= 100.0) {
        return std.fmt.bufPrint(buf, "{d:.0} {s}", .{ v, su.unit }) catch "";
    } else if (v >= 10.0) {
        return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ v, su.unit }) catch "";
    } else {
        return std.fmt.bufPrint(buf, "{d:.2} {s}", .{ v, su.unit }) catch "";
    }
}

const compact_units = [_][]const u8{ "B", "K", "M", "G", "T", "P" };

/// Compact byte count without spaces, e.g. "0B", "512B", "1.5K", "12.4M".
pub fn fmtBytesCompact(buf: []u8, bytes: f64) []const u8 {
    var v = cleanNonNeg(bytes);
    var idx: usize = 0;
    while (v >= 1024.0 and idx + 1 < compact_units.len) : (idx += 1) {
        v /= 1024.0;
    }
    const unit = compact_units[idx];
    if (idx == 0 or v >= 100.0) {
        return std.fmt.bufPrint(buf, "{d:.0}{s}", .{ v, unit }) catch "";
    } else {
        return std.fmt.bufPrint(buf, "{d:.1}{s}", .{ v, unit }) catch "";
    }
}

/// Rate like "12.4 KiB/s".
pub fn fmtRate(buf: []u8, bytes_per_s: f64) []const u8 {
    var tmp: [24]u8 = undefined;
    const base = fmtBytes(&tmp, bytes_per_s);
    return std.fmt.bufPrint(buf, "{s}/s", .{base}) catch "";
}

/// Compact rate like "12.4K/s" or "512B/s" (fits narrow disk rows).
pub fn fmtRateCompact(buf: []u8, bytes_per_s: f64) []const u8 {
    var tmp: [16]u8 = undefined;
    const base = fmtBytesCompact(&tmp, bytes_per_s);
    return std.fmt.bufPrint(buf, "{s}/s", .{base}) catch "";
}

/// Percentage with a fixed number of decimals, e.g. "23.4%".
pub fn fmtPct(buf: []u8, pct: f32, decimals: u8) []const u8 {
    const v: f64 = cleanNonNeg(@floatCast(pct));
    return switch (decimals) {
        0 => std.fmt.bufPrint(buf, "{d:.0}%", .{v}),
        1 => std.fmt.bufPrint(buf, "{d:.1}%", .{v}),
        2 => std.fmt.bufPrint(buf, "{d:.2}%", .{v}),
        else => std.fmt.bufPrint(buf, "{d:.0}%", .{v}),
    } catch "";
}

/// Uptime: "MM:SS", "HH:MM:SS" or "Dd HH:MM".
pub fn fmtDuration(buf: []u8, seconds_in: f64) []const u8 {
    const total_f = cleanNonNeg(seconds_in);
    const total: u64 = @intFromFloat(@min(total_f, 1.0e12));
    const days = total / 86_400;
    const hours = (total % 86_400) / 3600;
    const mins = (total % 3600) / 60;
    const secs = total % 60;
    if (days > 0) {
        return std.fmt.bufPrint(buf, "{d}d {d:0>2}:{d:0>2}", .{ days, hours, mins }) catch "";
    } else if (hours > 0) {
        return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ hours, mins, secs }) catch "";
    } else {
        return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ mins, secs }) catch "";
    }
}

/// Interval label, e.g. "1.0s" or "0.25s" -> "0.3s"? We keep 100ms precision up to 2 decimals.
pub fn fmtInterval(buf: []u8, delay_ms: u32) []const u8 {
    const secs: f64 = @as(f64, @floatFromInt(delay_ms)) / 1000.0;
    // Steps are 100 ms, so two decimals always represent the interval exactly.
    if (delay_ms % 1000 == 0) {
        return std.fmt.bufPrint(buf, "{d:.1}s", .{secs}) catch "";
    } else {
        return std.fmt.bufPrint(buf, "{d:.2}s", .{secs}) catch "";
    }
}

/// Copy `src` into `dst`, replacing every byte outside printable ASCII with '?'.
///
/// /proc names are arbitrary byte strings (and can contain control characters),
/// so the UI never passes them to the terminal unsanitized. Printable ASCII is
/// exactly one terminal cell wide, which also keeps column alignment intact.
pub fn sanitize(dst: []u8, src: []const u8) []const u8 {
    const n = @min(dst.len, src.len);
    for (src[0..n], 0..) |b, i| {
        dst[i] = if (b >= 0x20 and b < 0x7f) b else '?';
    }
    return dst[0..n];
}

/// Truncate to `width` cells, appending '…' (one cell) when cut.
/// `tmp` must hold at least `width + 1` bytes. Input is expected to be
/// sanitized ASCII; the ellipsis itself is UTF-8 (3 bytes).
pub fn truncateRight(tmp: []u8, s: []const u8, width: usize) []const u8 {
    if (width == 0 or tmp.len == 0) return "";
    if (s.len <= width or width == 1) {
        if (s.len <= width) return s;
        return "…";
    }
    const keep = @min(width - 1, s.len);
    const ell = "…";
    if (tmp.len < keep + ell.len) {
        // Buffer too small for the ellipsis: emit a plain prefix that fits.
        const k = @min(keep, tmp.len);
        @memcpy(tmp[0..k], s[0..k]);
        return tmp[0..k];
    }
    @memcpy(tmp[0..keep], s[0..keep]);
    @memcpy(tmp[keep .. keep + ell.len], ell);
    return tmp[0 .. keep + ell.len];
}

/// Keep the tail of `s`, prefixing '…' when the beginning is cut. Used for
/// mount paths where the trailing component is the informative part.
pub fn truncateLeft(tmp: []u8, s: []const u8, width: usize) []const u8 {
    if (width == 0 or tmp.len == 0) return "";
    if (s.len <= width) return s;
    if (width == 1) return "…";
    const keep = @min(width - 1, s.len);
    const ell = "…";
    if (tmp.len < keep + ell.len) {
        // Buffer too small for the ellipsis: emit a plain suffix that fits.
        const k = @min(keep, tmp.len);
        @memcpy(tmp[0..k], s[s.len - k ..]);
        return tmp[0..k];
    }
    @memcpy(tmp[0..ell.len], ell);
    @memcpy(tmp[ell.len .. ell.len + keep], s[s.len - keep ..]);
    return tmp[0 .. ell.len + keep];
}

/// Right-align ASCII `text` in a field of `width` cells (leading spaces).
/// Returns `text` unchanged if it does not fit; never truncates.
pub fn padLeft(buf: []u8, text: []const u8, width: usize) []const u8 {
    if (text.len >= width) return text;
    if (buf.len < width) return text;
    const pad = width - text.len;
    @memset(buf[0..pad], ' ');
    @memcpy(buf[pad .. pad + text.len], text);
    return buf[0..width];
}

/// Left-align ASCII `text` in a field of `width` cells (trailing spaces).
pub fn padRight(buf: []u8, text: []const u8, width: usize) []const u8 {
    if (text.len >= width) return text;
    if (buf.len < width) return text;
    @memcpy(buf[0..text.len], text);
    @memset(buf[text.len..width], ' ');
    return buf[0..width];
}

/// Round `max_value` up to a "nice" binary scale (1, 2, 4 or 8 × 1024^k) for
/// graph axes. Zero/invalid input yields 1 KiB/s so graphs have a sane floor.
pub fn niceScale(max_value: f64) f64 {
    const m = cleanNonNeg(max_value);
    if (m <= 1024.0) return 1024.0;
    var unit: f64 = 1024.0;
    var guard: usize = 0;
    // Find the largest 1024^k that is <= m (so the ratio is in [1, 1024]).
    while (m > unit * 1024.0 and guard < 8) : (guard += 1) {
        unit *= 1024.0;
    }
    // Round the ratio up to the next power of two: a smooth 1,2,4,8,... ramp.
    var mult: f64 = 1.0;
    while (mult * unit < m and mult < 1024.0) {
        mult *= 2.0;
    }
    return unit * mult;
}

test "fmtBytes IEC units" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0 B", fmtBytes(&buf, 0));
    try std.testing.expectEqualStrings("512 B", fmtBytes(&buf, 512));
    try std.testing.expectEqualStrings("1.50 KiB", fmtBytes(&buf, 1536));
    try std.testing.expectEqualStrings("12.4 MiB", fmtBytes(&buf, 13_002_000));
    try std.testing.expectEqualStrings("2.00 GiB", fmtBytes(&buf, 2.0 * 1024 * 1024 * 1024));
    // Invalid inputs never produce NaN or negative output.
    try std.testing.expectEqualStrings("0 B", fmtBytes(&buf, std.math.nan(f64)));
    try std.testing.expectEqualStrings("0 B", fmtBytes(&buf, -42));
    try std.testing.expectEqualStrings("0 B", fmtBytes(&buf, std.math.inf(f64)));
}

test "fmtBytesCompact and rates" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0B", fmtBytesCompact(&buf, 0));
    try std.testing.expectEqualStrings("999B", fmtBytesCompact(&buf, 999));
    try std.testing.expectEqualStrings("1.5K", fmtBytesCompact(&buf, 1536));
    try std.testing.expectEqualStrings("12.4M", fmtBytesCompact(&buf, 13_002_000));
    try std.testing.expectEqualStrings("12.4 KiB/s", fmtRate(&buf, 12_700));
    try std.testing.expectEqualStrings("12.4K/s", fmtRateCompact(&buf, 12_700));
    try std.testing.expectEqualStrings("0B/s", fmtRateCompact(&buf, -1));
    try std.testing.expectEqualStrings("0 B/s", fmtRate(&buf, std.math.nan(f64)));
}

test "fmtPct fmtDuration fmtInterval" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("23.4%", fmtPct(&buf, 23.44, 1));
    try std.testing.expectEqualStrings("0.0%", fmtPct(&buf, -3, 1));
    try std.testing.expectEqualStrings("123%", fmtPct(&buf, 123.0, 0));
    try std.testing.expectEqualStrings("0%", fmtPct(&buf, std.math.nan(f32), 0));
    try std.testing.expectEqualStrings("00:42", fmtDuration(&buf, 42));
    try std.testing.expectEqualStrings("01:02:03", fmtDuration(&buf, 3723));
    try std.testing.expectEqualStrings("8d 03:58", fmtDuration(&buf, 8 * 86400 + 3 * 3600 + 58 * 60));
    try std.testing.expectEqualStrings("7d 00:00", fmtDuration(&buf, 7 * 86400));
    try std.testing.expectEqualStrings("00:00", fmtDuration(&buf, std.math.nan(f64)));
    try std.testing.expectEqualStrings("1.0s", fmtInterval(&buf, 1000));
    try std.testing.expectEqualStrings("0.25s", fmtInterval(&buf, 250));
}

test "sanitize replaces control and non-ascii bytes" {
    var buf: [32]u8 = undefined;
    const out = sanitize(&buf, "ok\x1b[31m\tname\xff\xc3\xa9");
    try std.testing.expectEqualStrings("ok?[31m?name???", out);
    var small: [3]u8 = undefined;
    try std.testing.expectEqualStrings("abc", sanitize(&small, "abcdef"));
}

test "truncateRight and truncateLeft keep cell width" {
    var tmp: [64]u8 = undefined;
    try std.testing.expectEqualStrings("abcdef", truncateRight(&tmp, "abcdef", 10));
    const cut = truncateRight(&tmp, "abcdefghij", 5);
    try std.testing.expectEqualStrings("abcd…", cut);
    var cells: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(cut).iterator();
    while (it.nextCodepoint()) |_| cells += 1;
    try std.testing.expectEqual(@as(usize, 5), cells);
    try std.testing.expectEqualStrings("…", truncateRight(&tmp, "abcdefghij", 1));
    try std.testing.expectEqualStrings("", truncateRight(&tmp, "abc", 0));

    const left = truncateLeft(&tmp, "/very/long/path/here", 8);
    try std.testing.expectEqualStrings("…th/here", left);
    try std.testing.expectEqualStrings("/", truncateLeft(&tmp, "/", 4));

    // Undersized scratch buffers never overflow: plain prefix/suffix instead.
    var tiny: [4]u8 = undefined;
    try std.testing.expectEqualStrings("abcd", truncateRight(&tiny, "abcdefghij", 8));
    try std.testing.expectEqualStrings("here", truncateLeft(&tiny, "/very/long/path/here", 10));
}

test "niceScale picks binary steps" {
    try std.testing.expectEqual(@as(f64, 1024.0), niceScale(0));
    try std.testing.expectEqual(@as(f64, 1024.0), niceScale(500));
    try std.testing.expectEqual(@as(f64, 2048.0), niceScale(1500));
    try std.testing.expectEqual(@as(f64, 4096.0), niceScale(3000));
    try std.testing.expectEqual(@as(f64, 8192.0), niceScale(8000));
    // Smooth ramp: 9000 B/s -> 16 KiB/s (not a 128x jump to 1 MiB/s).
    try std.testing.expectEqual(@as(f64, 16384.0), niceScale(9000));
    try std.testing.expectEqual(@as(f64, 65536.0), niceScale(36100));
    try std.testing.expectEqual(@as(f64, 1024.0 * 1024.0), niceScale(1024.0 * 1024.0));
    try std.testing.expectEqual(@as(f64, 4.0 * 1024.0 * 1024.0), niceScale(3.0 * 1024.0 * 1024.0));
    try std.testing.expectEqual(@as(f64, 1024.0), niceScale(std.math.nan(f64)));
    try std.testing.expectEqual(@as(f64, 1024.0), niceScale(-10));
}
