//! UTF-8 decoding, codepoint-aware boundary helpers and terminal display width.
//!
//! The rest of the editor never indexes into a line by "characters": columns
//! are byte offsets that are kept on UTF-8 codepoint boundaries.  Invalid
//! bytes are treated as a one-byte U+FFFD so that even arbitrary binary-ish
//! files stay navigable and editable without ever corrupting valid sequences.

const std = @import("std");

pub const replacement: u21 = 0xFFFD;

pub const Decoded = struct {
    cp: u21,
    len: u8,
    valid: bool,
};

/// Decode one codepoint at `pos`.  On malformed input this consumes exactly
/// one byte and returns U+FFFD with `valid == false`.
pub fn decodeAt(s: []const u8, pos: usize) Decoded {
    if (pos >= s.len) return .{ .cp = replacement, .len = 0, .valid = false };
    const b0 = s[pos];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1, .valid = true };

    if (b0 >= 0xC2 and b0 <= 0xDF) {
        if (pos + 1 < s.len and isCont(s[pos + 1])) {
            const cp: u21 = (@as(u21, b0 & 0x1F) << 6) | @as(u21, s[pos + 1] & 0x3F);
            return .{ .cp = cp, .len = 2, .valid = true };
        }
    } else if (b0 >= 0xE0 and b0 <= 0xEF) {
        if (pos + 2 < s.len) {
            const b1 = s[pos + 1];
            const b2 = s[pos + 2];
            const b1_ok = switch (b0) {
                0xE0 => b1 >= 0xA0 and b1 <= 0xBF,
                0xED => b1 >= 0x80 and b1 <= 0x9F,
                else => isCont(b1),
            };
            if (b1_ok and isCont(b2)) {
                const cp: u21 = (@as(u21, b0 & 0x0F) << 12) |
                    (@as(u21, b1 & 0x3F) << 6) |
                    @as(u21, b2 & 0x3F);
                return .{ .cp = cp, .len = 3, .valid = true };
            }
        }
    } else if (b0 >= 0xF0 and b0 <= 0xF4) {
        if (pos + 3 < s.len) {
            const b1 = s[pos + 1];
            const b2 = s[pos + 2];
            const b3 = s[pos + 3];
            const b1_ok = switch (b0) {
                0xF0 => b1 >= 0x90 and b1 <= 0xBF,
                0xF4 => b1 >= 0x80 and b1 <= 0x8F,
                else => isCont(b1),
            };
            if (b1_ok and isCont(b2) and isCont(b3)) {
                const cp: u21 = (@as(u21, b0 & 0x07) << 18) |
                    (@as(u21, b1 & 0x3F) << 12) |
                    (@as(u21, b2 & 0x3F) << 6) |
                    @as(u21, b3 & 0x3F);
                return .{ .cp = cp, .len = 4, .valid = true };
            }
        }
    }

    return .{ .cp = replacement, .len = 1, .valid = false };
}

fn isCont(b: u8) bool {
    return (b & 0xC0) == 0x80;
}

/// Encode `cp` into `out` and return the used slice.  Surrogates and values
/// above U+10FFFF are replaced by U+FFFD.
pub fn encodeUtf8(cp_in: u21, out: *[4]u8) []const u8 {
    var cp = cp_in;
    if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) cp = replacement;
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return out[0..1];
    } else if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return out[0..2];
    } else if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return out[0..3];
    } else {
        out[0] = @intCast(0xF0 | (cp >> 18));
        out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[3] = @intCast(0x80 | (cp & 0x3F));
        return out[0..4];
    }
}

/// Byte offset of the next codepoint boundary after `pos` (clamped to len).
pub fn nextBoundary(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    const d = decodeAt(s, pos);
    return @min(s.len, pos + @as(usize, d.len));
}

/// Byte offset of the codepoint boundary before `pos`.  If `pos` is in the
/// middle of a valid sequence, the start of that sequence is returned.
pub fn prevBoundary(s: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    const p = @min(pos, s.len);
    var start = p - 1;
    // Walk back at most three continuation bytes.  `decodeAt` validates the
    // whole sequence, so stray continuation bytes are stepped over one at a
    // time instead of being swallowed.
    var steps: usize = 0;
    while (start > 0 and steps < 3 and isCont(s[start])) : (steps += 1) {
        start -= 1;
    }
    const d = decodeAt(s, start);
    // `start` is the lead byte of a valid sequence that contains `p` (either
    // ending exactly at `p`, or with `p` inside the sequence).
    if (d.valid and start < p and start + @as(usize, d.len) >= p) return start;
    // Stray invalid/continuation bytes are stepped over one at a time.
    return p - 1;
}

/// Largest valid cursor byte offset in Normal/Visual mode (start of the last
/// codepoint, or 0 for an empty line).
pub fn lastCharStart(s: []const u8) usize {
    if (s.len == 0) return 0;
    return prevBoundary(s, s.len);
}

/// True if `pos` is zero-width (combining mark, variation selector, ZWJ, ...).
pub fn isZeroWidth(cp: u21) bool {
    if (cp == 0) return true;
    if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0)) return true;
    if (cp == 0x00AD) return true; // soft hyphen
    if (cp >= 0x0300 and cp <= 0x036F) return true;
    if (cp >= 0x0483 and cp <= 0x0489) return true;
    if (cp >= 0x0591 and cp <= 0x05BD) return true;
    if (cp == 0x05BF or cp == 0x05C1 or cp == 0x05C2 or cp == 0x05C4 or cp == 0x05C5 or cp == 0x05C7) return true;
    if (cp >= 0x0610 and cp <= 0x061A) return true;
    if (cp >= 0x064B and cp <= 0x065F) return true;
    if (cp == 0x0670) return true;
    if (cp >= 0x06D6 and cp <= 0x06DC) return true;
    if (cp >= 0x06DF and cp <= 0x06E4) return true;
    if (cp >= 0x06E7 and cp <= 0x06E8) return true;
    if (cp >= 0x06EA and cp <= 0x06ED) return true;
    if (cp >= 0x0711 and cp <= 0x0711) return true;
    if (cp >= 0x0730 and cp <= 0x074A) return true;
    if (cp >= 0x07A6 and cp <= 0x07B0) return true;
    if (cp >= 0x07EB and cp <= 0x07F3) return true;
    if (cp >= 0x0816 and cp <= 0x0819) return true;
    if (cp >= 0x081B and cp <= 0x0823) return true;
    if (cp >= 0x0825 and cp <= 0x0827) return true;
    if (cp >= 0x0829 and cp <= 0x082D) return true;
    if (cp >= 0x0859 and cp <= 0x085B) return true;
    if (cp >= 0x08D3 and cp <= 0x0902) return true;
    if (cp == 0x093A or cp == 0x093C) return true;
    if (cp >= 0x0941 and cp <= 0x0948) return true;
    if (cp == 0x094D) return true;
    if (cp >= 0x0951 and cp <= 0x0957) return true;
    if (cp >= 0x0962 and cp <= 0x0963) return true;
    if (cp >= 0x0981 and cp <= 0x0981) return true;
    if (cp == 0x09BC) return true;
    if (cp >= 0x09C1 and cp <= 0x09C4) return true;
    if (cp == 0x09CD) return true;
    if (cp >= 0x0A01 and cp <= 0x0A02) return true;
    if (cp == 0x0A3C) return true;
    if (cp >= 0x0A41 and cp <= 0x0A42) return true;
    if (cp >= 0x0A47 and cp <= 0x0A48) return true;
    if (cp >= 0x0A4B and cp <= 0x0A4D) return true;
    if (cp == 0x0A51) return true;
    if (cp >= 0x0A70 and cp <= 0x0A71) return true;
    if (cp == 0x0A75) return true;
    if (cp >= 0x0ABC and cp <= 0x0ABC) return true;
    if (cp >= 0x0AC1 and cp <= 0x0AC5) return true;
    if (cp >= 0x0AC7 and cp <= 0x0AC8) return true;
    if (cp == 0x0ACD) return true;
    if (cp >= 0x0B01 and cp <= 0x0B01) return true;
    if (cp == 0x0B3C) return true;
    if (cp == 0x0B3F) return true;
    if (cp >= 0x0B41 and cp <= 0x0B44) return true;
    if (cp == 0x0B4D) return true;
    if (cp >= 0x0B56 and cp <= 0x0B56) return true;
    if (cp >= 0x0B62 and cp <= 0x0B63) return true;
    if (cp == 0x0B82) return true;
    if (cp == 0x0BC0) return true;
    if (cp == 0x0BCD) return true;
    if (cp >= 0x0C00 and cp <= 0x0C00) return true;
    if (cp >= 0x0C3E and cp <= 0x0C40) return true;
    if (cp >= 0x0C46 and cp <= 0x0C48) return true;
    if (cp >= 0x0C4A and cp <= 0x0C4D) return true;
    if (cp >= 0x0C55 and cp <= 0x0C56) return true;
    if (cp >= 0x0C62 and cp <= 0x0C63) return true;
    if (cp == 0x0C81) return true;
    if (cp == 0x0CBC) return true;
    if (cp == 0x0CBF) return true;
    if (cp == 0x0CC6) return true;
    if (cp >= 0x0CCC and cp <= 0x0CCD) return true;
    if (cp >= 0x0CE2 and cp <= 0x0CE3) return true;
    if (cp >= 0x0D00 and cp <= 0x0D01) return true;
    if (cp >= 0x0D3B and cp <= 0x0D3C) return true;
    if (cp >= 0x0D41 and cp <= 0x0D44) return true;
    if (cp == 0x0D4D) return true;
    if (cp >= 0x0D62 and cp <= 0x0D63) return true;
    if (cp == 0x0DCA) return true;
    if (cp >= 0x0DD2 and cp <= 0x0DD4) return true;
    if (cp == 0x0DD6) return true;
    if (cp == 0x0E31) return true;
    if (cp >= 0x0E34 and cp <= 0x0E3A) return true;
    if (cp >= 0x0E47 and cp <= 0x0E4E) return true;
    if (cp == 0x0EB1) return true;
    if (cp >= 0x0EB4 and cp <= 0x0EBC) return true;
    if (cp >= 0x0EC8 and cp <= 0x0ECD) return true;
    if (cp >= 0x0F18 and cp <= 0x0F19) return true;
    if (cp == 0x0F35 or cp == 0x0F37 or cp == 0x0F39) return true;
    if (cp >= 0x0F71 and cp <= 0x0F7E) return true;
    if (cp >= 0x0F80 and cp <= 0x0F84) return true;
    if (cp >= 0x0F86 and cp <= 0x0F87) return true;
    if (cp >= 0x0F8D and cp <= 0x0F97) return true;
    if (cp >= 0x0F99 and cp <= 0x0FBC) return true;
    if (cp == 0x0FC6) return true;
    if (cp >= 0x102D and cp <= 0x1030) return true;
    if (cp >= 0x1032 and cp <= 0x1037) return true;
    if (cp >= 0x1039 and cp <= 0x103A) return true;
    if (cp >= 0x103D and cp <= 0x103E) return true;
    if (cp >= 0x1058 and cp <= 0x1059) return true;
    if (cp >= 0x105E and cp <= 0x1060) return true;
    if (cp >= 0x1071 and cp <= 0x1074) return true;
    if (cp == 0x1082) return true;
    if (cp >= 0x1085 and cp <= 0x1086) return true;
    if (cp == 0x108D) return true;
    if (cp == 0x109D) return true;
    if (cp >= 0x1160 and cp <= 0x11FF) return true; // Hangul Jamo medial/final
    if (cp >= 0x135D and cp <= 0x135F) return true;
    if (cp >= 0x1712 and cp <= 0x1714) return true;
    if (cp >= 0x1732 and cp <= 0x1734) return true;
    if (cp >= 0x1752 and cp <= 0x1753) return true;
    if (cp >= 0x1772 and cp <= 0x1773) return true;
    if (cp >= 0x17B4 and cp <= 0x17B5) return true;
    if (cp >= 0x17B7 and cp <= 0x17BD) return true;
    if (cp == 0x17C6) return true;
    if (cp >= 0x17C9 and cp <= 0x17D3) return true;
    if (cp == 0x17DD) return true;
    if (cp >= 0x180B and cp <= 0x180E) return true;
    if (cp == 0x1885 or cp == 0x1886) return true;
    if (cp == 0x18A9) return true;
    if (cp >= 0x1920 and cp <= 0x1922) return true;
    if (cp >= 0x1927 and cp <= 0x1928) return true;
    if (cp == 0x1932) return true;
    if (cp >= 0x1939 and cp <= 0x193B) return true;
    if (cp >= 0x1A17 and cp <= 0x1A18) return true;
    if (cp == 0x1A1B) return true;
    if (cp == 0x1A56) return true;
    if (cp >= 0x1A58 and cp <= 0x1A5E) return true;
    if (cp == 0x1A60) return true;
    if (cp == 0x1A62) return true;
    if (cp >= 0x1A65 and cp <= 0x1A6C) return true;
    if (cp >= 0x1A73 and cp <= 0x1A7C) return true;
    if (cp == 0x1A7F) return true;
    if (cp >= 0x1AB0 and cp <= 0x1AFF) return true;
    if (cp >= 0x1B00 and cp <= 0x1B03) return true;
    if (cp == 0x1B34) return true;
    if (cp >= 0x1B36 and cp <= 0x1B3A) return true;
    if (cp == 0x1B3C) return true;
    if (cp == 0x1B42) return true;
    if (cp >= 0x1B6B and cp <= 0x1B73) return true;
    if (cp >= 0x1B80 and cp <= 0x1B81) return true;
    if (cp >= 0x1BA2 and cp <= 0x1BA5) return true;
    if (cp >= 0x1BA8 and cp <= 0x1BA9) return true;
    if (cp >= 0x1BAB and cp <= 0x1BAD) return true;
    if (cp == 0x1BE6) return true;
    if (cp >= 0x1BE8 and cp <= 0x1BE9) return true;
    if (cp == 0x1BED) return true;
    if (cp >= 0x1BEF and cp <= 0x1BF1) return true;
    if (cp >= 0x1C2C and cp <= 0x1C33) return true;
    if (cp >= 0x1C36 and cp <= 0x1C37) return true;
    if (cp >= 0x1CD0 and cp <= 0x1CD2) return true;
    if (cp >= 0x1CD4 and cp <= 0x1CE0) return true;
    if (cp >= 0x1CE2 and cp <= 0x1CE8) return true;
    if (cp == 0x1CED) return true;
    if (cp == 0x1CF4) return true;
    if (cp >= 0x1CF8 and cp <= 0x1CF9) return true;
    if (cp >= 0x1DC0 and cp <= 0x1DFF) return true;
    if (cp >= 0x200B and cp <= 0x200F) return true;
    if (cp >= 0x202A and cp <= 0x202E) return true;
    if (cp >= 0x2060 and cp <= 0x206F) return true;
    if (cp >= 0x20D0 and cp <= 0x20FF) return true;
    if (cp >= 0x2CEF and cp <= 0x2CF1) return true;
    if (cp == 0x2D7F) return true;
    if (cp >= 0x2DE0 and cp <= 0x2DFF) return true;
    if (cp >= 0x302A and cp <= 0x302D) return true;
    if (cp >= 0x3099 and cp <= 0x309A) return true;
    if (cp >= 0xA66F and cp <= 0xA672) return true;
    if (cp >= 0xA674 and cp <= 0xA67D) return true;
    if (cp >= 0xA69E and cp <= 0xA69F) return true;
    if (cp >= 0xA6F0 and cp <= 0xA6F1) return true;
    if (cp == 0xA802) return true;
    if (cp == 0xA806) return true;
    if (cp == 0xA80B) return true;
    if (cp >= 0xA825 and cp <= 0xA826) return true;
    if (cp == 0xA8C4) return true;
    if (cp >= 0xA8E0 and cp <= 0xA8F1) return true;
    if (cp >= 0xA926 and cp <= 0xA92D) return true;
    if (cp >= 0xA947 and cp <= 0xA951) return true;
    if (cp >= 0xA980 and cp <= 0xA982) return true;
    if (cp == 0xA9B3) return true;
    if (cp >= 0xA9B6 and cp <= 0xA9B9) return true;
    if (cp >= 0xA9BC and cp <= 0xA9BD) return true;
    if (cp == 0xA9E5) return true;
    if (cp >= 0xAA29 and cp <= 0xAA2E) return true;
    if (cp >= 0xAA31 and cp <= 0xAA32) return true;
    if (cp >= 0xAA35 and cp <= 0xAA36) return true;
    if (cp == 0xAA43) return true;
    if (cp == 0xAA4C) return true;
    if (cp == 0xAA7C) return true;
    if (cp == 0xAAB0) return true;
    if (cp >= 0xAAB2 and cp <= 0xAAB4) return true;
    if (cp >= 0xAAB7 and cp <= 0xAAB8) return true;
    if (cp >= 0xAABE and cp <= 0xAABF) return true;
    if (cp == 0xAAC1) return true;
    if (cp >= 0xAAEC and cp <= 0xAAED) return true;
    if (cp == 0xAAF6) return true;
    if (cp == 0xABE5 or cp == 0xABE8 or cp == 0xABED) return true;
    if (cp == 0xFB1E) return true;
    if (cp >= 0xFE00 and cp <= 0xFE0F) return true; // variation selectors
    if (cp >= 0xFE20 and cp <= 0xFE2F) return true;
    if (cp == 0xFEFF) return true; // BOM / zero width no-break space
    if (cp >= 0xFFF9 and cp <= 0xFFFB) return true;
    if (cp >= 0x101FD and cp <= 0x101FD) return true;
    if (cp >= 0x102E0 and cp <= 0x102E0) return true;
    if (cp >= 0x10376 and cp <= 0x1037A) return true;
    if (cp >= 0x10A01 and cp <= 0x10A0F) return true;
    if (cp >= 0x10A38 and cp <= 0x10A3F) return true;
    if (cp >= 0x10AE5 and cp <= 0x10AE6) return true;
    if (cp >= 0x11001 and cp <= 0x11001) return true;
    if (cp >= 0x11038 and cp <= 0x11046) return true;
    if (cp >= 0x1107F and cp <= 0x11081) return true;
    if (cp >= 0x110B3 and cp <= 0x110B6) return true;
    if (cp >= 0x110B9 and cp <= 0x110BA) return true;
    if (cp >= 0x11100 and cp <= 0x11102) return true;
    if (cp >= 0x11127 and cp <= 0x1112B) return true;
    if (cp >= 0x1112D and cp <= 0x11134) return true;
    if (cp >= 0x11173 and cp <= 0x11173) return true;
    if (cp >= 0x11180 and cp <= 0x11181) return true;
    if (cp >= 0x111B6 and cp <= 0x111BE) return true;
    if (cp >= 0x1122F and cp <= 0x11231) return true;
    if (cp >= 0x11234 and cp <= 0x11234) return true;
    if (cp >= 0x11236 and cp <= 0x11237) return true;
    if (cp >= 0x112DF and cp <= 0x112DF) return true;
    if (cp >= 0x112E3 and cp <= 0x112EA) return true;
    if (cp >= 0x11300 and cp <= 0x11301) return true;
    if (cp >= 0x1133B and cp <= 0x1133C) return true;
    if (cp >= 0x11340 and cp <= 0x11340) return true;
    if (cp >= 0x11366 and cp <= 0x1136C) return true;
    if (cp >= 0x11370 and cp <= 0x11374) return true;
    if (cp >= 0x11438 and cp <= 0x1143F) return true;
    if (cp >= 0x11442 and cp <= 0x11444) return true;
    if (cp >= 0x11446 and cp <= 0x11446) return true;
    if (cp >= 0x114B3 and cp <= 0x114B8) return true;
    if (cp >= 0x114BA and cp <= 0x114BA) return true;
    if (cp >= 0x114BF and cp <= 0x114C0) return true;
    if (cp >= 0x114C2 and cp <= 0x114C3) return true;
    if (cp >= 0x115B2 and cp <= 0x115B5) return true;
    if (cp >= 0x115BC and cp <= 0x115BD) return true;
    if (cp >= 0x115BF and cp <= 0x115C0) return true;
    if (cp >= 0x115DC and cp <= 0x115DD) return true;
    if (cp >= 0x11633 and cp <= 0x1163A) return true;
    if (cp >= 0x1163D and cp <= 0x1163D) return true;
    if (cp >= 0x1163F and cp <= 0x11640) return true;
    if (cp >= 0x116AB and cp <= 0x116AB) return true;
    if (cp >= 0x116AD and cp <= 0x116AD) return true;
    if (cp >= 0x116B0 and cp <= 0x116B5) return true;
    if (cp >= 0x116B7 and cp <= 0x116B7) return true;
    if (cp >= 0x1171D and cp <= 0x1171F) return true;
    if (cp >= 0x11722 and cp <= 0x11725) return true;
    if (cp >= 0x11727 and cp <= 0x1172B) return true;
    if (cp >= 0x11C30 and cp <= 0x11C36) return true;
    if (cp >= 0x11C38 and cp <= 0x11C3D) return true;
    if (cp == 0x11C3F) return true;
    if (cp >= 0x11C92 and cp <= 0x11CA7) return true;
    if (cp >= 0x11CAA and cp <= 0x11CB0) return true;
    if (cp >= 0x11CB2 and cp <= 0x11CB3) return true;
    if (cp >= 0x11CB5 and cp <= 0x11CB6) return true;
    if (cp >= 0x16AF0 and cp <= 0x16AF4) return true;
    if (cp >= 0x16B30 and cp <= 0x16B36) return true;
    if (cp >= 0x16F8F and cp <= 0x16F92) return true;
    if (cp >= 0x1BC9D and cp <= 0x1BC9E) return true;
    if (cp >= 0x1D167 and cp <= 0x1D169) return true;
    if (cp >= 0x1D17B and cp <= 0x1D182) return true;
    if (cp >= 0x1D185 and cp <= 0x1D18B) return true;
    if (cp >= 0x1D1AA and cp <= 0x1D1AD) return true;
    if (cp >= 0x1D242 and cp <= 0x1D244) return true;
    if (cp >= 0x1DA00 and cp <= 0x1DA36) return true;
    if (cp >= 0x1DA3B and cp <= 0x1DA6C) return true;
    if (cp >= 0x1DA75 and cp <= 0x1DA75) return true;
    if (cp >= 0x1DA84 and cp <= 0x1DA84) return true;
    if (cp >= 0x1DA9B and cp <= 0x1DA9F) return true;
    if (cp >= 0x1DAA1 and cp <= 0x1DAAF) return true;
    if (cp >= 0x1E000 and cp <= 0x1E02A) return true;
    if (cp >= 0x1E130 and cp <= 0x1E136) return true;
    if (cp >= 0x1E2EC and cp <= 0x1E2EF) return true;
    if (cp >= 0x1E8D0 and cp <= 0x1E8D6) return true;
    if (cp >= 0x1E944 and cp <= 0x1E94A) return true;
    if (cp >= 0xE0100 and cp <= 0xE01EF) return true; // variation selectors supplement
    return false;
}

/// Terminal cell width of a single codepoint (wcwidth-like, simplified).
pub fn codepointWidth(cp: u21) usize {
    if (isZeroWidth(cp)) return 0;
    if (isWide(cp)) return 2;
    return 1;
}

pub fn isWide(cp: u21) bool {
    if (cp < 0x1100) return false;
    if (cp >= 0x1100 and cp <= 0x115F) return true;
    if (cp == 0x2329 or cp == 0x232A) return true;
    if (cp >= 0x2E80 and cp <= 0x303E) return true;
    if (cp >= 0x3041 and cp <= 0x33FF) return true;
    if (cp >= 0x3400 and cp <= 0x4DBF) return true;
    if (cp >= 0x4E00 and cp <= 0x9FFF) return true;
    if (cp >= 0xA000 and cp <= 0xA4CF) return true;
    if (cp >= 0xA960 and cp <= 0xA97F) return true;
    if (cp >= 0xAC00 and cp <= 0xD7A3) return true;
    if (cp >= 0xF900 and cp <= 0xFAFF) return true;
    if (cp >= 0xFE10 and cp <= 0xFE19) return true;
    if (cp >= 0xFE30 and cp <= 0xFE6F) return true;
    if (cp >= 0xFF00 and cp <= 0xFF60) return true;
    if (cp >= 0xFFE0 and cp <= 0xFFE6) return true;
    if (cp >= 0x1B000 and cp <= 0x1B2FF) return true;
    if (cp >= 0x1F200 and cp <= 0x1F251) return true;
    if (cp >= 0x1F300 and cp <= 0x1FAFF) return true;
    if (cp >= 0x20000 and cp <= 0x3FFFD) return true;
    return false;
}

/// Width of the unit starting at `pos` in `s` when it starts at display
/// column `col`.  Tabs expand to the next tabstop, control bytes are drawn as
/// `^X` (two cells), combining marks are zero width and malformed bytes take
/// one cell.
pub fn unitWidthAt(s: []const u8, pos: usize, col: usize, tabstop: usize) usize {
    const b = s[pos];
    if (b == '\t') {
        const ts = if (tabstop == 0) 1 else tabstop;
        return ts - (col % ts);
    }
    if (b < 0x20 or b == 0x7F) return 2;
    const d = decodeAt(s, pos);
    if (!d.valid) return 1;
    return codepointWidth(d.cp);
}

/// Display column (0-based cells from the start of the line) of byte offset
/// `byte_col`.  `byte_col` is clamped to the line length.
pub fn displayCol(s: []const u8, byte_col: usize, tabstop: usize) usize {
    const limit = @min(byte_col, s.len);
    var pos: usize = 0;
    var col: usize = 0;
    while (pos < limit) {
        const w = unitWidthAt(s, pos, col, tabstop);
        const d = decodeAt(s, pos);
        pos += @max(1, @as(usize, d.len));
        col += w;
    }
    return col;
}

pub fn lineDisplayWidth(s: []const u8, tabstop: usize) usize {
    return displayCol(s, s.len, tabstop);
}

/// Find a cursor byte offset for the given display column.  Columns inside a
/// wide character or tab snap to the start of that unit.  When `allow_end` is
/// false the result never exceeds the start of the last codepoint.
pub fn byteForDisplayCol(s: []const u8, target: usize, tabstop: usize, allow_end: bool) usize {
    if (s.len == 0) return 0;
    var pos: usize = 0;
    var col: usize = 0;
    while (pos < s.len) {
        const w = unitWidthAt(s, pos, col, tabstop);
        if (target <= col) return pos;
        if (target < col + w) return pos;
        const d = decodeAt(s, pos);
        pos += @max(1, @as(usize, d.len));
        col += w;
    }
    return if (allow_end) s.len else lastCharStart(s);
}

/// First non-blank byte offset, or s.len if the line is blank.
pub fn firstNonBlank(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) : (i += 1) {}
    return i;
}

/// First non-blank offset clamped to a valid Normal-mode cursor column.
pub fn firstNonBlankCursor(s: []const u8) usize {
    return @min(firstNonBlank(s), lastCharStart(s));
}

pub fn isUnicodeSpace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

fn isUnicodePunctuation(cp: u21) bool {
    return switch (cp) {
        0x2010...0x2027, 0x2030...0x205E, 0x3001...0x303F, 0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65 => true,
        else => false,
    };
}

/// Word class used by w/b/e: 0 whitespace, 1 word, 2 punctuation.
/// In "big word" mode all non-whitespace counts as class 1.
pub fn charClass(cp: u21, big: bool) u8 {
    if (isUnicodeSpace(cp)) return 0;
    if (big) return 1;
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_') return 1;
        return 2;
    }
    if (isUnicodePunctuation(cp)) return 2;
    return 1;
}

pub fn classAt(s: []const u8, pos: usize, big: bool) ?u8 {
    if (pos >= s.len) return null;
    return charClass(decodeAt(s, pos).cp, big);
}

/// An iterator over wrapped visual segments of a line.  Each call to `next`
/// returns one segment whose display width is at most `width` cells, never
/// splitting a UTF-8 sequence or a double-width character.  Empty lines yield
/// one empty segment.  Tabs that do not fit wrap as a whole when possible.
pub const WrapIter = struct {
    line: []const u8,
    tabstop: usize,
    width: usize,
    pos: usize = 0,
    disp: usize = 0,
    finished: bool = false,

    pub const Segment = struct {
        byte_start: usize,
        byte_end: usize,
        disp_start: usize,
        disp_width: usize,
    };

    pub fn init(line: []const u8, tabstop: usize, width: usize) WrapIter {
        return .{ .line = line, .tabstop = tabstop, .width = @max(1, width) };
    }

    pub fn next(self: *WrapIter) ?Segment {
        if (self.finished) return null;
        if (self.pos >= self.line.len) {
            self.finished = true;
            return .{ .byte_start = self.line.len, .byte_end = self.line.len, .disp_start = self.disp, .disp_width = 0 };
        }
        const start_pos = self.pos;
        const start_disp = self.disp;
        var used: usize = 0;
        while (self.pos < self.line.len) {
            const w = unitWidthAt(self.line, self.pos, self.disp, self.tabstop);
            if (w > 0 and used > 0 and used + w > self.width) break;
            const d = decodeAt(self.line, self.pos);
            self.pos += @max(1, @as(usize, d.len));
            used += w;
            self.disp += w;
            if (used >= self.width) break;
        }
        if (self.pos >= self.line.len) self.finished = true;
        return .{ .byte_start = start_pos, .byte_end = self.pos, .disp_start = start_disp, .disp_width = used };
    }

    pub fn countSegments(line: []const u8, tabstop: usize, width: usize) usize {
        var it = init(line, tabstop, width);
        var n: usize = 0;
        while (it.next() != null) n += 1;
        return n;
    }

    /// Number of visual rows a line occupies; always at least one.
    pub fn segmentCount(line: []const u8, tabstop: usize, width: usize) usize {
        return @max(1, countSegments(line, tabstop, width));
    }
};

test "utf8 decode and encode roundtrip" {
    const cases = [_]u21{ 'A', 0x00E9, 0x4E2D, 0x1F600, 0x10FFFF };
    for (cases) |cp| {
        var buf: [4]u8 = undefined;
        const enc = encodeUtf8(cp, &buf);
        const d = decodeAt(enc, 0);
        try std.testing.expect(d.valid);
        try std.testing.expectEqual(cp, d.cp);
        try std.testing.expectEqual(@as(u8, @intCast(enc.len)), d.len);
    }
}

test "invalid utf8 consumes one byte" {
    const bad = [_]u8{ 0xFF, 0x80, 0xC0, 0xE4, 0xB8 };
    for (bad) |b| {
        const d = decodeAt(&[_]u8{b}, 0);
        try std.testing.expect(!d.valid);
        try std.testing.expectEqual(@as(u8, 1), d.len);
        try std.testing.expectEqual(replacement, d.cp);
    }
    // Truncated three-byte sequence at end of slice.
    const trunc = [_]u8{ 0xE4, 0xB8 };
    const d = decodeAt(&trunc, 0);
    try std.testing.expect(!d.valid);
    try std.testing.expectEqual(@as(u8, 1), d.len);
}

test "prev and next boundaries never split sequences" {
    const s = "aé中😀z";
    try std.testing.expectEqual(@as(usize, 1), nextBoundary(s, 0));
    // a=1, é=2 (1..3), 中=3 (3..6), 😀=4 (6..10), z=1 (10..11)
    const forward: [6]usize = .{ 0, 1, 3, 6, 10, 11 };
    var pos: usize = 0;
    for (forward) |expected| {
        try std.testing.expectEqual(expected, pos);
        pos = nextBoundary(s, pos);
    }
    try std.testing.expectEqual(@as(usize, 11), pos);
    pos = s.len;
    var i: usize = forward.len - 1;
    while (i > 0) {
        i -= 1;
        try std.testing.expectEqual(forward[i], prevBoundary(s, pos));
        pos = prevBoundary(s, pos);
    }
    // Middle of a sequence snaps to the sequence start.
    try std.testing.expectEqual(@as(usize, 3), prevBoundary(s, 5));
    try std.testing.expectEqual(@as(usize, 10), lastCharStart(s));
}

test "invalid continuation bytes step one at a time" {
    const s = [_]u8{ 'a', 0x80, 0x80, 'b' };
    try std.testing.expectEqual(@as(usize, 2), prevBoundary(&s, 3));
    try std.testing.expectEqual(@as(usize, 1), prevBoundary(&s, 2));
    try std.testing.expectEqual(@as(usize, 0), prevBoundary(&s, 1));
}

test "display widths for ascii, wide, combining and emoji" {
    try std.testing.expectEqual(@as(usize, 1), codepointWidth('a'));
    try std.testing.expectEqual(@as(usize, 2), codepointWidth(0x4E2D)); // 中
    try std.testing.expectEqual(@as(usize, 2), codepointWidth(0x3042)); // あ
    try std.testing.expectEqual(@as(usize, 2), codepointWidth(0xAC00)); // 가
    try std.testing.expectEqual(@as(usize, 2), codepointWidth(0x1F600)); // 😀
    try std.testing.expectEqual(@as(usize, 0), codepointWidth(0x0301)); // combining acute
    try std.testing.expectEqual(@as(usize, 0), codepointWidth(0x200D)); // ZWJ
    try std.testing.expectEqual(@as(usize, 0), codepointWidth(0xFE0F)); // VS16

    const s = "a中b"; // 1 + 2 + 1 cells
    try std.testing.expectEqual(@as(usize, 1), displayCol(s, 1, 4));
    try std.testing.expectEqual(@as(usize, 3), displayCol(s, 4, 4));
    try std.testing.expectEqual(@as(usize, 4), displayCol(s, 5, 4));
    try std.testing.expectEqual(@as(usize, 4), lineDisplayWidth(s, 4));
}

test "tabs expand to tabstops" {
    try std.testing.expectEqual(@as(usize, 4), displayCol("\tx", 1, 4));
    try std.testing.expectEqual(@as(usize, 8), displayCol("\t\t", 2, 4));
    try std.testing.expectEqual(@as(usize, 4), displayCol("ab\tc", 3, 4));
    try std.testing.expectEqual(@as(usize, 8), displayCol("abcd\tc", 5, 4));
}

test "byteForDisplayCol snaps inside wide chars and respects allow_end" {
    const s = "a中b"; // cols: a@0 w1, 中@1 w2, b@3 w1
    try std.testing.expectEqual(@as(usize, 0), byteForDisplayCol(s, 0, 4, false));
    try std.testing.expectEqual(@as(usize, 1), byteForDisplayCol(s, 1, 4, false));
    try std.testing.expectEqual(@as(usize, 1), byteForDisplayCol(s, 2, 4, false));
    try std.testing.expectEqual(@as(usize, 4), byteForDisplayCol(s, 3, 4, false));
    try std.testing.expectEqual(@as(usize, 4), byteForDisplayCol(s, 99, 4, false));
    try std.testing.expectEqual(@as(usize, 5), byteForDisplayCol(s, 99, 4, true));
    // Combining mark: target 1 snaps to the combining mark, still col 1.
    const comb = "e\u{0301}x";
    const pos = byteForDisplayCol(comb, 1, 4, false);
    try std.testing.expectEqual(@as(usize, 1), pos);
    try std.testing.expectEqual(@as(usize, 1), displayCol(comb, pos, 4));
}

test "wrap iterator handles wide chars, tabs and empty lines" {
    // Width 3: "ab中c" -> "ab" then "中c" (the wide char would overflow).
    var it = WrapIter.init("ab中c", 4, 3);
    const s1 = it.next().?;
    try std.testing.expectEqual(@as(usize, 0), s1.byte_start);
    try std.testing.expectEqual(@as(usize, 2), s1.byte_end);
    try std.testing.expectEqual(@as(usize, 2), s1.disp_width);
    const s2 = it.next().?;
    try std.testing.expectEqual(@as(usize, 2), s2.byte_start);
    try std.testing.expectEqual(@as(usize, 6), s2.byte_end);
    try std.testing.expectEqual(@as(usize, 3), s2.disp_width);
    try std.testing.expect(it.next() == null);

    var it2 = WrapIter.init("abcdefgh", 4, 4);
    const a = it2.next().?;
    const b = it2.next().?;
    try std.testing.expectEqual(@as(usize, 4), a.disp_width);
    try std.testing.expectEqual(@as(usize, 4), b.disp_start);
    try std.testing.expectEqual(@as(usize, 4), b.disp_width);
    try std.testing.expect(it2.next() == null);

    var it3 = WrapIter.init("", 4, 4);
    const e = it3.next().?;
    try std.testing.expectEqual(@as(usize, 0), e.disp_width);
    try std.testing.expect(it3.next() == null);

    try std.testing.expectEqual(@as(usize, 2), WrapIter.segmentCount("ab中c", 4, 3));
    try std.testing.expectEqual(@as(usize, 1), WrapIter.segmentCount("ab中", 4, 4));
    try std.testing.expectEqual(@as(usize, 1), WrapIter.segmentCount("", 4, 4));
    try std.testing.expectEqual(@as(usize, 2), WrapIter.segmentCount("12345678", 8, 4));
}

test "word classes" {
    try std.testing.expectEqual(@as(u8, 0), charClass(' ', false));
    try std.testing.expectEqual(@as(u8, 1), charClass('a', false));
    try std.testing.expectEqual(@as(u8, 1), charClass('_', false));
    try std.testing.expectEqual(@as(u8, 2), charClass('.', false));
    try std.testing.expectEqual(@as(u8, 1), charClass(0x4E2D, false));
    try std.testing.expectEqual(@as(u8, 2), charClass(0x3002, false)); // 。
    try std.testing.expectEqual(@as(u8, 1), charClass('.', true));
    try std.testing.expectEqual(@as(u8, 0), charClass(0x3000, false));
}
