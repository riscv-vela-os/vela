//! Dashboard renderer: turns a metrics Snapshot + History into a Canvas.
//!
//! Pure with respect to the OS: no syscalls, no global state. The layout and
//! every panel adapt to the rectangle they are given, so the UI works in both
//! two-column (>= 80×24) and stacked compact (>= 64×20) terminals.

const std = @import("std");
const canvas = @import("canvas.zig");
const theme = @import("theme.zig");
const fmt = @import("format.zig");
const graph = @import("graph.zig");
const layout = @import("layout.zig");
const model = @import("model.zig");
const history = @import("history.zig");
const cli = @import("cli.zig");

const Canvas = canvas.Canvas;
const Rect = canvas.Rect;
const Style = canvas.Style;
const Snapshot = model.Snapshot;
const History = history.History;

pub const View = struct {
    snap: *const Snapshot,
    hist: *const History,
    paused: bool = false,
    help_visible: bool = false,
    delay_ms: u32 = cli.default_delay_ms,
    sample_no: u64 = 0,
};

// ---------------------------------------------------------------------------
// Small styling helpers
// ---------------------------------------------------------------------------

fn stPanel(fg: u32) Style {
    return .{ .fg = fg, .bg = theme.panel_bg, .has_bg = true };
}

fn stPanelBold(fg: u32) Style {
    return .{ .fg = fg, .bg = theme.panel_bg, .has_bg = true, .bold = true };
}

fn stRow(fg: u32, bold: bool, bg: u32) Style {
    return .{ .fg = fg, .bg = bg, .has_bg = true, .bold = bold };
}

fn stBg(fg: u32) Style {
    return .{ .fg = fg, .bg = theme.bg, .has_bg = true };
}

fn textW(text: []const u8) i32 {
    return canvas.textWidth(text);
}

/// Draw `text` at `cx.*` only if it fits completely before `limit`.
fn drawFit(cv: *Canvas, cx: *i32, y: i32, limit: i32, text: []const u8, style: Style) bool {
    const w = textW(text);
    if (cx.* + w > limit) return false;
    _ = cv.drawText(cx.*, y, w, text, style);
    cx.* += w;
    return true;
}

/// Inner content rectangle of a bordered panel: 1 col padding + 1 row border.
fn innerRect(r: Rect) Rect {
    return .{ .x = r.x + 2, .y = r.y + 1, .w = r.w - 4, .h = r.h - 2 };
}

fn fillBg(cv: *Canvas, r: Rect, bg: u32) void {
    cv.fill(r, " ", .{ .bg = bg, .has_bg = true });
}

// ---------------------------------------------------------------------------
// Panel frame
// ---------------------------------------------------------------------------

fn drawPanelBg(cv: *Canvas, r: Rect, title: []const u8, accent_color: u32, badge: []const u8, bg: u32) void {
    if (r.w < 4 or r.h < 2) return;
    fillBg(cv, r, bg);
    const bs = Style{ .fg = theme.border, .bg = bg, .has_bg = true };
    cv.putGlyph(r.x, r.y, "╭", bs);
    cv.putGlyph(r.right() - 1, r.y, "╮", bs);
    cv.putGlyph(r.x, r.bottom() - 1, "╰", bs);
    cv.putGlyph(r.right() - 1, r.bottom() - 1, "╯", bs);
    var x = r.x + 1;
    while (x < r.right() - 1) : (x += 1) {
        cv.putGlyph(x, r.y, "─", bs);
        cv.putGlyph(x, r.bottom() - 1, "─", bs);
    }
    var y = r.y + 1;
    while (y < r.bottom() - 1) : (y += 1) {
        cv.putGlyph(r.x, y, "│", bs);
        cv.putGlyph(r.right() - 1, y, "│", bs);
    }

    const blank = Style{ .bg = bg, .has_bg = true };
    var title_end: i32 = r.x + 1;
    if (title.len > 0) {
        const tw = textW(title);
        // "╭─ title ─..." pattern: blank at x+2, title at x+3.
        if (r.x + 3 + tw + 1 <= r.right() - 2) {
            cv.putGlyph(r.x + 2, r.y, " ", blank);
            _ = cv.drawText(r.x + 3, r.y, tw, title, Style{ .fg = accent_color, .bold = true, .bg = bg, .has_bg = true });
            cv.putGlyph(r.x + 3 + tw, r.y, " ", blank);
            title_end = r.x + 3 + tw;
        }
    }
    if (badge.len > 0) {
        const bw = textW(badge);
        const bx = r.right() - 2 - bw;
        // Leave at least one dash between the title and the badge.
        if (bx - 1 > title_end + 1) {
            cv.putGlyph(bx - 1, r.y, " ", blank);
            _ = cv.drawText(bx, r.y, bw, badge, Style{ .fg = theme.text_dim, .bg = bg, .has_bg = true });
            cv.putGlyph(bx + bw, r.y, " ", blank);
        }
    }
}

fn drawPanel(cv: *Canvas, r: Rect, title: []const u8, accent_color: u32, badge: []const u8) void {
    drawPanelBg(cv, r, title, accent_color, badge, theme.panel_bg);
}

// ---------------------------------------------------------------------------
// Graphs and bars
// ---------------------------------------------------------------------------

/// Row mask (bit 0 = top of the cell) for the four pixel rows starting at
/// `rows_top`, given that the bottom `dots` pixels of a `pixel_h` column are lit.
fn localRowMask(dots: usize, rows_top: usize, pixel_h: usize) u4 {
    if (dots == 0) return 0;
    const start = pixel_h - dots;
    var mask: u4 = 0;
    var k: usize = 0;
    while (k < 4) : (k += 1) {
        const p = rows_top + k;
        if (p >= start and p < pixel_h) mask |= @as(u4, 1) << @intCast(k);
    }
    return mask;
}

const max_graph_pixel_cols = 1024;

// Scratch buffers kept in globals instead of on the call stack: Vela user
// stacks are only 3 pages, and [1024]usize + [HISTORY_LEN]f32 would overflow.
var braille_samples: [history.HISTORY_LEN]f32 = undefined;
var braille_dots: [max_graph_pixel_cols]usize = undefined;

/// Paint a braille history graph for the values in `ring_ptr`, newest sample
/// at the right edge. Rows are colored with a vertical gradient.
fn drawBraille(
    cv: *Canvas,
    r: Rect,
    ring_ptr: *const history.Ring,
    max_value: f32,
    mode: theme.GraphGradient,
) void {
    if (r.isEmpty()) return;
    fillBg(cv, r, theme.graph_bg);

    const w: usize = @intCast(@min(r.w, 512));
    const h: usize = @intCast(r.h);
    const pixel_w = w * 2;
    const pixel_h = h * 4;

    const samples = ring_ptr.copyOldest(&braille_samples);

    // Dots filled in each pixel column; the newest sample is the rightmost.
    var pc: usize = 0;
    while (pc < pixel_w) : (pc += 1) {
        const from_right = pixel_w - 1 - pc;
        if (from_right < samples.len) {
            const value = samples[samples.len - 1 - from_right];
            braille_dots[pc] = graph.dotsFor(value, max_value, pixel_h);
        } else {
            braille_dots[pc] = 0;
        }
    }

    var cell_col: usize = 0;
    while (cell_col < w) : (cell_col += 1) {
        var cell_row: usize = 0;
        while (cell_row < h) : (cell_row += 1) {
            const rows_top = cell_row * 4;
            const left = localRowMask(braille_dots[cell_col * 2], rows_top, pixel_h);
            const right = localRowMask(braille_dots[cell_col * 2 + 1], rows_top, pixel_h);
            const cp = graph.brailleCellFromRows(left, right);
            if (cp == 0x2800) continue; // leave the graph background untouched
            const t: f32 = (@as(f32, @floatFromInt(h - cell_row)) - 0.5) / @as(f32, @floatFromInt(h));
            var gbuf: [4]u8 = undefined;
            const glyph = graph.brailleSlice(cp, &gbuf);
            cv.putGlyph(
                r.x + @as(i32, @intCast(cell_col)),
                r.y + @as(i32, @intCast(cell_row)),
                glyph,
                .{ .fg = theme.graphColor(mode, t), .bg = theme.graph_bg, .has_bg = true },
            );
        }
    }
}

const partial_blocks = [_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };

/// Horizontal usage bar with 1/8-cell resolution on the leading edge.
fn drawBar(cv: *Canvas, x: i32, y: i32, w: i32, frac_in: f32, fill_color: u32, bg: u32, track_color: u32) void {
    if (w <= 0) return;
    const frac: f32 = fmt.clamp01(frac_in);
    const eighths: i32 = @intFromFloat(@round(@as(f64, frac) * @as(f64, @floatFromInt(w)) * 8.0));
    const full = @divFloor(eighths, 8);
    const rem = @mod(eighths, 8);
    const fill_style = Style{ .fg = fill_color, .bg = bg, .has_bg = true };
    const track_style = Style{ .fg = track_color, .bg = bg, .has_bg = true };
    var i: i32 = 0;
    while (i < w) : (i += 1) {
        if (i < full) {
            cv.putGlyph(x + i, y, "█", fill_style);
        } else if (i == full and rem > 0) {
            cv.putGlyph(x + i, y, partial_blocks[@intCast(rem)], fill_style);
        } else {
            cv.putGlyph(x + i, y, "░", track_style);
        }
    }
}

// ---------------------------------------------------------------------------
// Header
// ---------------------------------------------------------------------------

fn drawHeader(cv: *Canvas, r: Rect, view: View) void {
    const snap = view.snap;
    var badge_buf: [32]u8 = undefined;
    var badge: []const u8 = "v" ++ cli.version;
    if (snap.date.slice().len > 0 and snap.clock.slice().len > 0) {
        badge = std.fmt.bufPrint(&badge_buf, "{s} {s}", .{ snap.date.slice(), snap.clock.slice() }) catch badge;
    }
    drawPanel(cv, r, "◈ vela-top", theme.accent, badge);

    const y = r.y + 1;
    const bg = theme.panel_bg;
    var rx = r.right() - 2; // right content edge, exclusive

    // Right cluster, drawn right-to-left: interval, pills.
    var ibuf: [16]u8 = undefined;
    const istr = fmt.fmtInterval(&ibuf, view.delay_ms);
    const iw = textW(istr);
    rx -= iw;
    _ = cv.drawText(rx, y, iw, istr, stRow(theme.accent, true, bg));
    rx -= 1;
    const lbl_w = textW("interval");
    rx -= lbl_w;
    _ = cv.drawText(rx, y, lbl_w, "interval", stPanel(theme.text_dim));

    if (view.help_visible) {
        const label = " HELP ";
        const pw = textW(label);
        rx -= 2 + pw;
        _ = cv.drawText(rx, y, pw, label, .{ .fg = 0x081018, .bg = theme.accent, .has_bg = true, .bold = true });
    }
    if (view.paused) {
        const label = " PAUSED ";
        const pw = textW(label);
        rx -= 2 + pw;
        _ = cv.drawText(rx, y, pw, label, .{ .fg = 0x081018, .bg = theme.warn, .has_bg = true, .bold = true });
    }

    // Left cluster: hostname, uptime, load average, tasks, sample number.
    const limit = rx - 2;
    var cx = r.x + 2;
    _ = drawFit(cv, &cx, y, limit, "◆ ", stPanel(theme.accent));
    const host_raw = if (snap.hostname.slice().len > 0) snap.hostname.slice() else "unknown";
    // Truncate an over-long hostname rather than dropping it entirely.
    var host_buf: [80]u8 = undefined;
    const host_room = limit - cx;
    if (host_room >= 1) {
        const host = fmt.truncateRight(&host_buf, host_raw, @intCast(host_room));
        _ = drawFit(cv, &cx, y, limit, host, stPanelBold(theme.text));
    }

    var dbuf: [24]u8 = undefined;
    const up = fmt.fmtDuration(&dbuf, snap.uptime_s);
    var lbuf: [48]u8 = undefined;
    const load = std.fmt.bufPrint(&lbuf, "{d:.2} {d:.2} {d:.2}", .{ snap.load.one, snap.load.five, snap.load.fifteen }) catch "";
    var tbuf: [24]u8 = undefined;
    const tasks = if (snap.load.total > 0)
        std.fmt.bufPrint(&tbuf, "{d}/{d}", .{ snap.load.running, snap.load.total }) catch ""
    else
        "";
    var sbuf: [24]u8 = undefined;
    const sample = if (view.sample_no > 0) (std.fmt.bufPrint(&sbuf, "{d}", .{view.sample_no}) catch "") else "";

    const left_items = [_]struct { label: []const u8, value: []const u8 }{
        .{ .label = "up ", .value = up },
        .{ .label = "load ", .value = load },
        .{ .label = "tasks ", .value = tasks },
        .{ .label = "sample ", .value = sample },
    };
    for (left_items) |item| {
        if (item.value.len == 0) continue;
        const seg_w = 2 + textW(item.label) + textW(item.value);
        if (cx + seg_w > limit) break;
        _ = drawFit(cv, &cx, y, limit, "  ", stPanel(theme.text_dim));
        _ = drawFit(cv, &cx, y, limit, item.label, stPanel(theme.text_faint));
        _ = drawFit(cv, &cx, y, limit, item.value, stPanel(theme.text));
    }
}

// ---------------------------------------------------------------------------
// CPU panel
// ---------------------------------------------------------------------------

fn drawCpu(cv: *Canvas, r: Rect, view: View) void {
    const snap = view.snap;
    const cores = snap.cpu_cores.items;
    var badge_buf: [24]u8 = undefined;
    const badge = if (cores.len == 1)
        "1 core"
    else
        std.fmt.bufPrint(&badge_buf, "{d} cores", .{cores.len}) catch "";
    drawPanel(cv, r, "cpu", theme.cpu, badge);
    const inner = innerRect(r);
    if (inner.h <= 0 or inner.w <= 0) return;

    const grid = layout.coreGrid(inner.w, cores.len);
    const n_cores: i32 = @intCast(@min(cores.len, 1024));
    const need_core_rows: i32 = if (n_cores == 0) 1 else @divFloor(n_cores + grid.cols_per_row - 1, grid.cols_per_row);

    var graph_h: i32 = 0;
    var core_rows_show: i32 = 0;
    var show_stats = false;

    if (inner.h >= 3) {
        show_stats = true;
        const rem = inner.h - 1; // minus stats line
        if (rem >= 2) {
            core_rows_show = @min(need_core_rows, rem - 1);
            graph_h = rem - core_rows_show;
        } else {
            core_rows_show = @min(need_core_rows, rem);
        }
    } else {
        core_rows_show = inner.h;
        graph_h = 0;
    }

    var y = inner.y;
    if (graph_h > 0) {
        drawBraille(cv, .{ .x = inner.x, .y = y, .w = inner.w, .h = graph_h }, &view.hist.cpu, 100.0, .usage);
        y += graph_h;
    }
    if (show_stats) {
        drawCpuStats(cv, inner.x, y, inner.w, snap.cpu_total);
        y += 1;
    }
    if (core_rows_show > 0) {
        drawCoreGrid(cv, inner.x, y, inner.w, core_rows_show, cores);
    }
}

fn drawCpuStats(cv: *Canvas, x: i32, y: i32, w: i32, usage: model.CpuUsage) void {
    const limit = x + w;
    var cx = x;
    var pbuf: [12]u8 = undefined;
    const total_s = fmt.fmtPct(&pbuf, usage.total, 1);
    const total_style = Style{
        .fg = if (usage.total > 0.05) theme.usageColor(usage.total / 100.0) else theme.text_dim,
        .bg = theme.panel_bg,
        .has_bg = true,
        .bold = true,
    };
    if (cx + 6 + textW(total_s) <= limit) {
        _ = drawFit(cv, &cx, y, limit, "total ", stPanel(theme.text_dim));
        _ = drawFit(cv, &cx, y, limit, total_s, total_style);
    } else {
        _ = drawFit(cv, &cx, y, limit, total_s, total_style);
    }

    const items = [_]struct { label: []const u8, value: f32 }{
        .{ .label = "usr", .value = usage.user },
        .{ .label = "sys", .value = usage.system },
        .{ .label = "iow", .value = usage.iowait },
        .{ .label = "irq", .value = usage.irq },
        .{ .label = "sft", .value = usage.softirq },
        .{ .label = "stl", .value = usage.steal },
        .{ .label = "nic", .value = usage.nice },
    };
    for (items) |item| {
        var vbuf: [12]u8 = undefined;
        const vs = fmt.fmtPct(&vbuf, item.value, 1);
        const seg_w = 2 + 3 + 1 + textW(vs);
        if (cx + seg_w > limit) break;
        _ = drawFit(cv, &cx, y, limit, "  ", stPanel(theme.text_dim));
        _ = drawFit(cv, &cx, y, limit, item.label, stPanel(theme.text_faint));
        _ = drawFit(cv, &cx, y, limit, " ", stPanel(theme.text_dim));
        _ = drawFit(cv, &cx, y, limit, vs, stPanel(theme.text));
    }
}

fn drawCoreGrid(cv: *Canvas, x: i32, y: i32, w: i32, rows_avail: i32, cores: []const model.CpuCore) void {
    if (rows_avail <= 0) return;
    if (cores.len == 0) {
        _ = cv.drawText(x, y, w, "no per-core data", stPanel(theme.text_faint));
        return;
    }
    const grid = layout.coreGrid(w, cores.len);
    const capacity: usize = @intCast(grid.cols_per_row * rows_avail);
    const per_row: usize = @intCast(grid.cols_per_row);

    var max_id: u32 = 0;
    for (cores) |c| max_id = @max(max_id, c.id);
    var digits: usize = 1;
    var t = max_id;
    while (t >= 10) : (t /= 10) digits += 1;
    const digit_count: i32 = @intCast(digits);
    const prefix: []const u8 = if (grid.gauge_w >= 3 + digit_count + 10) "cpu" else "c";
    const label_w: i32 = @as(i32, @intCast(prefix.len)) + digit_count;
    // label | space | bar | space | 4-char percent ("100%", " 42%")
    const bar_w: i32 = @max(1, grid.gauge_w - label_w - 2 - 4);
    const show_count: usize = if (cores.len > capacity) (if (capacity > 1) capacity - 1 else 0) else cores.len;

    var idx: usize = 0;
    while (idx < show_count) : (idx += 1) {
        const col: i32 = @intCast(idx % per_row);
        const row: i32 = @intCast(idx / per_row);
        if (row >= rows_avail) break;
        const gx = x + col * (grid.gauge_w + grid.gap);
        const gy = y + row;
        const core = cores[idx];

        var lbuf: [16]u8 = undefined;
        const lstr = std.fmt.bufPrint(&lbuf, "{s}{d}", .{ prefix, core.id }) catch "";
        _ = cv.drawText(gx, gy, label_w, lstr, stPanel(theme.text_dim));
        var pad: i32 = textW(lstr);
        while (pad < label_w) : (pad += 1) cv.putGlyph(gx + pad, gy, " ", stPanel(theme.panel_bg));

        const frac: f32 = fmt.clamp01(core.usage.total / 100.0);
        const active = core.usage.total > 0.05;
        const color = if (active) theme.usageColor(frac) else theme.track;
        const bar_x = gx + label_w + 1;
        drawBar(cv, bar_x, gy, bar_w, frac, color, theme.panel_bg, theme.track);

        var pbuf: [16]u8 = undefined;
        var pbuf2: [16]u8 = undefined;
        const pct_u: u32 = @intFromFloat(@round(@as(f64, frac) * 100.0));
        const ps = fmt.fmtPct(&pbuf, @floatFromInt(pct_u), 0);
        const padded = fmt.padLeft(&pbuf2, ps, 4);
        const pstyle: Style = if (active)
            Style{ .fg = color, .bg = theme.panel_bg, .has_bg = true }
        else
            stPanel(theme.text_faint);
        _ = cv.drawText(bar_x + bar_w + 1, gy, 4, padded, pstyle);
    }

    if (cores.len > capacity) {
        const remaining = cores.len - show_count;
        var mbuf: [32]u8 = undefined;
        if (capacity > 1) {
            const slot = capacity - 1;
            const col: i32 = @intCast(slot % per_row);
            const row: i32 = @intCast(slot / per_row);
            if (row < rows_avail) {
                const gx = x + col * (grid.gauge_w + grid.gap);
                const text = std.fmt.bufPrint(&mbuf, "+{d} more", .{remaining}) catch "";
                _ = cv.drawText(gx, y + row, grid.gauge_w, text, stPanel(theme.text_faint));
            }
        } else {
            const text = std.fmt.bufPrint(&mbuf, "+{d} more cores", .{remaining}) catch "";
            _ = cv.drawText(x, y, w, text, stPanel(theme.text_faint));
        }
    }
}

// ---------------------------------------------------------------------------
// Memory panel
// ---------------------------------------------------------------------------

fn drawMem(cv: *Canvas, r: Rect, view: View) void {
    drawPanel(cv, r, "memory", theme.mem, "");
    const inner = innerRect(r);
    if (inner.h <= 0 or inner.w <= 0) return;
    const mem = view.snap.mem;

    var graph_h: i32 = 0;
    var show_stats = false;
    if (inner.h >= 5) {
        show_stats = true;
        graph_h = inner.h - 3;
    } else if (inner.h == 4) {
        graph_h = 2;
    } else if (inner.h == 3) {
        show_stats = true;
    }

    var y = inner.y;
    if (graph_h > 0) {
        drawBraille(cv, .{ .x = inner.x, .y = y, .w = inner.w, .h = graph_h }, &view.hist.mem, 100.0, .usage);
        y += graph_h;
    }
    if (inner.h >= 1) {
        drawUsageRow(cv, inner.x, y, inner.w, "RAM", theme.mem, mem.usedKb(), mem.total_kb, mem.usedPct());
        y += 1;
    }
    if (inner.h >= 2) {
        drawUsageRow(cv, inner.x, y, inner.w, "SWP", theme.accent, mem.swapUsedKb(), mem.swap_total_kb, mem.swapPct());
        y += 1;
    }
    if (show_stats) {
        drawMemStats(cv, inner.x, y, inner.w, mem);
    }
}

fn drawUsageRow(cv: *Canvas, x: i32, y: i32, w: i32, label: []const u8, accent_color: u32, used_kb: u64, total_kb: u64, pct: f32) void {
    const limit = x + w;
    const bg = theme.panel_bg;
    var cx = x;
    _ = drawFit(cv, &cx, y, limit, label, stPanelBold(accent_color));
    if (total_kb == 0) {
        // No swap device configured: still show the empty track for symmetry.
        const bar_x = cx + 1;
        const bar_w = limit - bar_x;
        if (bar_w > 0) {
            drawBar(cv, bar_x, y, bar_w, 0, theme.track, bg, theme.track);
            _ = cv.drawTextRight(limit, bar_x, y, " not configured ", stPanel(theme.text_faint));
        }
        return;
    }

    var ubuf: [16]u8 = undefined;
    var tbuf: [16]u8 = undefined;
    var ibuf: [40]u8 = undefined;
    const used_f: f64 = @floatFromInt(model.kbToBytes(used_kb));
    const total_f: f64 = @floatFromInt(model.kbToBytes(total_kb));
    const us = fmt.fmtBytesCompact(&ubuf, used_f);
    const ts = fmt.fmtBytesCompact(&tbuf, total_f);
    const combined = std.fmt.bufPrint(&ibuf, "{s}/{s}", .{ us, ts }) catch "";

    var pbuf: [12]u8 = undefined;
    var pbuf2: [16]u8 = undefined;
    const pct_s = fmt.fmtPct(&pbuf, pct, 0);
    const pct_padded = fmt.padLeft(&pbuf2, pct_s, 4);

    const frac: f32 = fmt.clamp01(pct / 100.0);
    const color = theme.usageColor(frac);

    const bar_x = cx + 1;
    const info_w = textW(combined) + 1 + 4;
    var bar_w = limit - bar_x - 1 - info_w;
    var show_pct = true;
    if (bar_w < 3) {
        // Very narrow: drop the percentage before shrinking the bar further.
        show_pct = false;
        bar_w = limit - bar_x - 1 - textW(combined);
    }
    if (bar_w >= 1) {
        drawBar(cv, bar_x, y, bar_w, frac, color, bg, theme.track);
        var ix = bar_x + bar_w + 1;
        _ = drawFit(cv, &ix, y, limit, combined, stPanel(theme.text));
        if (show_pct) {
            _ = drawFit(cv, &ix, y, limit, " ", stPanel(theme.text_dim));
            _ = drawFit(cv, &ix, y, limit, pct_padded, stRow(color, true, bg));
        }
    } else {
        _ = drawFit(cv, &cx, y, limit, " ", stPanel(theme.text_dim));
        _ = drawFit(cv, &cx, y, limit, combined, stPanel(theme.text));
    }
}

fn drawMemStats(cv: *Canvas, x: i32, y: i32, w: i32, mem: model.MemInfo) void {
    const limit = x + w;
    var cx = x;
    const Item = struct { label: []const u8, bytes: u64 };
    const items = [_]Item{
        .{ .label = "used", .bytes = model.kbToBytes(mem.usedKb()) },
        .{ .label = "cache", .bytes = model.kbToBytes(mem.cacheKb()) },
        .{ .label = "avail", .bytes = model.kbToBytes(mem.available()) },
        .{ .label = "free", .bytes = model.kbToBytes(mem.free_kb) },
    };
    for (items) |item| {
        var vbuf: [16]u8 = undefined;
        const vs = fmt.fmtBytesCompact(&vbuf, @floatFromInt(item.bytes));
        const seg_w = 2 + textW(item.label) + 1 + textW(vs);
        if (cx + seg_w > limit) break;
        _ = drawFit(cv, &cx, y, limit, "  ", stPanel(theme.text_dim));
        _ = drawFit(cv, &cx, y, limit, item.label, stPanel(theme.text_faint));
        _ = drawFit(cv, &cx, y, limit, " ", stPanel(theme.text_dim));
        _ = drawFit(cv, &cx, y, limit, vs, stPanel(theme.text));
    }
}

// ---------------------------------------------------------------------------
// Network panel
// ---------------------------------------------------------------------------

fn drawNet(cv: *Canvas, r: Rect, view: View) void {
    const snap = view.snap;
    var badge_buf: [32]u8 = undefined;
    // Badge names the busiest interface (the list is already sorted by rate);
    // extra interfaces are summarized in the panel body when there is room.
    const badge: []const u8 = if (snap.nets.items.len == 0)
        "offline"
    else if (snap.nets.items.len == 1)
        snap.nets.items[0].name.slice()
    else
        std.fmt.bufPrint(&badge_buf, "{s} +{d}", .{ snap.nets.items[0].name.slice(), snap.nets.items.len - 1 }) catch "";
    drawPanel(cv, r, "network", theme.net, badge);
    const inner = innerRect(r);
    if (inner.h <= 0 or inner.w <= 0) return;

    if (snap.nets.items.len == 0) {
        _ = cv.drawText(inner.x, inner.y, inner.w, "no network interfaces", stPanel(theme.text_faint));
        return;
    }

    var rx: f64 = 0;
    var tx: f64 = 0;
    var rx_total: u64 = 0;
    var tx_total: u64 = 0;
    for (snap.nets.items) |n| {
        rx += n.rx_bps;
        tx += n.tx_bps;
        rx_total +|= n.rx_total;
        tx_total +|= n.tx_total;
    }
    const rx_scale = fmt.niceScale(view.hist.rxPeak());
    const tx_scale = fmt.niceScale(view.hist.txPeak());

    if (inner.h == 1) {
        const limit = inner.x + inner.w;
        var cx = inner.x;
        var b1: [28]u8 = undefined;
        var b2: [28]u8 = undefined;
        _ = drawFit(cv, &cx, inner.y, limit, "RX ", stPanelBold(theme.net));
        _ = drawFit(cv, &cx, inner.y, limit, fmt.fmtRate(&b1, rx), stPanelBold(theme.text));
        _ = drawFit(cv, &cx, inner.y, limit, "  TX ", stPanelBold(theme.net_tx));
        _ = drawFit(cv, &cx, inner.y, limit, fmt.fmtRate(&b2, tx), stPanelBold(theme.text));
        return;
    }

    var graph_h: i32 = 0;
    var iface_rows: i32 = 0;
    if (inner.h >= 4) {
        graph_h = std.math.clamp(@divFloor(inner.h - 2, 2), 1, 4);
        iface_rows = @min(@as(i32, @intCast(snap.nets.items.len)), inner.h - 2 - 2 * graph_h);
    } else if (inner.h == 3) {
        iface_rows = 1;
    }

    var y = inner.y;
    drawNetHeader(cv, inner.x, y, inner.w, "RX", rx, rx_total, rx_scale, theme.net);
    y += 1;
    if (graph_h > 0) {
        drawBraille(cv, .{ .x = inner.x, .y = y, .w = inner.w, .h = graph_h }, &view.hist.net_rx, @floatCast(rx_scale), .sky);
        y += graph_h;
    }
    drawNetHeader(cv, inner.x, y, inner.w, "TX", tx, tx_total, tx_scale, theme.net_tx);
    y += 1;
    if (graph_h > 0) {
        drawBraille(cv, .{ .x = inner.x, .y = y, .w = inner.w, .h = graph_h }, &view.hist.net_tx, @floatCast(tx_scale), .pink);
        y += graph_h;
    }

    var shown: i32 = 0;
    for (snap.nets.items) |n| {
        if (shown >= iface_rows) break;
        drawIfaceRow(cv, inner.x, y, inner.w, n);
        y += 1;
        shown += 1;
    }
}

fn drawNetHeader(cv: *Canvas, x: i32, y: i32, w: i32, label: []const u8, rate: f64, total: u64, scale: f64, label_color: u32) void {
    const limit = x + w;
    var cx = x;
    _ = drawFit(cv, &cx, y, limit, label, stPanelBold(label_color));
    _ = drawFit(cv, &cx, y, limit, " ", stPanel(theme.text_dim));
    var rbuf: [28]u8 = undefined;
    _ = drawFit(cv, &cx, y, limit, fmt.fmtRate(&rbuf, rate), stPanelBold(theme.text));

    // Right-aligned graph ceiling ("max 2.00 MiB/s").
    var sbuf: [28]u8 = undefined;
    var mbuf: [48]u8 = undefined;
    const scale_s = fmt.fmtRate(&sbuf, scale);
    const max_s = std.fmt.bufPrint(&mbuf, "max {s}", .{scale_s}) catch "";
    const mw = textW(max_s);
    var right_start = limit;
    if (cx + 2 + mw <= limit) {
        right_start = limit - mw;
        _ = cv.drawText(right_start, y, mw, max_s, stPanel(theme.text_faint));
    }

    // Cumulative total fits between the rate and the ceiling when space allows.
    var tbuf: [28]u8 = undefined;
    var tbuf2: [48]u8 = undefined;
    const total_s = fmt.fmtBytesCompact(&tbuf, @floatFromInt(total));
    const total_lbl = std.fmt.bufPrint(&tbuf2, "total {s}", .{total_s}) catch "";
    const tw = textW(total_lbl);
    if (cx + 2 + tw <= right_start) {
        _ = cv.drawText(cx + 2, y, tw, total_lbl, stPanel(theme.text_faint));
    }
}

fn drawIfaceRow(cv: *Canvas, x: i32, y: i32, w: i32, n: model.NetInfo) void {
    const limit = x + w;
    var cx = x;
    var nb: [40]u8 = undefined;
    const name = fmt.truncateRight(&nb, n.name.slice(), 12);
    if (!drawFit(cv, &cx, y, limit, name, stPanelBold(theme.net))) return;
    var r1: [28]u8 = undefined;
    var r2: [28]u8 = undefined;
    const rx_s = fmt.fmtRate(&r1, n.rx_bps);
    const tx_s = fmt.fmtRate(&r2, n.tx_bps);
    if (cx + 2 + 4 + textW(rx_s) + 2 + 4 + textW(tx_s) > limit) {
        // Compact fallback: rates only, no "rx"/"tx" labels (colors distinguish).
        if (!drawFit(cv, &cx, y, limit, "  ", stPanel(theme.text_dim))) return;
        if (!drawFit(cv, &cx, y, limit, rx_s, stPanel(theme.net))) return;
        _ = drawFit(cv, &cx, y, limit, "  ", stPanel(theme.text_dim));
        _ = drawFit(cv, &cx, y, limit, tx_s, stPanel(theme.net_tx));
        return;
    }
    _ = drawFit(cv, &cx, y, limit, "  rx ", stPanel(theme.text_dim));
    _ = drawFit(cv, &cx, y, limit, rx_s, stPanel(theme.text));
    _ = drawFit(cv, &cx, y, limit, "  tx ", stPanel(theme.text_dim));
    _ = drawFit(cv, &cx, y, limit, tx_s, stPanel(theme.text));
}

// ---------------------------------------------------------------------------
// Storage panel (filesystems + block device throughput)
// ---------------------------------------------------------------------------

fn drawStorage(cv: *Canvas, r: Rect, view: View) void {
    const snap = view.snap;
    var badge_buf: [32]u8 = undefined;
    const badge = std.fmt.bufPrint(&badge_buf, "{d} mount{s}", .{ snap.filesystems.items.len, if (snap.filesystems.items.len == 1) "" else "s" }) catch "";
    drawPanel(cv, r, "storage", theme.storage, badge);
    const inner = innerRect(r);
    if (inner.h <= 0 or inner.w <= 0) return;

    const fs_items = snap.filesystems.items;
    const disks = snap.disks.items;
    if (fs_items.len == 0 and disks.len == 0) {
        _ = cv.drawText(inner.x, inner.y, inner.w, "no filesystems or disks detected", stPanel(theme.text_faint));
        return;
    }

    const avail: usize = @intCast(inner.h);
    var fs_show: usize = 0;
    var disk_show: usize = 0;
    if (fs_items.len == 0) {
        disk_show = @min(disks.len, avail);
    } else if (disks.len == 0) {
        fs_show = @min(fs_items.len, avail);
    } else {
        const reserve: usize = @min(disks.len, if (avail >= 7) @as(usize, 3) else if (avail >= 4) @as(usize, 2) else @as(usize, 1));
        const fs_cap = if (avail > reserve) avail - reserve else 1;
        fs_show = @min(fs_items.len, fs_cap);
        const leftover = if (avail > fs_show) avail - fs_show else 0;
        disk_show = @min(disks.len, leftover);
    }

    var y = inner.y;
    var i: usize = 0;
    while (i < fs_show) : (i += 1) {
        drawFsRow(cv, inner.x, y, inner.w, &fs_items[i]);
        y += 1;
    }
    i = 0;
    while (i < disk_show) : (i += 1) {
        drawDiskRow(cv, inner.x, y, inner.w, &disks[i]);
        y += 1;
    }
}

fn drawFsRow(cv: *Canvas, x: i32, y: i32, w: i32, fs: *const model.FsInfo) void {
    const bg = theme.panel_bg;
    const pct = fs.usedPct();
    const frac: f32 = fmt.clamp01(pct / 100.0);

    var ubuf: [16]u8 = undefined;
    var tbuf: [16]u8 = undefined;
    var ibuf: [40]u8 = undefined;
    const us = fmt.fmtBytesCompact(&ubuf, @floatFromInt(fs.used_bytes));
    const ts = fmt.fmtBytesCompact(&tbuf, @floatFromInt(fs.total_bytes));
    const combined = std.fmt.bufPrint(&ibuf, "{s}/{s}", .{ us, ts }) catch "";

    var pbuf: [12]u8 = undefined;
    var pbuf2: [16]u8 = undefined;
    const pct_s = fmt.fmtPct(&pbuf, pct, 0);
    const pct_padded = fmt.padLeft(&pbuf2, pct_s, 4);

    const info_w = textW(combined) + 1 + 4;
    // Filesystem type is shown when the panel is wide enough for a usable bar.
    var show_type = w >= 40;
    var mount_w = std.math.clamp(@divFloor(w * 26, 100), 6, 18);
    const type_w: i32 = 7;
    var bar_w = w - mount_w - 1 - (if (show_type) type_w + 1 else 0) - 1 - info_w;
    if (bar_w < 4 and show_type) {
        show_type = false;
        bar_w = w - mount_w - 1 - 1 - info_w;
    }
    if (bar_w < 3 and w >= info_w + 8) {
        // Shrink the mount column to keep a small bar.
        mount_w = w - info_w - 2 - 4;
        bar_w = w - mount_w - 1 - 1 - info_w;
    }
    if (bar_w < 1) {
        // Degenerate width: just mount + usage numbers.
        var mbuf: [64]u8 = undefined;
        const avail_m = @max(1, w - info_w - 1);
        const ms = fmt.truncateLeft(&mbuf, fs.mount.slice(), @intCast(avail_m));
        _ = cv.drawText(x, y, avail_m, ms, stPanel(theme.text));
        const ix = x + w - info_w;
        _ = cv.drawText(ix, y, textW(combined), combined, stPanel(theme.text_dim));
        return;
    }

    var cx = x;
    var mbuf: [64]u8 = undefined;
    const ms = fmt.truncateLeft(&mbuf, fs.mount.slice(), @intCast(mount_w));
    _ = cv.drawText(cx, y, mount_w, ms, stPanel(theme.text));
    // Pad the mount column so bars line up.
    var pad: i32 = textW(ms);
    while (pad < mount_w) : (pad += 1) cv.putGlyph(cx + pad, y, " ", stPanel(bg));
    cx += mount_w + 1;

    const color = theme.usageColor(frac);
    if (show_type) {
        var fbuf: [24]u8 = undefined;
        const fts = fmt.truncateRight(&fbuf, fs.fs_type.slice(), @intCast(type_w));
        _ = cv.drawText(cx, y, type_w, fts, stPanel(theme.text_faint));
        cx += type_w + 1;
    }
    drawBar(cv, cx, y, bar_w, frac, color, bg, theme.track);
    cx += bar_w + 1;
    _ = cv.drawText(cx, y, 4, pct_padded, stRow(color, true, bg));
    cx += 4 + 1;
    _ = cv.drawText(cx, y, textW(combined), combined, stPanel(theme.text_dim));
}

fn drawDiskRow(cv: *Canvas, x: i32, y: i32, w: i32, disk: *const model.DiskInfo) void {
    const bg = theme.panel_bg;
    const limit = x + w;
    const name_w: i32 = std.math.clamp(@divFloor(w, 6), 4, 8);

    var nbuf: [40]u8 = undefined;
    const name = fmt.truncateRight(&nbuf, disk.name.slice(), @intCast(name_w));
    _ = cv.drawText(x, y, name_w, name, stPanelBold(theme.storage));
    var cx = x + name_w;

    var r1: [24]u8 = undefined;
    var r2: [24]u8 = undefined;
    const rs = fmt.fmtRateCompact(&r1, disk.read_bps);
    const ws = fmt.fmtRateCompact(&r2, disk.write_bps);

    // Essential: "R <rate>".
    if (!drawFit(cv, &cx, y, limit, "  R ", stPanel(theme.text_faint))) return;
    if (!drawFit(cv, &cx, y, limit, rs, stPanel(theme.text))) return;
    // Optional: "W <rate>".
    if (cx + 4 + 2 + textW(ws) <= limit) {
        _ = drawFit(cv, &cx, y, limit, "  W ", stPanel(theme.text_faint));
        _ = drawFit(cv, &cx, y, limit, ws, stPanel(theme.text));
    }

    // Utilization: right-aligned percent, with a small bar in any leftover gap.
    var pbuf: [12]u8 = undefined;
    var pbuf2: [16]u8 = undefined;
    const ps = fmt.fmtPct(&pbuf, disk.util_pct, 0);
    const padded = fmt.padLeft(&pbuf2, ps, 4);
    const ux = limit - 4;
    if (ux >= cx + 2) {
        const frac: f32 = fmt.clamp01(disk.util_pct / 100.0);
        const color = if (disk.util_pct > 0.05) theme.usageColor(frac) else theme.text_faint;
        const bar_x = cx + 2;
        const gap = ux - bar_x;
        if (gap >= 5) {
            drawBar(cv, bar_x, y, gap - 1, frac, if (disk.util_pct > 0.05) theme.usageColor(frac) else theme.track, bg, theme.track);
        }
        _ = cv.drawText(ux, y, 4, padded, stRow(color, true, bg));
    }
}

// ---------------------------------------------------------------------------
// Process table
// ---------------------------------------------------------------------------

const ProcCols = struct {
    pid_x: i32 = 0,
    prog_x: i32 = 0,
    prog_w: i32 = 0,
    state_x: i32 = 0,
    cpu_x: i32 = 0,
    memp_x: i32 = 0,
    mem_x: i32 = 0,
    thr_x: i32 = 0,
    show_memp: bool = false,
    show_mem: bool = false,
    show_thr: bool = false,
};

fn computeProcCols(x: i32, w: i32) ProcCols {
    const w_pid: i32 = 7;
    const w_state: i32 = 1;
    const w_cpu: i32 = 6;
    const w_memp: i32 = 6;
    const w_mem: i32 = 7;
    const w_thr: i32 = 4;
    const gap: i32 = 2;

    var show_memp = true;
    var show_mem = true;
    var show_thr = true;
    while (true) {
        var fixed: i32 = w_pid + w_state + w_cpu;
        var cols: i32 = 4; // PID, PROGRAM, S, CPU%
        if (show_memp) {
            fixed += w_memp;
            cols += 1;
        }
        if (show_mem) {
            fixed += w_mem;
            cols += 1;
        }
        if (show_thr) {
            fixed += w_thr;
            cols += 1;
        }
        const prog_w = w - fixed - (cols - 1) * gap;
        if (prog_w >= 12 or (!show_thr and !show_mem and !show_memp)) {
            var out: ProcCols = .{
                .prog_w = @max(prog_w, 6),
                .show_memp = show_memp,
                .show_mem = show_mem,
                .show_thr = show_thr,
            };
            var cx = x;
            out.pid_x = cx;
            cx += w_pid + gap;
            out.prog_x = cx;
            cx += out.prog_w + gap;
            out.state_x = cx;
            cx += w_state + gap;
            out.cpu_x = cx;
            cx += w_cpu;
            if (show_memp) {
                cx += gap;
                out.memp_x = cx;
                cx += w_memp;
            }
            if (show_mem) {
                cx += gap;
                out.mem_x = cx;
                cx += w_mem;
            }
            if (show_thr) {
                cx += gap;
                out.thr_x = cx;
            }
            return out;
        }
        if (show_thr) {
            show_thr = false;
        } else if (show_mem) {
            show_mem = false;
        } else {
            show_memp = false;
        }
    }
}

fn stateColor(state: u8) struct { color: u32, bold: bool } {
    return switch (state) {
        'R' => .{ .color = theme.ok, .bold = true },
        'D' => .{ .color = theme.danger, .bold = true },
        'Z' => .{ .color = theme.mem, .bold = true },
        'T', 't' => .{ .color = theme.warn, .bold = false },
        'I' => .{ .color = theme.text_faint, .bold = false },
        else => .{ .color = theme.text_dim, .bold = false },
    };
}

fn drawProcHeader(cv: *Canvas, cols: ProcCols, y: i32) void {
    const bg = theme.panel_bg;
    const h = stRow(theme.text_dim, true, bg);
    _ = cv.drawTextRight(cols.pid_x + 7, cols.pid_x, y, "PID", h);
    _ = cv.drawText(cols.prog_x, y, cols.prog_w, "PROGRAM", h);
    _ = cv.drawText(cols.state_x, y, 1, "S", h);
    _ = cv.drawTextRight(cols.cpu_x + 6, cols.cpu_x, y, "CPU%", h);
    if (cols.show_memp) _ = cv.drawTextRight(cols.memp_x + 6, cols.memp_x, y, "MEM%", h);
    if (cols.show_mem) _ = cv.drawTextRight(cols.mem_x + 7, cols.mem_x, y, "MEM", h);
    if (cols.show_thr) _ = cv.drawTextRight(cols.thr_x + 4, cols.thr_x, y, "THR", h);
}

fn drawProc(cv: *Canvas, r: Rect, view: View) void {
    const snap = view.snap;
    var badge_buf: [64]u8 = undefined;
    const badge = std.fmt.bufPrint(&badge_buf, "{d} procs · {d} running · sort cpu", .{ snap.procs.items.len, snap.proc_running }) catch "";
    drawPanel(cv, r, "processes", theme.proc, badge);
    const inner = innerRect(r);
    if (inner.h <= 0 or inner.w <= 0) return;

    const cols = computeProcCols(inner.x, inner.w);
    var y = inner.y;
    drawProcHeader(cv, cols, y);
    y += 1;
    const rows: i32 = inner.h - 1;
    if (rows <= 0) return;

    if (snap.procs.items.len == 0) {
        _ = cv.drawText(inner.x, y, inner.w, "no processes visible (restricted /proc?)", stPanel(theme.text_faint));
        return;
    }

    const total_mem_bytes: u64 = model.kbToBytes(snap.mem.total_kb);
    const count: usize = @min(snap.procs.items.len, @as(usize, @intCast(rows)));
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const p = snap.procs.items[i];
        const row_bg = if (i % 2 == 1) theme.panel_alt else theme.panel_bg;
        fillBg(cv, .{ .x = inner.x, .y = y, .w = inner.w, .h = 1 }, row_bg);

        var pidbuf: [16]u8 = undefined;
        const pid_s = std.fmt.bufPrint(&pidbuf, "{d}", .{p.pid}) catch "";
        _ = cv.drawTextRight(cols.pid_x + 7, cols.pid_x, y, pid_s, stRow(theme.text_faint, false, row_bg));

        var nbuf: [80]u8 = undefined;
        const name = fmt.truncateRight(&nbuf, p.name.slice(), @intCast(cols.prog_w));
        // If the name is cut, truncateRight inserts '…' (4 bytes total for keep+ellipsis)
        // and drawText handles the UTF-8; pad remaining cells with row bg.
        _ = cv.drawText(cols.prog_x, y, cols.prog_w, name, stRow(theme.text, false, row_bg));
        var pad: i32 = textW(name);
        while (pad < cols.prog_w) : (pad += 1) cv.putGlyph(cols.prog_x + pad, y, " ", stRow(theme.text, false, row_bg));

        const sc = stateColor(p.state);
        const st_ch = if (p.state >= 0x21 and p.state < 0x7f) p.state else '?';
        const ch_buf = [1]u8{st_ch};
        _ = cv.drawText(cols.state_x, y, 1, ch_buf[0..], stRow(sc.color, sc.bold, row_bg));

        var cbuf: [24]u8 = undefined;
        var cbuf2: [24]u8 = undefined;
        // One decimal fits up to "999.9%"; huge multi-core values drop the
        // decimal so "1234%" still fits the 6-cell column.
        const cpu_s = if (p.cpu_pct >= 999.95) fmt.fmtPct(&cbuf, p.cpu_pct, 0) else fmt.fmtPct(&cbuf, p.cpu_pct, 1);
        const cpu_p = fmt.padLeft(&cbuf2, cpu_s, 6);
        const cpu_color: u32 = if (p.cpu_pct >= 1.0) theme.usageColor(fmt.clamp01(p.cpu_pct / 100.0)) else theme.text_dim;
        _ = cv.drawText(cols.cpu_x, y, 6, cpu_p, stRow(cpu_color, p.cpu_pct >= 50.0, row_bg));

        if (cols.show_memp) {
            const mem_pct: f32 = if (total_mem_bytes > 0)
                @floatCast(@min(@as(f64, @floatFromInt(p.rss_bytes)) * 100.0 / @as(f64, @floatFromInt(total_mem_bytes)), 100.0))
            else
                0;
            var mbuf: [24]u8 = undefined;
            var mbuf2: [24]u8 = undefined;
            const ms = fmt.fmtPct(&mbuf, mem_pct, 1);
            const mp = fmt.padLeft(&mbuf2, ms, 6);
            _ = cv.drawText(cols.memp_x, y, 6, mp, stRow(theme.text_dim, false, row_bg));
        }
        if (cols.show_mem) {
            var rbuf: [24]u8 = undefined;
            var rbuf2: [24]u8 = undefined;
            const rs = fmt.fmtBytesCompact(&rbuf, @floatFromInt(p.rss_bytes));
            const rp = fmt.padLeft(&rbuf2, rs, 7);
            _ = cv.drawText(cols.mem_x, y, 7, rp, stRow(theme.text, false, row_bg));
        }
        if (cols.show_thr) {
            var tbuf: [24]u8 = undefined;
            var tbuf2: [24]u8 = undefined;
            const ts = std.fmt.bufPrint(&tbuf, "{d}", .{p.threads}) catch "";
            const tp = fmt.padLeft(&tbuf2, ts, 4);
            _ = cv.drawText(cols.thr_x, y, 4, tp, stRow(theme.text_dim, false, row_bg));
        }
        y += 1;
    }
}

// ---------------------------------------------------------------------------
// Footer, help overlay, too-small notice
// ---------------------------------------------------------------------------

fn drawFooter(cv: *Canvas, r: Rect, view: View) void {
    fillBg(cv, r, theme.bg);
    const y = r.y;
    const limit = r.right();
    var cx = r.x;
    var dbuf: [16]u8 = undefined;
    const dstr = fmt.fmtInterval(&dbuf, view.delay_ms);

    _ = drawFit(cv, &cx, y, limit, " vela-top ", stRow(theme.accent, true, theme.bg));
    _ = drawFit(cv, &cx, y, limit, "v" ++ cli.version, stBg(theme.text_faint));

    if (r.w >= 96) {
        var sbuf: [40]u8 = undefined;
        const dims = std.fmt.bufPrint(&sbuf, "{d}×{d}", .{ cv.cols, cv.rows }) catch "";
        _ = drawFit(cv, &cx, y, limit, "  ·  ", stBg(theme.text_faint));
        _ = drawFit(cv, &cx, y, limit, dims, stBg(theme.text_dim));
        _ = drawFit(cv, &cx, y, limit, "  ·  ", stBg(theme.text_faint));
        _ = drawFit(cv, &cx, y, limit, dstr, stRow(theme.accent, true, theme.bg));
        _ = drawFit(cv, &cx, y, limit, "  ·  ", stBg(theme.text_faint));
        _ = drawFit(cv, &cx, y, limit, "q quit  p pause  r reset  +/- interval  h help", stBg(theme.text_dim));
    } else {
        _ = drawFit(cv, &cx, y, limit, "  ·  ", stBg(theme.text_faint));
        _ = drawFit(cv, &cx, y, limit, dstr, stRow(theme.accent, true, theme.bg));
        _ = drawFit(cv, &cx, y, limit, "  ·  ", stBg(theme.text_faint));
        _ = drawFit(cv, &cx, y, limit, "q quit  p pause  r reset  h help", stBg(theme.text_dim));
    }

    if (view.paused) {
        const label = " PAUSED ";
        const pw = textW(label);
        if (limit - pw > cx + 1) {
            _ = cv.drawText(limit - pw, y, pw, label, .{ .fg = 0x081018, .bg = theme.warn, .has_bg = true, .bold = true });
        }
    }
}

fn drawHelp(cv: *Canvas, cols: i32, rows: i32) void {
    const w = @min(cols - 4, 64);
    const h = @min(rows - 4, 16);
    if (w < 28 or h < 6) return;
    const r = Rect{ .x = @divFloor(cols - w, 2), .y = @divFloor(rows - h, 2), .w = w, .h = h };
    drawPanelBg(cv, r, "help", theme.accent, "h / ? to close", theme.overlay_bg);
    const inner = innerRect(r);
    const bg = theme.overlay_bg;
    const text_s = Style{ .fg = theme.text, .bg = bg, .has_bg = true };
    const bold_s = Style{ .fg = theme.text, .bg = bg, .has_bg = true, .bold = true };
    const accent_s = Style{ .fg = theme.accent, .bg = bg, .has_bg = true, .bold = true };
    const dim_s = Style{ .fg = theme.text_dim, .bg = bg, .has_bg = true };

    var row = inner.y;
    const bottom = inner.bottom();

    var hbuf: [96]u8 = undefined;
    const heading = std.fmt.bufPrint(&hbuf, "vela-top v{s} — terminal system monitor", .{cli.version}) catch "";
    _ = cv.drawText(inner.x, row, inner.w, heading, bold_s);
    row += 1;
    if (row < bottom) row += 1; // spacer

    const keys = [_]struct { key: []const u8, desc: []const u8 }{
        .{ .key = " q  Q  Esc  Ctrl-C", .desc = "quit" },
        .{ .key = " p  Space", .desc = "pause / resume sampling" },
        .{ .key = " r", .desc = "reset history graphs" },
        .{ .key = " +  =  -  _", .desc = "refresh interval (100 ms – 10 s)" },
        .{ .key = " h  ?", .desc = "toggle this help overlay" },
        .{ .key = " Ctrl-L", .desc = "force full redraw" },
    };
    for (keys) |k| {
        if (row >= bottom) break;
        _ = cv.drawText(inner.x, row, 21, k.key, accent_s);
        if (inner.w > 21) _ = cv.drawText(inner.x + 21, row, inner.w - 21, k.desc, text_s);
        row += 1;
    }
    if (row < bottom) row += 1;

    const notes = [_][]const u8{
        "Read-only Vela OS metrics via meminfo/procinfo/fsinfo.",
        "CPU% from process tick deltas (no per-core counters); MEM=size.",
        "State: R runnable/running S sleeping Z zombie ? other",
        "Graphs keep the last 240 samples. Press h to close.",
    };
    for (notes) |note| {
        if (row >= bottom) break;
        _ = cv.drawText(inner.x, row, inner.w, note, dim_s);
        row += 1;
    }
}

fn drawTooSmall(cv: *Canvas, cols: i32, rows: i32) void {
    const msg = "terminal too small — resize or press q to quit";
    if (cols < 28 or rows < 6) {
        // Not even room for a box: one clipped, centered line.
        const y = @divFloor(rows, 2);
        const w = textW(msg);
        const x = @max(0, @divFloor(cols - w, 2));
        _ = cv.drawText(x, y, @max(cols - x, 0), msg, Style{ .fg = theme.text_dim, .bg = theme.bg, .has_bg = true });
        return;
    }
    const w = @min(cols - 2, 46);
    const h = @min(rows - 2, 7);
    const r = Rect{ .x = @divFloor(cols - w, 2), .y = @divFloor(rows - h, 2), .w = w, .h = h };
    drawPanel(cv, r, "vela-top", theme.accent, "");
    const inner = innerRect(r);
    var buf: [64]u8 = undefined;
    const l2 = std.fmt.bufPrint(&buf, "need {d}×{d}, have {d}×{d}", .{ layout.MIN_COLS, layout.MIN_ROWS, cols, rows }) catch "";
    const lines = [_][]const u8{ "terminal too small", l2, "resize the window or press q to quit" };
    const shown: usize = @intCast(@max(0, @min(3, inner.h)));
    var row = inner.y + @divFloor(inner.h - @as(i32, @intCast(shown)), 2);
    for (lines[0..shown]) |ln| {
        const tw = textW(ln);
        const tx = @max(inner.x, inner.x + @divFloor(inner.w - tw, 2));
        const is_title = std.mem.eql(u8, ln, "terminal too small");
        _ = cv.drawText(tx, row, @max(inner.x + inner.w - tx, 0), ln, Style{
            .fg = if (is_title) theme.text else theme.text_dim,
            .bg = theme.panel_bg,
            .has_bg = true,
            .bold = is_title,
        });
        row += 1;
    }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

/// Draw a complete frame into `cv` (which is cleared first).
pub fn draw(cv: *Canvas, view: View) void {
    const cols: i32 = @intCast(cv.cols);
    const rows: i32 = @intCast(cv.rows);
    cv.clear(theme.bg);
    if (layout.isTooSmall(cols, rows)) {
        drawTooSmall(cv, cols, rows);
        return;
    }
    const lay = layout.compute(cols, rows, view.snap.cpu_cores.items.len);
    drawHeader(cv, lay.header, view);
    drawCpu(cv, lay.cpu, view);
    drawMem(cv, lay.mem, view);
    if (lay.netVisible()) drawNet(cv, lay.net, view);
    if (lay.fsVisible()) drawStorage(cv, lay.fs, view);
    drawProc(cv, lay.proc, view);
    drawFooter(cv, lay.footer, view);
    if (view.help_visible) drawHelp(cv, cols, rows);
}

// ---------------------------------------------------------------------------
// Tests: render synthetic snapshots without touching the host
// ---------------------------------------------------------------------------

const TestFixture = struct {
    snap: Snapshot = .{},
    hist: History = .{},

    fn deinit(self: *TestFixture) void {
        self.snap.deinit(std.testing.allocator);
    }
};

fn makeFixture() !TestFixture {
    var fx: TestFixture = .{};
    errdefer fx.deinit();
    const a = std.testing.allocator;

    fx.snap.hostname.set("vela-test");
    fx.snap.date.set("2026-12-26");
    fx.snap.clock.set("20:41:02");
    fx.snap.uptime_s = 8 * 86400 + 3 * 3600 + 58 * 60;
    fx.snap.load = .{ .one = 1.15, .five = 0.65, .fifteen = 0.37, .running = 2, .total = 838 };
    fx.snap.cpu_total = .{ .total = 23.4, .user = 12.1, .system = 4.2, .iowait = 0.3, .irq = 0.1, .softirq = 0.2, .steal = 0.0, .nice = 0.1, .idle = 76.6, .valid = true };
    for (0..10) |i| {
        const pct: f32 = @floatFromInt((i * 37 + 11) % 100);
        try fx.snap.cpu_cores.append(a, .{ .id = @intCast(i), .usage = .{ .total = pct, .valid = true } });
    }
    fx.snap.mem = .{
        .total_kb = 8_195_968,
        .free_kb = 764_336,
        .available_kb = 1_295_080,
        .buffers_kb = 104,
        .cached_kb = 660_540,
        .sreclaimable_kb = 123_456,
        .shmem_kb = 20_000,
        .swap_total_kb = 2_097_152,
        .swap_free_kb = 1_048_576,
    };
    try fx.snap.filesystems.append(a, .{
        .mount = model.FixedStr(160).init("/"),
        .fs_type = model.FixedStr(24).init("btrfs"),
        .total_bytes = 235_000_000_000,
        .free_bytes = 95_000_000_000,
        .used_bytes = 140_000_000_000,
    });
    try fx.snap.disks.append(a, .{ .name = model.FixedStr(32).init("vdb"), .read_bps = 1_200_000, .write_bps = 512_000, .util_pct = 12 });
    try fx.snap.nets.append(a, .{ .name = model.FixedStr(32).init("eth0"), .rx_bps = 12_700, .tx_bps = 3_200, .rx_total = 6_329_070_872, .tx_total = 16_962_492_765 });
    const names = [_]struct { pid: i32, name: []const u8, state: u8, rss: u64, cpu: f32, thr: u32 }{
        .{ .pid = 1, .name = "init", .state = 'S', .rss = 12 * 1024 * 1024, .cpu = 0.1, .thr = 1 },
        .{ .pid = 4242, .name = "vela-top", .state = 'R', .rss = 4 * 1024 * 1024, .cpu = 37.5, .thr = 3 },
        .{ .pid = 99999, .name = "a-very-long-process-name-that-needs-truncation-and-more", .state = 'D', .rss = 512 * 1024 * 1024, .cpu = 120.0, .thr = 12 },
    };
    for (names) |n| {
        try fx.snap.procs.append(a, .{
            .pid = n.pid,
            .name = model.FixedStr(64).init(n.name),
            .state = n.state,
            .rss_bytes = n.rss,
            .cpu_pct = n.cpu,
            .threads = n.thr,
        });
    }
    fx.snap.proc_running = 1;
    // Fill some history.
    for (0..40) |i| {
        fx.snap.cpu_total.total = @floatFromInt((i * 7) % 90 + 5);
        fx.snap.mem.available_kb = 2_000_000 - i * 20_000;
        fx.snap.nets.items[0].rx_bps = @floatFromInt(1000 + i * 900);
        fx.snap.nets.items[0].tx_bps = @floatFromInt(500 + i * 300);
        fx.hist.push(&fx.snap);
    }
    fx.snap.cpu_total.total = 23.4;
    fx.snap.mem.available_kb = 1_295_080;
    fx.snap.nets.items[0].rx_bps = 12_700;
    fx.snap.nets.items[0].tx_bps = 3_200;
    return fx;
}

fn renderPlain(cv: *Canvas, out: *std.ArrayList(u8)) ![]const u8 {
    try cv.render(out, std.testing.allocator, false, false);
    return out.items;
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n--- frame ---\n{s}\n--- missing: {s} ---\n", .{ haystack, needle });
        return error.TestExpectedContent;
    }
}

test "dashboard renders a full frame at 100x32" {
    var fx = try makeFixture();
    defer fx.deinit();
    var cv = try Canvas.init(std.testing.allocator, 100, 32);
    defer cv.deinit(std.testing.allocator);
    draw(&cv, .{ .snap = &fx.snap, .hist = &fx.hist, .sample_no = 41, .delay_ms = 1000, .paused = false });

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const frame = try renderPlain(&cv, &out);

    // Every row is exactly 100 cells (spaces trimmed, add back for width check).
    var lines = std.mem.splitScalar(u8, frame, '\n');
    var n_lines: usize = 0;
    while (lines.next()) |ln| : (n_lines += 1) {
        if (n_lines >= 32) break;
        try std.testing.expect(textW(ln) <= 100);
    }
    try std.testing.expectEqual(@as(usize, 32), n_lines); // one '\n' per row

    // Structure and key content.
    try expectContains(frame, "vela-top");
    try expectContains(frame, "vela-test");
    try expectContains(frame, "up 8d 03:58");
    try expectContains(frame, "load 1.15 0.65 0.37");
    try expectContains(frame, "2026-12-26 20:41:02");
    try expectContains(frame, "cpu");
    try expectContains(frame, "23.4%");
    try expectContains(frame, "usr 12.1%");
    try expectContains(frame, "cpu0");
    try expectContains(frame, "cpu9");
    try expectContains(frame, "memory");
    try expectContains(frame, "RAM");
    try expectContains(frame, "SWP");
    try expectContains(frame, "network");
    try expectContains(frame, "RX");
    try expectContains(frame, "eth0");
    try expectContains(frame, "storage");
    try expectContains(frame, "btrfs");
    try expectContains(frame, "vdb");
    try expectContains(frame, "processes");
    try expectContains(frame, "PROGRAM");
    try expectContains(frame, "vela-top");
    try expectContains(frame, "4242");
    try expectContains(frame, "37.5%");
    try expectContains(frame, "THR");
    try expectContains(frame, "q quit");
    // Rounded border glyphs are present.
    try std.testing.expect(std.mem.indexOf(u8, frame, "╭") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "─") != null);
    // Braille graph cells (U+2800..U+28FF) are present.
    var has_braille = false;
    var it = std.unicode.Utf8View.initUnchecked(frame).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x2800 and cp <= 0x28FF) {
            has_braille = true;
            break;
        }
    }
    try std.testing.expect(has_braille);
    // Long process name is truncated, never wrapped.
    try expectContains(frame, "a-very-long-process");
    // Every row in the colored frame is exactly 100 cells wide (we wrote all cells).
    var colored: std.ArrayList(u8) = .empty;
    defer colored.deinit(std.testing.allocator);
    try cv.render(&colored, std.testing.allocator, true, false);
    try std.testing.expect(std.mem.indexOf(u8, colored.items, "\x1b[38;2;") != null or std.mem.indexOf(u8, colored.items, ";38;2;") != null);
    // Control characters from fixture text never leak through (no raw ESC inside text).
    try std.testing.expect(std.mem.indexOf(u8, frame, "\x1b") == null);
}

test "long and hostile process names stay within the columns" {
    var fx = try makeFixture();
    defer fx.deinit();
    const a = std.testing.allocator;
    fx.snap.procs.clearRetainingCapacity();
    try fx.snap.procs.append(a, .{
        .pid = 777,
        .name = model.FixedStr(64).init("evil\x1b[2Jname\x07with\x7fcontrols"),
        .state = 0x1b, // hostile state byte
        .rss_bytes = 1024,
        .cpu_pct = 0.0,
        .threads = 1,
    });
    var cv = try Canvas.init(a, 100, 32);
    defer cv.deinit(a);
    draw(&cv, .{ .snap = &fx.snap, .hist = &fx.hist });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try cv.render(&out, a, true, false);
    // The only ESC sequences are our own SGR sequences ("\x1b[0" or "\x1b[0;"),
    // never the injected clear-screen sequence.
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[2J") == null);
    // Raw cells contain printable replacements.
    var found_state = false;
    for (fx.snap.procs.items) |p| {
        if (p.state == 0x1b) found_state = true;
    }
    try std.testing.expect(found_state);
    // Render as plain text: state cell must be '?' (not ESC).
    try cv.render(&out, a, false, false);
    try expectContains(out.items, "evil?[2Jname?with?controls");
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b") == null);
}

test "stacked layout and tiny sizes do not crash" {
    var fx = try makeFixture();
    defer fx.deinit();
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);

    var cv72 = try Canvas.init(a, 72, 24);
    defer cv72.deinit(a);
    draw(&cv72, .{ .snap = &fx.snap, .hist = &fx.hist, .sample_no = 4 });
    const f72 = try renderPlain(&cv72, &out);
    try expectContains(f72, "cpu");
    try expectContains(f72, "memory");
    try expectContains(f72, "network");
    try expectContains(f72, "processes");
    // Storage is hidden in stacked mode.
    try std.testing.expect(std.mem.indexOf(u8, f72, "btrfs") == null);

    var cv64 = try Canvas.init(a, 64, 20);
    defer cv64.deinit(a);
    draw(&cv64, .{ .snap = &fx.snap, .hist = &fx.hist });
    const frame64 = try renderPlain(&cv64, &out);
    try expectContains(frame64, "processes");
    try expectContains(frame64, "cpu");

    // Below the minimum: friendly notice.
    var cvsmall = try Canvas.init(a, 40, 10);
    defer cvsmall.deinit(a);
    draw(&cvsmall, .{ .snap = &fx.snap, .hist = &fx.hist });
    const fs = try renderPlain(&cvsmall, &out);
    try expectContains(fs, "terminal too small");
    try expectContains(fs, "need 64×20, have 40×10");

    // Absurdly tiny canvas (1x1) must still render something.
    var cv1 = try Canvas.init(a, 1, 1);
    defer cv1.deinit(a);
    draw(&cv1, .{ .snap = &fx.snap, .hist = &fx.hist });
    _ = try renderPlain(&cv1, &out);
}

test "help overlay and paused badge" {
    var fx = try makeFixture();
    defer fx.deinit();
    const a = std.testing.allocator;
    var cv = try Canvas.init(a, 100, 32);
    defer cv.deinit(a);
    draw(&cv, .{ .snap = &fx.snap, .hist = &fx.hist, .help_visible = true, .paused = true, .sample_no = 3 });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const frame = try renderPlain(&cv, &out);
    try expectContains(frame, "toggle this help overlay");
    try expectContains(frame, "PAUSED");
    try expectContains(frame, "Read-only metrics from /proc");
}

test "empty snapshot renders placeholders" {
    var snap: Snapshot = .{};
    defer snap.deinit(std.testing.allocator);
    var hist: History = .{};
    var cv = try Canvas.init(std.testing.allocator, 80, 24);
    defer cv.deinit(std.testing.allocator);
    draw(&cv, .{ .snap = &snap, .hist = &hist });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const frame = try renderPlain(&cv, &out);
    try expectContains(frame, "no per-core data");
    try expectContains(frame, "no network interfaces");
    try expectContains(frame, "no filesystems or disks detected");
    try expectContains(frame, "no processes visible");
    try expectContains(frame, "not configured");
    try expectContains(frame, "unknown");
}

test "long hostname and huge CPU percentages stay inside the frame" {
    var fx = try makeFixture();
    defer fx.deinit();
    const a = std.testing.allocator;
    fx.snap.hostname.set("a-really-really-long-hostname-that-cannot-possibly-fit-in-the-header");
    fx.snap.procs.clearRetainingCapacity();
    try fx.snap.procs.append(a, .{
        .pid = 31337,
        .name = model.FixedStr(64).init("busy-worker"),
        .state = 'R',
        .rss_bytes = 64 * 1024 * 1024,
        .cpu_pct = 1234.5,
        .threads = 48,
    });
    // Narrowest supported terminal: header must truncate the hostname, and
    // the process table must drop optional columns instead of overflowing.
    var cv = try Canvas.init(a, 64, 20);
    defer cv.deinit(a);
    draw(&cv, .{ .snap = &fx.snap, .hist = &fx.hist, .sample_no = 9 });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const frame = try renderPlain(&cv, &out);
    var it = std.mem.splitScalar(u8, frame, '\n');
    var rows_seen: usize = 0;
    while (it.next()) |ln| {
        if (ln.len == 0) continue;
        rows_seen += 1;
        try std.testing.expect(textW(ln) <= 64);
    }
    try std.testing.expectEqual(@as(usize, 20), rows_seen);
    try expectContains(frame, "a-really-really");
    try std.testing.expect(std.mem.indexOf(u8, frame, "…") != null);
    // 1234.5% drops the decimal and is shown as "1235%" without an ellipsis.
    try expectContains(frame, "1235%");
    try expectContains(frame, "busy-worker");
    // THR / MEM% / MEM columns are dropped at 60 content columns? At 64 cols the
    // process panel is 60 wide, which still fits all optional columns.
    try expectContains(frame, "THR");
}

test "many cores collapse into a +N more indicator" {
    var fx = try makeFixture();
    defer fx.deinit();
    const a = std.testing.allocator;
    fx.snap.cpu_cores.clearRetainingCapacity();
    for (0..64) |i| {
        try fx.snap.cpu_cores.append(a, .{ .id = @intCast(i), .usage = .{ .total = @floatFromInt(i % 100), .valid = true } });
    }
    var cv = try Canvas.init(a, 100, 32);
    defer cv.deinit(a);
    draw(&cv, .{ .snap = &fx.snap, .hist = &fx.hist });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const frame = try renderPlain(&cv, &out);
    try expectContains(frame, "64 cores");
    // Some cores are summarized rather than overflowing the panel.
    try std.testing.expect(std.mem.indexOf(u8, frame, "more") != null);
}
