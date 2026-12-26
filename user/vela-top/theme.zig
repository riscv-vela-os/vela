//! Color palette and gradients for the 24-bit truecolor renderer.
//!
//! All colors are packed 0xRRGGBB values. When colors are disabled the canvas
//! ignores these values and emits plain box-drawing text instead.

const std = @import("std");

pub const Rgb = u32;

// Surfaces
pub const bg: Rgb = 0x070B13;
pub const panel_bg: Rgb = 0x0E1624;
pub const panel_alt: Rgb = 0x0B1220;
pub const graph_bg: Rgb = 0x09101C;
pub const overlay_bg: Rgb = 0x0C1526;
pub const track: Rgb = 0x1E2B40;
pub const border: Rgb = 0x26344C;
pub const border_hi: Rgb = 0x3D5273;

// Text
pub const text: Rgb = 0xE6EDF7;
pub const text_dim: Rgb = 0x8DA0BA;
pub const text_faint: Rgb = 0x5A6B84;

// Accents (one per panel)
pub const accent: Rgb = 0x60A5FA;
pub const cpu: Rgb = 0xFBBF24;
pub const mem: Rgb = 0xC084FC;
pub const net: Rgb = 0x38BDF8;
pub const net_tx: Rgb = 0xF472B6;
pub const storage: Rgb = 0x34D399;
pub const proc: Rgb = 0xF472B6;

// Semantic
pub const ok: Rgb = 0x22C55E;
pub const warn: Rgb = 0xFACC15;
pub const danger: Rgb = 0xEF4444;

pub const GraphGradient = enum { usage, sky, pink };

fn hexPart(c: Rgb, shift: u5) f32 {
    const v: f32 = @floatFromInt((c >> shift) & 0xFF);
    return v / 255.0;
}

/// Linear RGB interpolation. `t` is clamped to [0, 1]; non-finite -> `a`.
pub fn lerp(a: Rgb, b: Rgb, t_in: f32) Rgb {
    const t: f32 = if (std.math.isNan(t_in)) 0.0 else std.math.clamp(t_in, 0.0, 1.0);
    var out: Rgb = 0;
    inline for (.{ 16, 8, 0 }) |shift| {
        const ca = hexPart(a, shift);
        const cb = hexPart(b, shift);
        const mix = ca + (cb - ca) * t;
        const byte: u32 = @intFromFloat(@round(std.math.clamp(mix, 0.0, 1.0) * 255.0));
        out |= (byte & 0xFF) << shift;
    }
    return out;
}

const UsageStop = struct { at: f32, color: Rgb };

// Green -> lime -> yellow -> orange -> red. The perceived "alarm" grows
// non-linearly so normal idle machines stay green and only real pressure
// reaches yellow/red.
const usage_stops = [_]UsageStop{
    .{ .at = 0.00, .color = 0x22C55E },
    .{ .at = 0.40, .color = 0x84CC16 },
    .{ .at = 0.58, .color = 0xFACC15 },
    .{ .at = 0.74, .color = 0xFB923C },
    .{ .at = 0.90, .color = 0xF87171 },
    .{ .at = 1.00, .color = 0xEF4444 },
};

/// Map a 0..1 utilization value onto the green -> red usage ramp.
pub fn usageColor(t_in: f32) Rgb {
    const t: f32 = if (std.math.isNan(t_in)) 0.0 else std.math.clamp(t_in, 0.0, 1.0);
    var prev = usage_stops[0];
    if (t <= prev.at) return prev.color;
    for (usage_stops[1..]) |stop| {
        if (t <= stop.at) {
            const span = stop.at - prev.at;
            const local = if (span > 0) (t - prev.at) / span else 1.0;
            return lerp(prev.color, stop.color, local);
        }
        prev = stop;
    }
    return usage_stops[usage_stops.len - 1].color;
}

/// Vertical gradient for a braille graph row: `t` is 0 at the bottom, 1 at top.
pub fn graphColor(mode: GraphGradient, t_in: f32) Rgb {
    const t: f32 = if (std.math.isNan(t_in)) 0.0 else std.math.clamp(t_in, 0.0, 1.0);
    return switch (mode) {
        .usage => usageColor(t),
        .sky => lerp(0x0C4A6E, 0x7DD3FC, t),
        .pink => lerp(0x831843, 0xF9A8D4, t),
    };
}

test "usageColor spans green to red and clamps" {
    try std.testing.expectEqual(ok, usageColor(0.0));
    try std.testing.expectEqual(@as(Rgb, 0xEF4444), usageColor(1.0));
    try std.testing.expectEqual(ok, usageColor(-5.0));
    try std.testing.expectEqual(@as(Rgb, 0xEF4444), usageColor(9.0));
    // At 58% the ramp is exactly yellow.
    try std.testing.expectEqual(@as(Rgb, 0xFACC15), usageColor(0.58));
    // The green channel falls monotonically through the warm end (yellow ->
    // orange -> red), confirming a smooth one-way ramp.
    var last_g: u32 = 255;
    var i: usize = 58;
    while (i <= 100) : (i += 2) {
        const c = usageColor(@as(f32, @floatFromInt(i)) / 100.0);
        const g = (c >> 8) & 0xFF;
        try std.testing.expect(g <= last_g);
        last_g = g;
    }
}

test "lerp endpoints" {
    try std.testing.expectEqual(@as(Rgb, 0x102030), lerp(0x102030, 0xA0B0C0, 0.0));
    try std.testing.expectEqual(@as(Rgb, 0xA0B0C0), lerp(0x102030, 0xA0B0C0, 1.0));
    try std.testing.expectEqual(@as(Rgb, 0x586878), lerp(0x102030, 0xA0B0C0, 0.5));
}
