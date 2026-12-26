//! Braille graph primitives.
//!
//! A braille cell is a 2×4 dot matrix. We map bit k (0 = top row, 3 = bottom
//! row) of each 4-bit column mask to the matching Unicode braille dot:
//!
//!   left column bits   right column bits
//!   bit0 (top) -> 0x01   bit0 -> 0x08
//!   bit1       -> 0x02   bit1 -> 0x10
//!   bit2       -> 0x04   bit2 -> 0x20
//!   bit3       -> 0x40   bit3 -> 0x80

const std = @import("std");

/// Number of vertical dots filled for `value` on an axis of `max_value`,
/// clamped to [0, pixel_height]. Non-finite or non-positive inputs give 0.
pub fn dotsFor(value: f32, max_value: f32, pixel_height: usize) usize {
    if (pixel_height == 0) return 0;
    if (!(max_value > 0) or !(value > 0)) return 0;
    if (std.math.isNan(value) or std.math.isNan(max_value)) return 0;
    const ratio: f64 = @as(f64, value) / @as(f64, max_value);
    const clamped = std.math.clamp(ratio, 0.0, 1.0);
    const dots_f = @round(clamped * @as(f64, @floatFromInt(pixel_height)));
    if (dots_f <= 0) return 0;
    if (dots_f >= @as(f64, @floatFromInt(pixel_height))) return pixel_height;
    return @intFromFloat(dots_f);
}

/// Compose a Unicode braille codepoint from two 4-row masks (bit 0 = top row).
pub fn brailleCellFromRows(left_rows: u4, right_rows: u4) u21 {
    var bits: u8 = 0;
    if (left_rows & 0b0001 != 0) bits |= 0x01;
    if (left_rows & 0b0010 != 0) bits |= 0x02;
    if (left_rows & 0b0100 != 0) bits |= 0x04;
    if (left_rows & 0b1000 != 0) bits |= 0x40;
    if (right_rows & 0b0001 != 0) bits |= 0x08;
    if (right_rows & 0b0010 != 0) bits |= 0x10;
    if (right_rows & 0b0100 != 0) bits |= 0x20;
    if (right_rows & 0b1000 != 0) bits |= 0x80;
    return 0x2800 + @as(u21, bits);
}

/// UTF-8 bytes for a braille codepoint (3 bytes, range U+2800..U+28FF).
pub fn brailleSlice(cp: u21, out: *[4]u8) []const u8 {
    const n = std.unicode.utf8Encode(cp, out) catch {
        out[0] = ' ';
        return out[0..1];
    };
    return out[0..n];
}

/// Extract the 4-bit row mask (bit 0 = top of cell) for cell row `cell_row`
/// (0 = top) from a pixel column mask whose bit 0 is the top pixel.
/// `pixel_height = cell_rows * 4`; caller guarantees `cell_row < cell_rows`.
pub fn cellRowMask(top_down_mask: u64, cell_row: usize, cell_rows: usize) u4 {
    const pixel_height = cell_rows * 4;
    const first_pixel = cell_row * 4;
    var rows: u4 = 0;
    var k: usize = 0;
    while (k < 4) : (k += 1) {
        const p = first_pixel + k;
        if (p < pixel_height) {
            const bit = pixel_height - 1 - p;
            if ((top_down_mask >> @intCast(bit)) & 1 != 0) rows |= @as(u4, 1) << @intCast(k);
        }
    }
    return rows;
}

/// Build the pixel column mask (bit 0 = top pixel, bit `pixel_height-1` =
/// bottom pixel) for `value` on a graph `pixel_height` pixels tall.
pub fn columnMask(value: f32, max_value: f32, pixel_height: usize) u64 {
    const dots = dotsFor(value, max_value, pixel_height);
    if (dots == 0) return 0;
    // The lowest `dots` pixels are lit.
    const all_ones: u64 = if (pixel_height >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(pixel_height)) - 1;
    return (all_ones >> @intCast(pixel_height - dots)) & all_ones;
}

test "braille dot mapping" {
    try std.testing.expectEqual(@as(u21, 0x2800), brailleCellFromRows(0, 0));
    try std.testing.expectEqual(@as(u21, 0x2801), brailleCellFromRows(0b0001, 0));
    try std.testing.expectEqual(@as(u21, 0x2840), brailleCellFromRows(0b1000, 0));
    try std.testing.expectEqual(@as(u21, 0x2808), brailleCellFromRows(0, 0b0001));
    try std.testing.expectEqual(@as(u21, 0x2880), brailleCellFromRows(0, 0b1000));
    try std.testing.expectEqual(@as(u21, 0x28FF), brailleCellFromRows(0b1111, 0b1111));
    try std.testing.expectEqual(@as(u21, 0x2807), brailleCellFromRows(0b0111, 0));
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("⣿", brailleSlice(0x28FF, &buf));
    try std.testing.expectEqualStrings("⠀", brailleSlice(0x2800, &buf));
}

test "dotsFor scales and clamps" {
    try std.testing.expectEqual(@as(usize, 0), dotsFor(0, 100, 12));
    try std.testing.expectEqual(@as(usize, 6), dotsFor(50, 100, 12));
    try std.testing.expectEqual(@as(usize, 12), dotsFor(100, 100, 12));
    try std.testing.expectEqual(@as(usize, 12), dotsFor(250, 100, 12));
    try std.testing.expectEqual(@as(usize, 0), dotsFor(50, 0, 12));
    try std.testing.expectEqual(@as(usize, 0), dotsFor(std.math.nan(f32), 100, 12));
    try std.testing.expectEqual(@as(usize, 0), dotsFor(-5, 100, 12));
}

test "column masks and cell row extraction" {
    // 4 pixel rows, value 50 -> lower 2 pixels lit: bits 1 and 0 -> 0b0011.
    try std.testing.expectEqual(@as(u64, 0b0011), columnMask(50, 100, 4));
    // Full cell: top 2 rows of mask carry rows 0..1? 12 pixels, 50% -> lowest 6.
    const mask = columnMask(50, 100, 12);
    // Cell row 2 (pixels 8..11 = bottom): all four dots lit.
    try std.testing.expectEqual(@as(u4, 0b1111), cellRowMask(mask, 2, 3));
    // Cell row 1 (pixels 4..7): rows 6,7 lit -> bits 2 and 3.
    try std.testing.expectEqual(@as(u4, 0b1100), cellRowMask(mask, 1, 3));
    // Cell row 0 (pixels 0..3): empty.
    try std.testing.expectEqual(@as(u4, 0b0000), cellRowMask(mask, 0, 3));
    // A full column lights every pixel.
    try std.testing.expectEqual(@as(u64, (1 << 12) - 1), columnMask(100, 100, 12));
    try std.testing.expectEqual(@as(u4, 0b1111), cellRowMask(columnMask(100, 100, 4), 0, 1));
    // 25% of a single 4-dot cell lights only the bottom dot (row 3 -> bit 3).
    try std.testing.expectEqual(@as(u4, 0b1000), cellRowMask(columnMask(25, 100, 4), 0, 1));
    // The highest bit of a tall mask is the top pixel.
    try std.testing.expectEqual(@as(u4, 0b0001), cellRowMask(1 << 11, 0, 3));
}
