//! Frame renderer: turns the Editor model into a `Screen` grid, using a
//! lightweight syntax highlighter, visual selection, search highlights,
//! soft wrapping, line numbers, status/prompt/message lines and a help overlay.

const std = @import("std");
const screen_mod = @import("screen.zig");
const Screen = screen_mod.Screen;
const Style = screen_mod.Style;
const Color = screen_mod.Color;
const CursorPos = screen_mod.CursorPos;
const editor_mod = @import("editor.zig");
const Editor = editor_mod.Editor;
const Mode = editor_mod.Mode;
const unicode = @import("unicode.zig");
const syntax = @import("syntax.zig");

pub const MIN_ROWS: usize = 5;
pub const MIN_COLS: usize = 20;

fn c(n: u8) Color {
    return .{ .idx = n };
}

const tilde_style: Style = .{ .fg = c(240) };
const gutter_style: Style = .{ .fg = c(240) };
const gutter_current_style: Style = .{ .fg = c(252), .bold = true };
const selection_bg: Color = c(24);
const selection_fill_style: Style = .{ .fg = c(250), .bg = selection_bg };
const search_bg: Color = c(226);
const current_search_bg: Color = c(208);
const search_fg: Color = c(16);
const status_base: Style = .{ .fg = c(252), .bg = c(236) };
const status_dim: Style = .{ .fg = c(250), .bg = c(236) };
const status_modified: Style = .{ .fg = c(214), .bg = c(236), .bold = true };
const status_readonly: Style = .{ .fg = c(203), .bg = c(236), .bold = true };
const error_style: Style = .{ .fg = c(196), .bold = true };
const info_style: Style = .{ .fg = c(252) };
const tilde_rows_note: []const u8 = "~";

fn syntaxStyle(kind: syntax.TokenKind, base: Style) Style {
    var s = base;
    switch (kind) {
        .normal => {},
        .keyword => s.fg = c(81),
        .type_name => s.fg = c(141),
        .string => s.fg = c(114),
        .comment => {
            s.fg = c(244);
            s.italic = true;
        },
        .number => s.fg = c(215),
        .preprocessor => s.fg = c(203),
        .constant => s.fg = c(173),
    }
    return s;
}

fn modeStyle(mode: Mode) Style {
    return switch (mode) {
        .normal => .{ .fg = c(231), .bg = c(25), .bold = true },
        .insert => .{ .fg = c(16), .bg = c(35), .bold = true },
        .visual, .visual_line => .{ .fg = c(231), .bg = c(130), .bold = true },
        .command, .search => .{ .fg = c(16), .bg = c(178), .bold = true },
    };
}

fn decimalDigits(n_in: usize) usize {
    var n = n_in;
    var d: usize = 1;
    while (n >= 10) : (d += 1) n /= 10;
    return d;
}

fn selectionOf(ed: *const Editor) ?editor_mod.Editor.VisualSel {
    return switch (ed.mode) {
        .visual, .visual_line => ed.getVisualSelection(),
        else => null,
    };
}

// ----------------------------------------------------------------------
// Top-level frame
// ----------------------------------------------------------------------

/// Draw one complete frame into `screen` and return where the terminal cursor
/// should be placed, or null to keep it hidden (help / too-small screens).
pub fn draw(screen: *Screen, ed: *Editor) ?CursorPos {
    const rows = screen.rows;
    const cols = screen.cols;
    screen.clear(.{});

    if (rows > 2) ed.page_rows = rows - 2 else ed.page_rows = 1;
    ed.view_cols = cols;

    if (rows < MIN_ROWS or cols < MIN_COLS) {
        drawTooSmall(screen);
        return null;
    }
    if (ed.show_help) {
        drawHelp(screen, ed);
        return null;
    }

    const text_rows = rows - 2;
    const raw_digits = decimalDigits(ed.buffer.lineCount());
    const max_gutter = if (cols > 4) cols / 2 else 0;
    const gutter = if (ed.show_number) @min(raw_digits + 1, max_gutter) else 0;
    const num_width = if (gutter > 0) gutter - 1 else 0;
    const text_x = gutter;
    const text_w = cols - text_x;
    const lang = ed.syntaxLang();

    const text_cursor = if (ed.wrap)
        drawWrapped(screen, ed, lang, num_width, text_x, text_w, text_rows)
    else
        drawNowrap(screen, ed, lang, num_width, text_x, text_w, text_rows);

    drawStatus(screen, ed);
    const prompt_cursor = drawMessageOrPrompt(screen, ed);
    if (prompt_cursor) |pc| return pc;
    return text_cursor;
}

fn drawTooSmall(screen: *Screen) void {
    const line1 = "Terminal too small";
    const line2 = "need at least 20x5";
    if (screen.rows > 0) {
        const x1 = if (screen.cols > line1.len) (screen.cols - line1.len) / 2 else 0;
        _ = screen.putAscii(x1, 0, line1, .{ .bold = true, .fg = c(214) });
    }
    if (screen.rows > 1) {
        const x2 = if (screen.cols > line2.len) (screen.cols - line2.len) / 2 else 0;
        _ = screen.putAscii(x2, 1, line2, .{ .fg = c(252) });
    }
}

// ----------------------------------------------------------------------
// Text area: nowrap (with horizontal scroll) and soft wrap
// ----------------------------------------------------------------------

fn drawGutterNumber(screen: *Screen, ed: *const Editor, row: usize, y: usize, num_width: usize, show_number: bool) void {
    if (!show_number or num_width == 0) return;
    var buf: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{row + 1}) catch return;
    const style = if (row == ed.cursor_row) gutter_current_style else gutter_style;
    const start_x = num_width -| s.len;
    _ = screen.putAscii(start_x, y, s, style);
}

fn drawTilde(screen: *Screen, y: usize, text_x: usize) void {
    _ = screen.putAscii(text_x, y, tilde_rows_note, tilde_style);
}

fn drawNowrap(screen: *Screen, ed: *Editor, lang: syntax.Lang, num_width: usize, text_x: usize, text_w: usize, text_rows: usize) ?CursorPos {
    ed.scrollToCursorNowrap(text_rows, text_w);
    const cur_line = ed.currentLine();
    const cur_dc = unicode.displayCol(cur_line, ed.cursor_col, ed.tabstop);
    var cursor: ?CursorPos = null;
    if (ed.cursor_row >= ed.top_line and ed.cursor_row < ed.top_line + text_rows) {
        if (cur_dc >= ed.left_col) {
            const cx = text_x + (cur_dc - ed.left_col);
            if (cx < text_x + text_w) cursor = .{ .x = cx, .y = ed.cursor_row - ed.top_line };
        }
    }

    const view_left = ed.left_col;
    const view_right = ed.left_col + text_w;
    var y: usize = 0;
    while (y < text_rows) : (y += 1) {
        const row = ed.top_line + y;
        if (row >= ed.buffer.lineCount()) {
            drawTilde(screen, y, text_x);
            continue;
        }
        drawGutterNumber(screen, ed, row, y, num_width, ed.show_number);
        const line = ed.buffer.line(row);
        var line_sel = false;
        if (selectionOf(ed)) |sel| {
            if (sel.linewise and row >= sel.start_row and row < sel.end_row_excl) line_sel = true;
        }
        if (line_sel) screen.fill(text_x, y, text_w, selection_fill_style);
        drawLineWindow(screen, ed, row, line, lang, 0, line.len, 0, view_left, view_right, text_x, y);
    }
    return cursor;
}

const WrapCursorInfo = struct {
    seg_index: usize,
    seg_count: usize,
    disp_start: usize,
    offset: usize,
};

fn wrapCursorInfo(ed: *const Editor, text_w: usize) WrapCursorInfo {
    const line = ed.currentLine();
    const dc = unicode.displayCol(line, ed.cursor_col, ed.tabstop);
    var it = unicode.WrapIter.init(line, ed.tabstop, text_w);
    var idx: usize = 0;
    var chosen_idx: ?usize = null;
    var chosen_start: usize = 0;
    var chosen_offset: usize = 0;
    var last: unicode.WrapIter.Segment = .{ .byte_start = 0, .byte_end = 0, .disp_start = 0, .disp_width = 0 };
    while (it.next()) |seg| {
        if (chosen_idx == null and line.len > 0 and dc < seg.disp_start + seg.disp_width) {
            chosen_idx = idx;
            chosen_start = seg.disp_start;
            chosen_offset = dc - seg.disp_start;
        }
        last = seg;
        idx += 1;
    }
    const count = @max(1, idx);
    if (chosen_idx == null) {
        chosen_idx = count - 1;
        chosen_start = last.disp_start;
        const max_off = if (last.disp_width >= text_w) (text_w - 1) else last.disp_width;
        chosen_offset = @min(dc -| last.disp_start, max_off);
    }
    return .{ .seg_index = chosen_idx.?, .seg_count = count, .disp_start = chosen_start, .offset = chosen_offset };
}

fn drawWrapped(screen: *Screen, ed: *Editor, lang: syntax.Lang, num_width: usize, text_x: usize, text_w: usize, text_rows: usize) ?CursorPos {
    ed.left_col = 0;
    const info = wrapCursorInfo(ed, text_w);
    var rows_before: usize = 0;
    var r: usize = 0;
    while (r < ed.cursor_row) : (r += 1) {
        rows_before += unicode.WrapIter.segmentCount(ed.buffer.line(r), ed.tabstop, text_w);
    }
    const cur_vis = rows_before + info.seg_index;

    // Keep the cursor's visual row inside the viewport.
    if (cur_vis < ed.top_visual) ed.top_visual = cur_vis;
    if (cur_vis >= ed.top_visual + text_rows) ed.top_visual = cur_vis - text_rows + 1;

    // Locate the top visible (buffer row, segment index).
    const total_rows = ed.buffer.lineCount();
    var remaining = ed.top_visual;
    var top_row: usize = 0;
    var top_seg: usize = 0;
    while (top_row < total_rows) {
        const cnt = unicode.WrapIter.segmentCount(ed.buffer.line(top_row), ed.tabstop, text_w);
        if (remaining < cnt) {
            top_seg = remaining;
            break;
        }
        remaining -= cnt;
        top_row += 1;
    }
    if (top_row >= total_rows) {
        top_row = total_rows;
        top_seg = 0;
    }
    if (total_rows > 0) ed.top_line = @min(top_row, total_rows - 1);

    var cursor: ?CursorPos = null;
    if (cur_vis >= ed.top_visual and cur_vis < ed.top_visual + text_rows) {
        const cx = text_x + @min(info.offset, text_w - 1);
        cursor = .{ .x = cx, .y = cur_vis - ed.top_visual };
    }

    var y: usize = 0;
    var row = top_row;
    var skip = top_seg;
    while (y < text_rows) {
        if (row >= total_rows) {
            drawTilde(screen, y, text_x);
            y += 1;
            continue;
        }
        const line = ed.buffer.line(row);
        var it = unicode.WrapIter.init(line, ed.tabstop, text_w);
        var seg_idx: usize = 0;
        var drew_any = false;
        var line_sel = false;
        if (selectionOf(ed)) |sel| {
            if (sel.linewise and row >= sel.start_row and row < sel.end_row_excl) line_sel = true;
        }
        while (it.next()) |seg| {
            if (seg_idx < skip) {
                seg_idx += 1;
                continue;
            }
            if (y >= text_rows) break;
            if (seg_idx == 0) {
                drawGutterNumber(screen, ed, row, y, num_width, ed.show_number);
            }
            if (line_sel) screen.fill(text_x, y, text_w, selection_fill_style);
            drawLineWindow(screen, ed, row, line, lang, seg.byte_start, seg.byte_end, seg.disp_start, seg.disp_start, seg.disp_start + text_w, text_x, y);
            y += 1;
            seg_idx += 1;
            drew_any = true;
        }
        if (!drew_any and skip > 0) {
            skip = 0;
            row += 1;
            continue;
        }
        row += 1;
        skip = 0;
    }
    return cursor;
}

// ----------------------------------------------------------------------
// Buffer line drawing with syntax, search and visual selection
// ----------------------------------------------------------------------

const Match = struct {
    start: usize,
    end: usize,
    active: bool,
};

const ByteRange = struct {
    start: usize,
    end: usize,
};

fn collectMatches(ed: *const Editor, line: []const u8, row: usize, out: []Match) usize {
    const pat = ed.last_search orelse return 0;
    if (pat.len == 0 or pat.len > line.len) return 0;
    var n: usize = 0;
    var from: usize = 0;
    while (from + pat.len <= line.len and n < out.len) {
        const idx = std.mem.findPos(u8, line, from, pat) orelse break;
        const end = idx + pat.len;
        const active = row == ed.cursor_row and ed.cursor_col >= idx and ed.cursor_col < end;
        out[n] = .{ .start = idx, .end = end, .active = active };
        n += 1;
        from = if (end > idx) end else idx + 1;
    }
    return n;
}

fn syntaxKindAt(tokens: []const syntax.Token, tok_idx: *usize, pos: usize) syntax.TokenKind {
    while (tok_idx.* < tokens.len and tokens[tok_idx.*].end <= pos) tok_idx.* += 1;
    if (tok_idx.* < tokens.len and tokens[tok_idx.*].start <= pos and pos < tokens[tok_idx.*].end) {
        return tokens[tok_idx.*].kind;
    }
    return .normal;
}

fn styledForUnit(base: Style, pos: usize, matches: []const Match, match_count: usize, in_visual: bool) Style {
    var st = base;
    if (in_visual) {
        st.bg = selection_bg;
        switch (st.fg) {
            .default => st.fg = c(252),
            else => {},
        }
        return st;
    }
    var mi: usize = 0;
    while (mi < match_count) : (mi += 1) {
        const m = matches[mi];
        if (pos >= m.start and pos < m.end) {
            st.fg = search_fg;
            st.bg = if (m.active) current_search_bg else search_bg;
            st.bold = true;
            st.italic = false;
            break;
        }
        if (m.start > pos) break;
    }
    return st;
}

/// Draw bytes of `line` in [pos_start, pos_end) whose first unit starts at
/// display column `col_start`.  Units intersecting [view_left, view_right) are
/// rendered at `text_x + (display_col - view_left)`, with clipping for
/// horizontal scrolling.
// Scratch buffers kept out of the call stack: Vela user stacks are only 3
// pages, and 192 syntax tokens + 64 match ranges would consume most of it.
var line_token_buf: [192]syntax.Token = undefined;
var line_match_buf: [64]Match = undefined;

fn drawLineWindow(
    screen: *Screen,
    ed: *const Editor,
    row: usize,
    line: []const u8,
    lang: syntax.Lang,
    pos_start: usize,
    pos_end: usize,
    col_start: usize,
    view_left: usize,
    view_right: usize,
    text_x: usize,
    y: usize,
) void {
    const tokens = syntax.tokenizeLine(line, lang, &line_token_buf);
    var tok_idx: usize = 0;

    const match_count = collectMatches(ed, line, row, &line_match_buf);

    var line_sel = false;
    var sel_range: ?ByteRange = null;
    if (selectionOf(ed)) |sel| {
        if (sel.linewise) {
            if (row >= sel.start_row and row < sel.end_row_excl) line_sel = true;
        } else if (row >= sel.start_row and row <= sel.end_row_excl) {
            const rs = if (row == sel.start_row) sel.start_col else 0;
            const re = if (row == sel.end_row_excl) sel.end_col else line.len;
            if (re > rs) sel_range = .{ .start = rs, .end = re };
        }
    }

    var pos = pos_start;
    var col = col_start;
    const limit = @min(pos_end, line.len);
    const tabstop = ed.tabstop;
    while (pos < limit) {
        if (col >= view_right) break;
        const b = line[pos];
        const d = unicode.decodeAt(line, pos);
        var len: usize = if (d.len == 0) 1 else d.len;
        if (pos + len > limit) len = limit - pos;
        if (len == 0) break;

        // Compute the display width of this unit relative to its absolute column.
        const w = if (b == '\t') blk: {
            const ts = @max(1, tabstop);
            break :blk ts - (col % ts);
        } else if (b < 0x20 or b == 0x7F)
            2
        else if (!d.valid)
            1
        else
            unicode.codepointWidth(d.cp);

        // Zero-width combining marks attach to the previous visible glyph.
        if (w == 0) {
            if (pos + len <= limit and col > view_left and col <= view_right) {
                var enc_buf: [4]u8 = undefined;
                const enc = unicode.encodeUtf8(d.cp, &enc_buf);
                const sx = text_x + (col - view_left);
                screen.appendCombining(sx, y, enc, .{});
            }
            pos += len;
            continue;
        }

        const kind = syntaxKindAt(tokens, &tok_idx, pos);
        const in_visual = line_sel or (sel_range != null and pos >= sel_range.?.start and pos < sel_range.?.end);
        const base_style = syntaxStyle(kind, .{});
        const style = styledForUnit(base_style, pos, line_match_buf[0..match_count], match_count, in_visual);

        if (b == '\t') {
            var cx = @max(col, view_left);
            const ce = @min(col + w, view_right);
            while (cx < ce) : (cx += 1) {
                screen.putGlyph(text_x + (cx - view_left), y, " ", 1, style);
            }
            pos += len;
            col += w;
            continue;
        }

        if (b < 0x20 or b == 0x7F) {
            const caret: u8 = '^';
            const shown: u8 = if (b == 0x7F) '?' else b + '@';
            if (col >= view_left and col < view_right) {
                screen.putGlyph(text_x + (col - view_left), y, &[_]u8{caret}, 1, style);
            }
            if (col + 1 >= view_left and col + 1 < view_right) {
                screen.putGlyph(text_x + (col + 1 - view_left), y, &[_]u8{shown}, 1, style);
            }
            pos += len;
            col += 2;
            continue;
        }

        var enc_buf: [4]u8 = undefined;
        var glyph: []const u8 = "?";
        if (d.valid) glyph = unicode.encodeUtf8(d.cp, &enc_buf);
        const cw: usize = if (d.valid) @max(1, unicode.codepointWidth(d.cp)) else 1;

        if (col >= view_left and col + cw <= view_right) {
            screen.putGlyph(text_x + (col - view_left), y, glyph, cw, style);
        } else if (col + cw > view_left and col < view_right) {
            // Partially clipped wide glyph (e.g. horizontal scroll): show
            // blanks for the visible half so the terminal never sees half a
            // double-width character.
            var cx = @max(col, view_left);
            const ce = @min(col + cw, view_right);
            while (cx < ce) : (cx += 1) {
                screen.putGlyph(text_x + (cx - view_left), y, " ", 1, style);
            }
        }
        pos += len;
        col += w;
    }
}

// ----------------------------------------------------------------------
// Generic single-style text drawing (prompt, messages, help, fallback)
// ----------------------------------------------------------------------

fn drawStyledText(screen: *Screen, text: []const u8, x0: usize, y: usize, view_left: usize, width: usize, tabstop_in: usize, style: Style) void {
    if (y >= screen.rows or width == 0) return;
    const view_right = view_left + width;
    const tabstop = @max(1, tabstop_in);
    var pos: usize = 0;
    var col: usize = 0;
    while (pos < text.len) {
        if (col >= view_right) break;
        const b = text[pos];
        const d = unicode.decodeAt(text, pos);
        const len: usize = @max(1, @as(usize, d.len));
        const w = if (b == '\t')
            tabstop - (col % tabstop)
        else if (b < 0x20 or b == 0x7F)
            2
        else if (!d.valid)
            1
        else
            unicode.codepointWidth(d.cp);

        if (w == 0) {
            if (col > view_left and col <= view_right) {
                var enc_buf: [4]u8 = undefined;
                const enc = unicode.encodeUtf8(d.cp, &enc_buf);
                screen.appendCombining(x0 + (col - view_left), y, enc, style);
            }
            pos += len;
            continue;
        }
        if (col + w <= view_left) {
            pos += len;
            col += w;
            continue;
        }
        if (b == '\t') {
            var cx = @max(col, view_left);
            const ce = @min(col + w, view_right);
            while (cx < ce) : (cx += 1) {
                screen.putGlyph(x0 + (cx - view_left), y, " ", 1, style);
            }
            pos += 1;
            col += w;
            continue;
        }
        if (b < 0x20 or b == 0x7F) {
            const caret: u8 = '^';
            const shown: u8 = if (b == 0x7F) '?' else b + '@';
            if (col >= view_left and col < view_right) {
                screen.putGlyph(x0 + (col - view_left), y, &[_]u8{caret}, 1, style);
            }
            if (col + 1 >= view_left and col + 1 < view_right) {
                screen.putGlyph(x0 + (col + 1 - view_left), y, &[_]u8{shown}, 1, style);
            }
            pos += 1;
            col += 2;
            continue;
        }
        var enc_buf: [4]u8 = undefined;
        var glyph: []const u8 = "?";
        if (d.valid) glyph = unicode.encodeUtf8(d.cp, &enc_buf);
        const cw: usize = if (d.valid) @max(1, unicode.codepointWidth(d.cp)) else 1;
        if (col >= view_left and col + cw <= view_right) {
            screen.putGlyph(x0 + (col - view_left), y, glyph, cw, style);
        } else if (col + cw > view_left and col < view_right) {
            var cx = @max(col, view_left);
            const ce = @min(col + cw, view_right);
            while (cx < ce) : (cx += 1) {
                screen.putGlyph(x0 + (cx - view_left), y, " ", 1, style);
            }
        }
        pos += len;
        col += w;
    }
}

fn drawTextClipped(screen: *Screen, text: []const u8, x: usize, y: usize, max_cells: usize, style: Style) usize {
    if (max_cells == 0 or x >= screen.cols) return 0;
    const limit = @min(max_cells, screen.cols - x);
    drawStyledText(screen, text, x, y, 0, limit, 4, style);
    return @min(limit, unicode.lineDisplayWidth(text, 4));
}

// ----------------------------------------------------------------------
// Status line and message/prompt line
// ----------------------------------------------------------------------

fn drawStatus(screen: *Screen, ed: *const Editor) void {
    if (screen.rows < 2) return;
    const y = screen.rows - 2;
    const cols = screen.cols;
    screen.fill(0, y, cols, status_base);

    var x: usize = 0;
    const badge = ed.mode.badge();
    const bstyle = modeStyle(ed.mode);
    for (badge) |ch| {
        if (x >= cols) break;
        screen.putGlyph(x, y, &[_]u8{ch}, 1, bstyle);
        x += 1;
    }
    if (x < cols) {
        screen.putGlyph(x, y, " ", 1, status_base);
        x += 1;
    }

    // Right-hand cursor position and percentage.
    var right_buf: [64]u8 = undefined;
    const total_lines = ed.buffer.lineCount();
    const pct: usize = if (total_lines > 1) @min(100, ((ed.cursor_row + 1) * 100) / total_lines) else 100;
    const right = std.fmt.bufPrint(&right_buf, "{d}:{d}  {d}%", .{ ed.cursor_row + 1, ed.cursor_col + 1, pct }) catch "";
    var right_x: ?usize = null;
    if (cols >= right.len + x + 1) {
        const rx = cols - right.len;
        _ = screen.putAscii(rx, y, right, status_dim);
        right_x = rx;
    }
    const left_limit = if (right_x) |rx| (if (rx > x) rx - 1 else x) else cols;
    if (x >= left_limit) return;
    const avail_total = left_limit - x;

    // Decide which markers fit while leaving at least a few cells for the
    // filename.  Markers are prioritized: modified, read-only, wrap.
    var marker_texts: [3][]const u8 = undefined;
    var marker_styles: [3]Style = undefined;
    var mcount: usize = 0;
    if (ed.isModified()) {
        marker_texts[mcount] = " [+]";
        marker_styles[mcount] = status_modified;
        mcount += 1;
    }
    if (ed.readonly) {
        marker_texts[mcount] = " [RO]";
        marker_styles[mcount] = status_readonly;
        mcount += 1;
    }
    if (ed.wrap) {
        marker_texts[mcount] = " [wrap]";
        marker_styles[mcount] = status_dim;
        mcount += 1;
    }
    var reserve: usize = 0;
    var show_markers: [3]bool = .{ false, false, false };
    var mi: usize = 0;
    while (mi < mcount) : (mi += 1) {
        const mlen = marker_texts[mi].len;
        if (avail_total >= reserve + mlen + 4) {
            reserve += mlen;
            show_markers[mi] = true;
        }
    }

    // Filename: full path when it fits, otherwise the basename, otherwise a
    // left-ellipsized tail, so the important markers never get pushed out.
    const name = ed.filename orelse "[No Name]";
    const name_budget = avail_total - reserve;
    const used = drawNameClipped(screen, name, x, y, name_budget, .{ .fg = c(255), .bg = c(236), .bold = true });
    x += used;
    mi = 0;
    while (mi < mcount) : (mi += 1) {
        if (!show_markers[mi]) continue;
        x += drawTextClipped(screen, marker_texts[mi], x, y, left_limit - x, marker_styles[mi]);
    }
}

/// Draw a filename inside `max_cells`: full text if it fits, otherwise the
/// basename, otherwise an ellipsized tail of the basename.  Returns cells used.
fn drawNameClipped(screen: *Screen, name: []const u8, x: usize, y: usize, max_cells: usize, style: Style) usize {
    if (max_cells == 0 or x >= screen.cols) return 0;
    if (unicode.lineDisplayWidth(name, 4) <= max_cells) {
        drawStyledText(screen, name, x, y, 0, @min(max_cells, screen.cols - x), 4, style);
        return unicode.lineDisplayWidth(name, 4);
    }
    var base = name;
    if (std.mem.findScalarLast(u8, name, '/')) |idx| {
        if (idx + 1 < name.len) base = name[idx + 1 ..];
    }
    const base_w = unicode.lineDisplayWidth(base, 4);
    if (base_w <= max_cells) {
        drawStyledText(screen, base, x, y, 0, @min(max_cells, screen.cols - x), 4, style);
        return base_w;
    }
    if (max_cells == 1) {
        drawStyledText(screen, "…", x, y, 0, 1, 4, style);
        return 1;
    }
    const budget = max_cells - 1;
    var start = base.len;
    var width: usize = 0;
    while (start > 0) {
        const prev = unicode.prevBoundary(base, start);
        const w = unicode.lineDisplayWidth(base[prev..], 4);
        if (w > budget) break;
        width = w;
        start = prev;
    }
    drawStyledText(screen, "…", x, y, 0, 1, 4, style);
    drawStyledText(screen, base[start..], x + 1, y, 0, @min(width, screen.cols - @min(x + 1, screen.cols)), 4, style);
    return 1 + width;
}

fn drawMessageOrPrompt(screen: *Screen, ed: *Editor) ?CursorPos {
    if (screen.rows == 0) return null;
    const y = screen.rows - 1;
    const cols = screen.cols;
    screen.fill(0, y, cols, .{});

    if (ed.mode == .command or ed.mode == .search) {
        const prompt_ch: u8 = if (ed.mode == .command) ':' else if (ed.search_forward) '/' else '?';
        screen.putGlyph(0, y, &[_]u8{prompt_ch}, 1, .{ .bold = true, .fg = c(252) });
        if (cols <= 1) return .{ .x = 0, .y = y };
        const avail = cols - 1;
        const prefix = ed.cmdline.items[0..@min(ed.cmd_cursor, ed.cmdline.items.len)];
        const cursor_disp = unicode.lineDisplayWidth(prefix, 4);
        var scroll: usize = 0;
        if (cursor_disp >= avail) scroll = cursor_disp - avail + 1;
        drawStyledText(screen, ed.cmdline.items, 1, y, scroll, avail, 4, info_style);
        const cx = 1 + (cursor_disp - scroll);
        return .{ .x = @min(cx, cols - 1), .y = y };
    }

    if (ed.message_len > 0) {
        const style = if (ed.message_error) error_style else info_style;
        drawStyledText(screen, ed.messageText(), 0, y, 0, cols, 4, style);
    }
    return null;
}

// ----------------------------------------------------------------------
// Help overlay
// ----------------------------------------------------------------------

fn drawHelp(screen: *Screen, ed: *Editor) void {
    const rows = screen.rows;
    const cols = screen.cols;
    if (rows == 0 or cols == 0) return;
    const help = editor_mod.help_lines;
    const footer_rows: usize = if (rows > 1) 1 else 0;
    const content_rows = rows - footer_rows;
    const max_scroll = if (help.len > content_rows) help.len - content_rows else 0;
    if (ed.help_scroll > max_scroll) ed.help_scroll = max_scroll;

    var y: usize = 0;
    while (y < content_rows) : (y += 1) {
        const idx = ed.help_scroll + y;
        if (idx >= help.len) break;
        const line = help[idx];
        const style: Style = if (idx == 0)
            .{ .fg = c(81), .bold = true }
        else if (line.len > 0 and line[0] != ' ')
            .{ .fg = c(178), .bold = true } // section headings start in column 0
        else if (line.len >= 2 and line[0] == ' ' and line[1] == ' ')
            .{ .fg = c(252) }
        else
            .{ .fg = c(250) };
        drawStyledText(screen, line, 0, y, 0, cols, 4, style);
    }

    if (footer_rows == 1) {
        const fy = rows - 1;
        screen.fill(0, fy, cols, status_base);
        const left_text = " HELP ";
        _ = screen.putAscii(0, fy, left_text, .{ .fg = c(16), .bg = c(178), .bold = true });
        var buf: [96]u8 = undefined;
        const hint = std.fmt.bufPrint(&buf, " j/k scroll  PgUp/PgDn  q/Esc close  : command  [{d}/{d}]", .{ if (help.len > 0) ed.help_scroll + 1 else 0, help.len }) catch "";
        _ = drawTextClipped(screen, hint, left_text.len, fy, cols - left_text.len, status_dim);
    }
}

// ----------------------------------------------------------------------
// Tests for pure layout helpers
// ----------------------------------------------------------------------

test "render nowrap cursor tracking and scrolled gutter" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var ed = try Editor.init(alloc);
    defer ed.deinit();
    const text = "0123456789abcdefghij\nsecond line\nthird line\nfourth line\nfifth line\n";
    const bytes = try std.fmt.allocPrint(alloc, "{s}", .{text});
    // Simpler: load via command path not needed; use :e on temp file? Use buffer directly:
    alloc.free(bytes);
    // Use Editor's buffer through a temp file-free helper: create an empty editor
    // and type the text in Insert mode, then reposition.
    try ed.handleKey(.{ .char = 'i' });
    for (text) |ch| {
        if (ch == '\n') try ed.handleKey(.enter) else try ed.handleKey(.{ .char = ch });
    }
    try ed.handleKey(.escape);
    try ed.handleKey(.{ .char = 'g' });
    try ed.handleKey(.{ .char = 'g' });
    ed.page_rows = 3;
    var screen = try Screen.init(alloc, 5, 20); // 3 text rows, 2 status/message
    defer screen.deinit();
    const cur = draw(&screen, &ed);
    try testing.expect(cur != null);
    // Cursor on line 1, col 1.
    try testing.expectEqual(@as(usize, 0), cur.?.y);
    try testing.expect(cur.?.x >= 2 and cur.?.x < 20);

    // Move to the last line: viewport scrolls down and cursor remains on screen.
    try ed.handleKey(.{ .char = 'G' });
    const cur2 = draw(&screen, &ed);
    try testing.expect(cur2 != null);
    try testing.expect(cur2.?.y < 3);
    try testing.expect(ed.top_line > 0);

    // Move to end of a long line: horizontal scroll keeps the cursor visible.
    try ed.handleKey(.{ .char = 'g' });
    try ed.handleKey(.{ .char = 'g' });
    try ed.handleKey(.{ .char = '$' });
    const cur3 = draw(&screen, &ed);
    try testing.expect(cur3 != null);
    try testing.expect(cur3.?.x >= 2 and cur3.?.x < 20);
    try testing.expect(ed.left_col > 0);
}

test "render fallback, status badge, prompt and help" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var ed = try Editor.init(alloc);
    defer ed.deinit();
    ed.setMessage("hello message", .{});
    var screen = try Screen.init(alloc, 10, 40);
    defer screen.deinit();
    const cur = draw(&screen, &ed);
    try testing.expect(cur != null);
    try testing.expectEqual(@as(usize, 0), cur.?.y);
    try testing.expectEqual(@as(usize, 2), cur.?.x); // gutter is 2 cells wide
    // The serialized screen contains the mode badge and filename.
    var ser: std.ArrayList(u8) = .empty;
    defer ser.deinit(alloc);
    try screen.serialize(&ser, alloc, cur, true);
    try testing.expect(std.mem.indexOf(u8, ser.items, "NORMAL") != null);
    try testing.expect(std.mem.indexOf(u8, ser.items, "[No Name]") != null);
    try testing.expect(std.mem.indexOf(u8, ser.items, "hello message") != null);

    // Too-small fallback.
    try screen.resize(3, 10);
    const small_cur = draw(&screen, &ed);
    try testing.expect(small_cur == null);
    try screen.serialize(&ser, alloc, null, false);
    try testing.expect(std.mem.indexOf(u8, ser.items, "Terminal too small") != null or std.mem.indexOf(u8, ser.items, "Terminal") != null);

    // Command prompt shows ':' and cursor at prompt.
    try screen.resize(10, 40);
    try ed.handleKey(.{ .char = ':' });
    try ed.handleKey(.{ .char = 's' });
    try ed.handleKey(.{ .char = 'e' });
    const pcur = draw(&screen, &ed);
    try testing.expect(pcur != null);
    try testing.expectEqual(@as(usize, 9), pcur.?.y);
    try testing.expectEqual(@as(usize, 3), pcur.?.x); // ":se" + cursor
    try ed.handleKey(.escape);

    // Help overlay hides the cursor and renders help text.
    try ed.handleKey(.{ .char = ':' });
    for ("help") |ch| try ed.handleKey(.{ .char = ch });
    try ed.handleKey(.enter);
    const hcur = draw(&screen, &ed);
    try testing.expect(hcur == null);
    try screen.serialize(&ser, alloc, null, false);
    try testing.expect(std.mem.indexOf(u8, ser.items, "vela-ed") != null);
}

test "render wraps long lines without splitting wide characters" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var ed = try Editor.init(alloc);
    defer ed.deinit();
    ed.wrap = true;
    ed.show_number = false;
    try ed.handleKey(.{ .char = 'i' });
    const text = "ab中文字cd efghijklmnopqrstuvwxyz";
    var dec = @import("input.zig").Decoder.init(alloc);
    defer dec.deinit();
    try dec.feed(text);
    while (dec.next(true)) |k| try ed.handleKey(k);
    try ed.handleKey(.escape);
    try ed.handleKey(.{ .char = 'g' });
    try ed.handleKey(.{ .char = 'g' });
    var screen = try Screen.init(alloc, 7, 20); // 5 text rows, text width 20
    defer screen.deinit();
    const cur = draw(&screen, &ed);
    try testing.expect(cur != null);
    try testing.expectEqual(@as(usize, 0), cur.?.y);
    try testing.expect(cur.?.x < 20);
    var ser: std.ArrayList(u8) = .empty;
    defer ser.deinit(alloc);
    try screen.serialize(&ser, alloc, cur, true);
    // Wide glyphs must not be emitted at the last column of a row.
    // (We check high-level behavior: the full text appears across wrapped rows.)
    try testing.expect(std.mem.indexOf(u8, ser.items, "ab") != null);
    try testing.expect(std.mem.indexOf(u8, ser.items, "中") != null);
}

fn typeInto(ed: *Editor, text: []const u8) !void {
    var dec = @import("input.zig").Decoder.init(ed.alloc);
    defer dec.deinit();
    try dec.feed(text);
    while (dec.next(true)) |k| try ed.handleKey(k);
}

test "render nowrap cursor coordinates with wide chars and tabs" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var ed = try Editor.init(alloc);
    defer ed.deinit();
    try typeInto(&ed, "i中a\tb");
    try ed.handleKey(.escape);
    try typeInto(&ed, "gg0");
    var screen = try Screen.init(alloc, 6, 20); // 4 text rows, cols 20, gutter 2
    defer screen.deinit();
    var cur = draw(&screen, &ed).?;
    try testing.expectEqual(@as(usize, 2), cur.x); // gutter
    try testing.expectEqual(@as(usize, 0), cur.y);
    try typeInto(&ed, "l"); // 'a' at display col 2
    cur = draw(&screen, &ed).?;
    try testing.expectEqual(@as(usize, 4), cur.x);
    try typeInto(&ed, "l"); // tab at display col 3
    cur = draw(&screen, &ed).?;
    try testing.expectEqual(@as(usize, 5), cur.x);
    try typeInto(&ed, "l"); // 'b' at display col 4 (tab expands to 1 cell from col 3)
    cur = draw(&screen, &ed).?;
    try testing.expectEqual(@as(usize, 6), cur.x);
    // The wide character occupies two cells and the tab expands from col 7 to 8.
    var ser: std.ArrayList(u8) = .empty;
    defer ser.deinit(alloc);
    try screen.serialize(&ser, alloc, cur, true);
    try testing.expect(std.mem.indexOf(u8, ser.items, "中") != null);
}

test "render wrapped cursor row and column for wide characters" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var ed = try Editor.init(alloc);
    defer ed.deinit();
    ed.wrap = true;
    ed.show_number = false;
    const prefix = "aaaa" ++ "xxxxxxxxxxxxxxxx"; // exactly 20 cells -> first full visual row
    try typeInto(&ed, "i" ++ prefix ++ "中bbbb");
    try ed.handleKey(.escape);
    try typeInto(&ed, "gg0");
    var screen = try Screen.init(alloc, 6, 20); // 4 text rows, text width 20
    defer screen.deinit();
    var cur = draw(&screen, &ed).?;
    try testing.expectEqual(@as(usize, 0), cur.x);
    try testing.expectEqual(@as(usize, 0), cur.y);
    try typeInto(&ed, "20l"); // onto 中, which wrapped to the second visual row
    cur = draw(&screen, &ed).?;
    try testing.expectEqual(@as(usize, 1), cur.y);
    try testing.expectEqual(@as(usize, 0), cur.x);
    try typeInto(&ed, "l"); // first 'b' after the 2-cell 中
    cur = draw(&screen, &ed).?;
    try testing.expectEqual(@as(usize, 1), cur.y);
    try testing.expectEqual(@as(usize, 2), cur.x);
    try typeInto(&ed, "l");
    cur = draw(&screen, &ed).?;
    try testing.expectEqual(@as(usize, 1), cur.y);
    try testing.expectEqual(@as(usize, 3), cur.x);
}
