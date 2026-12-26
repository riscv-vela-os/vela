//! Modal editor model and command state machine.
//!
//! This file deliberately contains no terminal I/O.  It receives semantic
//! `Key` values and updates the buffer, cursor, registers, undo history and
//! messages.  The renderer reads the public fields to draw a frame.

const std = @import("std");
const buffer_mod = @import("buffer.zig");
const Buffer = buffer_mod.Buffer;
const Line = buffer_mod.Line;
const unicode = @import("unicode.zig");
const undo_mod = @import("undo.zig");
const Snapshot = undo_mod.Snapshot;
const History = undo_mod.History;
const file_mod = @import("file.zig");
const syntax = @import("syntax.zig");
const input = @import("input.zig");
const Key = input.Key;

pub const MSG_CAP: usize = 512;
pub const DEFAULT_TABSTOP: usize = 4;
pub const MIN_TABSTOP: usize = 1;
pub const MAX_TABSTOP: usize = 32;
pub const COUNT_LIMIT: usize = 1_000_000;

pub const Mode = enum {
    normal,
    insert,
    visual,
    visual_line,
    command,
    search,

    pub fn badge(self: Mode) []const u8 {
        return switch (self) {
            .normal => " NORMAL ",
            .insert => " INSERT ",
            .visual => " VISUAL ",
            .visual_line => " V-LINE ",
            .command => " COMMAND ",
            .search => " SEARCH ",
        };
    }
};

pub const Operator = enum { none, delete, yank, change, indent, outdent };

pub const Motion = enum {
    left,
    right,
    down,
    up,
    line_start,
    line_first_nonblank,
    line_end,
    word_forward,
    big_word_forward,
    word_backward,
    big_word_backward,
    word_end,
    big_word_end,
    goto_first,
    goto_last,
    page_up,
    page_down,
    half_up,
    half_down,
};

pub const FindKind = enum {
    f,
    F,
    t,
    T,

    pub fn reversed(self: FindKind) FindKind {
        return switch (self) {
            .f => .F,
            .F => .f,
            .t => .T,
            .T => .t,
        };
    }
};

const PendingTarget = enum { none, f, F, t, T, replace };

const FindSpec = struct {
    kind: FindKind,
    cp: u21,
};

const Pos = struct {
    row: usize,
    col: usize,
};

fn posLess(a: Pos, b: Pos) bool {
    return a.row < b.row or (a.row == b.row and a.col < b.col);
}

fn clampUsize(v: usize, lo: usize, hi: usize) usize {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

/// Single unnamed register, stored as owned lines (linewise or charwise).
pub const Register = struct {
    lines: std.ArrayList(Line) = .empty,
    linewise: bool = false,

    pub fn deinit(self: *Register, alloc: std.mem.Allocator) void {
        for (self.lines.items) |*line| line.deinit(alloc);
        self.lines.deinit(alloc);
        self.* = undefined;
    }

    pub fn clear(self: *Register, alloc: std.mem.Allocator) void {
        for (self.lines.items) |*line| line.deinit(alloc);
        self.lines.clearRetainingCapacity();
        self.linewise = false;
    }

    pub fn isEmpty(self: *const Register) bool {
        return self.lines.items.len == 0;
    }

    fn appendCopy(self: *Register, alloc: std.mem.Allocator, data: []const u8) !void {
        var line = try Line.initCopy(alloc, data);
        errdefer line.deinit(alloc);
        try self.lines.append(alloc, line);
    }
};

pub const Editor = struct {
    alloc: std.mem.Allocator,
    mode: Mode = .normal,
    buffer: Buffer,
    filename: ?[]u8 = null,
    readonly: bool = false,

    // Cursor: row index and byte column at a UTF-8 codepoint boundary.
    cursor_row: usize = 0,
    cursor_col: usize = 0,
    want_col: ?usize = null,

    // Viewport state.  `top_line`/`left_col` drive nowrap mode;
    // `top_visual` is the top visual row when soft wrap is enabled.
    top_line: usize = 0,
    left_col: usize = 0,
    top_visual: usize = 0,
    page_rows: usize = 20,
    view_cols: usize = 80,

    // Options.
    tabstop: usize = DEFAULT_TABSTOP,
    show_number: bool = true,
    wrap: bool = false,

    // Revision-based modified tracking: `modified` is true iff rev != saved_rev.
    // A fresh value from next_rev is assigned on every mutation so that a new
    // edit after undo can never collide with the saved revision.
    rev: u64 = 1,
    saved_rev: u64 = 1,
    next_rev: u64 = 2,

    history: History,
    insert_snapshot: ?Snapshot = null,
    register: Register,

    quit_requested: bool = false,

    // Help overlay.
    show_help: bool = false,
    help_scroll: usize = 0,

    // Message line.
    message: [MSG_CAP]u8 = undefined,
    message_len: usize = 0,
    message_error: bool = false,

    // Command/search prompt.
    cmdline: std.ArrayList(u8) = .empty,
    cmd_cursor: usize = 0,
    search_forward: bool = true,
    last_search: ?[]u8 = null,
    last_search_forward: bool = true,

    // Visual selection anchor.
    visual_anchor_row: usize = 0,
    visual_anchor_col: usize = 0,

    // Normal/visual command prefix state.
    count: usize = 0,
    pending_op: Operator = .none,
    op_count: usize = 1,
    pending_g: bool = false,
    pending_target: PendingTarget = .none,
    last_find: ?FindSpec = null,

    // Bracketed paste state.
    pasting: bool = false,
    auto_paste_normal: bool = false,

    pub fn init(alloc: std.mem.Allocator) !Editor {
        var ed: Editor = .{
            .alloc = alloc,
            .buffer = try Buffer.init(alloc),
            .history = History.init(alloc),
            .register = .{},
        };
        ed.clearMessage();
        return ed;
    }

    pub fn deinit(self: *Editor) void {
        self.discardInsertSnapshotOnly();
        self.buffer.deinit();
        if (self.filename) |f| self.alloc.free(f);
        if (self.last_search) |p| self.alloc.free(p);
        self.history.deinit();
        self.register.deinit(self.alloc);
        self.cmdline.deinit(self.alloc);
        self.* = undefined;
    }

    /// Create an editor and open `path` if given.  A missing file becomes a
    /// new empty buffer named `path`.  Other I/O errors are returned so the
    /// caller can report them before entering raw mode.
    pub fn create(alloc: std.mem.Allocator, path: ?[]const u8, readonly: bool) !Editor {
        var ed = try Editor.init(alloc);
        errdefer ed.deinit();
        ed.readonly = readonly;
        if (path) |p| {
            if (p.len == 0) {
                ed.setMessage("", .{});
                return ed;
            }
            try ed.setFilename(p);
            const outcome = try ed.loadPathIntoBuffer(p);
            ed.resetAfterLoad();
            switch (outcome) {
                .loaded => |n| ed.setMessage("\"{s}\" {d}L, {d}B", .{ displayName(p), ed.buffer.lineCount(), n }),
                .new_file => ed.setMessage("\"{s}\" [New]", .{displayName(p)}),
            }
        }
        return ed;
    }

    const LoadOutcome = union(enum) { loaded: usize, new_file };

    fn loadPathIntoBuffer(self: *Editor, path: []const u8) !LoadOutcome {
        const loaded = file_mod.loadFile(self.alloc, path) catch |err| switch (err) {
            error.FileNotFound => {
                const fresh = try Buffer.init(self.alloc);
                self.buffer.deinit();
                self.buffer = fresh;
                return .new_file;
            },
            else => return err,
        };
        defer self.alloc.free(loaded.data);
        var fresh = try Buffer.fromBytes(self.alloc, loaded.data);
        errdefer fresh.deinit();
        self.buffer.deinit();
        self.buffer = fresh;
        return .{ .loaded = loaded.data.len };
    }

    fn resetAfterLoad(self: *Editor) void {
        self.discardInsertSnapshotOnly();
        self.history.clearUndo();
        self.history.clearRedo();
        self.mode = .normal;
        self.resetPending();
        self.cursor_row = 0;
        self.cursor_col = 0;
        self.want_col = null;
        self.top_line = 0;
        self.left_col = 0;
        self.top_visual = 0;
        self.show_help = false;
        self.help_scroll = 0;
        self.pasting = false;
        self.auto_paste_normal = false;
        self.cmdline.clearRetainingCapacity();
        self.cmd_cursor = 0;
        self.rev = self.next_rev;
        self.next_rev +%= 1;
        if (self.next_rev == 0) self.next_rev = 1;
        self.saved_rev = self.rev;
    }

    pub fn isModified(self: *const Editor) bool {
        return self.rev != self.saved_rev;
    }

    /// Basename used in messages so that long directory prefixes do not push
    /// the useful part of a status message off a narrow screen.
    pub fn displayName(path: []const u8) []const u8 {
        var end = path.len;
        while (end > 1 and path[end - 1] == '/') end -= 1;
        const trimmed = path[0..end];
        if (std.mem.findScalarLast(u8, trimmed, '/')) |idx| {
            if (idx + 1 < trimmed.len) return trimmed[idx + 1 ..];
        }
        return trimmed;
    }

    fn setFilename(self: *Editor, name: []const u8) !void {
        const copy = try self.alloc.dupe(u8, name);
        if (self.filename) |old| self.alloc.free(old);
        self.filename = copy;
    }

    // ------------------------------------------------------------------
    // Messages
    // ------------------------------------------------------------------

    pub fn setMessage(self: *Editor, comptime fmt: []const u8, args: anytype) void {
        const full = std.fmt.bufPrint(self.message[0..], fmt, args) catch blk: {
            break :blk self.message[0..MSG_CAP];
        };
        self.message_len = full.len;
        self.message_error = false;
    }

    pub fn setError(self: *Editor, comptime fmt: []const u8, args: anytype) void {
        self.setMessage(fmt, args);
        self.message_error = true;
    }

    pub fn clearMessage(self: *Editor) void {
        self.message_len = 0;
        self.message_error = false;
    }

    pub fn messageText(self: *const Editor) []const u8 {
        return self.message[0..self.message_len];
    }

    // ------------------------------------------------------------------
    // Undo/redo and insert sessions
    // ------------------------------------------------------------------

    fn makeSnapshot(self: *const Editor) !Snapshot {
        const buf_copy = try self.buffer.clone(self.alloc);
        return .{
            .buffer = buf_copy,
            .row = self.cursor_row,
            .col = self.cursor_col,
            .rev = self.rev,
            .top_line = self.top_line,
            .left_col = self.left_col,
            .want_col = self.want_col,
        };
    }

    fn restoreSnapshot(self: *Editor, snap: Snapshot) void {
        self.buffer.deinit();
        self.buffer = snap.buffer;
        self.cursor_row = snap.row;
        self.cursor_col = snap.col;
        self.rev = snap.rev;
        self.top_line = snap.top_line;
        self.left_col = snap.left_col;
        self.want_col = snap.want_col;
        self.mode = .normal;
        self.resetPending();
        self.pasting = false;
        self.auto_paste_normal = false;
        self.clampNormal();
    }

    /// Push a snapshot of the current state before a non-insert mutation.
    fn recordUndo(self: *Editor) !void {
        const snap = try self.makeSnapshot();
        try self.history.pushUndo(snap);
    }

    fn markChanged(self: *Editor) void {
        if (self.next_rev == 0) self.next_rev = 1;
        self.rev = self.next_rev;
        self.next_rev +%= 1;
        if (self.next_rev == 0) self.next_rev = 1;
    }

    fn discardInsertSnapshotOnly(self: *Editor) void {
        if (self.insert_snapshot) |*snap| {
            snap.deinit();
            self.insert_snapshot = null;
        }
    }

    fn captureInsertSession(self: *Editor) !void {
        if (self.insert_snapshot != null) return;
        self.insert_snapshot = try self.makeSnapshot();
    }

    /// Called before the first real mutation of an insert session: the
    /// pre-session snapshot becomes the single undo point for the whole
    /// session.
    fn ensureInsertUndo(self: *Editor) !void {
        if (self.insert_snapshot) |snap| {
            self.insert_snapshot = null;
            try self.history.pushUndo(snap);
        }
    }

    fn finishInsertSession(self: *Editor) void {
        self.discardInsertSnapshotOnly();
        self.mode = .normal;
        self.resetPending();
        self.pasting = false;
        self.auto_paste_normal = false;
        self.want_col = null;
        self.clampNormal();
    }

    pub fn undo(self: *Editor, count_in: usize) !void {
        const times = @max(1, count_in);
        var did_any = false;
        var i: usize = 0;
        while (i < times) : (i += 1) {
            var cur = try self.makeSnapshot();
            const popped = self.history.popUndo(cur) catch |err| {
                cur.deinit();
                return err;
            };
            if (popped) |snap| {
                self.restoreSnapshot(snap);
                did_any = true;
            } else {
                cur.deinit();
                break;
            }
        }
        if (did_any) self.setMessage("Undo", .{}) else self.setMessage("Already at oldest change", .{});
    }

    pub fn redo(self: *Editor, count_in: usize) !void {
        const times = @max(1, count_in);
        var did_any = false;
        var i: usize = 0;
        while (i < times) : (i += 1) {
            var cur = try self.makeSnapshot();
            const popped = self.history.popRedo(cur) catch |err| {
                cur.deinit();
                return err;
            };
            if (popped) |snap| {
                self.restoreSnapshot(snap);
                did_any = true;
            } else {
                cur.deinit();
                break;
            }
        }
        if (did_any) self.setMessage("Redo", .{}) else self.setMessage("Already at newest change", .{});
    }

    // ------------------------------------------------------------------
    // Cursor helpers
    // ------------------------------------------------------------------

    fn snapBoundary(line: []const u8, col: usize) usize {
        if (col == 0 or col >= line.len) return @min(col, line.len);
        if ((line[col] & 0xC0) != 0x80) return col;
        var start = col;
        var steps: usize = 0;
        while (start > 0 and steps < 4 and (line[start] & 0xC0) == 0x80) : (steps += 1) start -= 1;
        const d = unicode.decodeAt(line, start);
        if (d.valid and start + @as(usize, d.len) > col) return start;
        return col;
    }

    fn clampColForRow(self: *Editor, row: usize, col: usize, allow_end: bool) usize {
        const line = self.buffer.line(row);
        var c = @min(col, line.len);
        c = snapBoundary(line, c);
        if (!allow_end) {
            const maxc = unicode.lastCharStart(line);
            if (c > maxc) c = maxc;
        }
        return c;
    }

    fn clampNormalCol(self: *Editor) void {
        if (self.cursor_row >= self.buffer.lineCount()) self.cursor_row = self.buffer.lineCount() - 1;
        const allow_end = self.mode == .insert;
        self.cursor_col = self.clampColForRow(self.cursor_row, self.cursor_col, allow_end);
    }

    fn clampNormal(self: *Editor) void {
        if (self.cursor_row >= self.buffer.lineCount()) self.cursor_row = self.buffer.lineCount() - 1;
        self.cursor_col = self.clampColForRow(self.cursor_row, self.cursor_col, false);
    }

    fn clampCurrent(self: *Editor) void {
        if (self.mode == .insert) {
            self.clampNormalCol();
        } else {
            self.clampNormal();
        }
    }

    pub fn currentLine(self: *const Editor) []const u8 {
        return self.buffer.line(self.cursor_row);
    }

    fn wantColValue(self: *const Editor) usize {
        return self.want_col orelse unicode.displayCol(self.currentLine(), self.cursor_col, self.tabstop);
    }

    fn resetPending(self: *Editor) void {
        self.count = 0;
        self.pending_op = .none;
        self.op_count = 1;
        self.pending_g = false;
        self.pending_target = .none;
    }

    fn effCount(self: *const Editor) usize {
        return if (self.count == 0) 1 else self.count;
    }

    fn accumulateCount(self: *Editor, digit: u8) bool {
        if (digit == '0' and self.count == 0) return false;
        if (digit < '0' or digit > '9') return false;
        const next = self.count *| 10 +| (digit - '0');
        self.count = @min(next, COUNT_LIMIT);
        return true;
    }

    // ------------------------------------------------------------------
    // Word motions and plain motions
    // ------------------------------------------------------------------

    fn prevCodepointPos(self: *const Editor, row: usize, col: usize) ?Pos {
        var r = row;
        var c = col;
        while (true) {
            const line = self.buffer.line(r);
            if (c > 0) {
                return .{ .row = r, .col = unicode.prevBoundary(line, c) };
            }
            if (r == 0) return null;
            r -= 1;
            c = self.buffer.line(r).len;
        }
    }

    fn nextCodepointPos(self: *const Editor, row: usize, col: usize) ?Pos {
        var r = row;
        var c = unicode.nextBoundary(self.buffer.line(r), col);
        while (true) {
            const line = self.buffer.line(r);
            if (c < line.len) return .{ .row = r, .col = c };
            if (r + 1 >= self.buffer.lineCount()) return null;
            r += 1;
            c = 0;
            if (self.buffer.line(r).len == 0) return .{ .row = r, .col = 0 };
        }
    }

    fn wordForwardPos(self: *const Editor, start: Pos, count: usize, big: bool) Pos {
        var row = start.row;
        var col = start.col;
        var it: usize = 0;
        while (it < count) : (it += 1) {
            var line = self.buffer.line(row);
            if (line.len == 0) {
                if (row + 1 >= self.buffer.lineCount()) break;
                row += 1;
                line = self.buffer.line(row);
                if (line.len == 0) {
                    col = 0;
                } else {
                    const fnb = unicode.firstNonBlank(line);
                    col = if (fnb < line.len) fnb else unicode.lastCharStart(line);
                }
                continue;
            }
            var pos = col;
            if (pos >= line.len) pos = unicode.lastCharStart(line);
            const c0 = unicode.classAt(line, pos, big).?;
            if (c0 != 0) {
                while (pos < line.len and unicode.classAt(line, pos, big).? == c0) {
                    pos = unicode.nextBoundary(line, pos);
                }
            }
            // Skip whitespace, crossing line breaks, stopping at the next word
            // or at an empty line (which counts as a word stop like in Vim).
            while (true) {
                line = self.buffer.line(row);
                if (pos < line.len) {
                    if (unicode.classAt(line, pos, big).? != 0) break;
                    pos = unicode.nextBoundary(line, pos);
                    continue;
                }
                if (row + 1 >= self.buffer.lineCount()) {
                    const lr = self.buffer.lineCount() - 1;
                    const ll = self.buffer.line(lr);
                    return .{ .row = lr, .col = if (ll.len == 0) 0 else unicode.lastCharStart(ll) };
                }
                row += 1;
                line = self.buffer.line(row);
                if (line.len == 0) {
                    pos = 0;
                    break;
                }
                pos = 0;
            }
            col = pos;
        }
        const fl = self.buffer.line(row);
        if (fl.len == 0) return .{ .row = row, .col = 0 };
        return .{ .row = row, .col = @min(col, unicode.lastCharStart(fl)) };
    }

    fn wordBackwardPos(self: *const Editor, start: Pos, count: usize, big: bool) Pos {
        var cur_row = start.row;
        var cur_col = start.col;
        var it: usize = 0;
        while (it < count) : (it += 1) {
            var p = self.prevCodepointPos(cur_row, cur_col) orelse {
                cur_row = 0;
                cur_col = 0;
                break;
            };
            var cls = unicode.classAt(self.buffer.line(p.row), p.col, big).?;
            while (cls == 0) {
                if (self.prevCodepointPos(p.row, p.col)) |pp| {
                    p = pp;
                    cls = unicode.classAt(self.buffer.line(p.row), p.col, big).?;
                } else {
                    break;
                }
            }
            if (cls != 0) {
                while (true) {
                    const pp = self.prevCodepointPos(p.row, p.col) orelse break;
                    const pc = unicode.classAt(self.buffer.line(pp.row), pp.col, big).?;
                    if (pc == cls) p = pp else break;
                }
            }
            cur_row = p.row;
            cur_col = p.col;
        }
        const line = self.buffer.line(cur_row);
        if (line.len == 0) return .{ .row = cur_row, .col = 0 };
        return .{ .row = cur_row, .col = @min(cur_col, unicode.lastCharStart(line)) };
    }

    fn wordEndPos(self: *const Editor, start: Pos, count: usize, big: bool) Pos {
        var r = start.row;
        var c = start.col;
        var it: usize = 0;
        while (it < count) : (it += 1) {
            var p = self.nextCodepointPos(r, c) orelse {
                const lr = self.buffer.lineCount() - 1;
                const ll = self.buffer.line(lr);
                return .{ .row = lr, .col = if (ll.len == 0) 0 else unicode.lastCharStart(ll) };
            };
            // Skip whitespace (including line breaks) to the next word.
            while (true) {
                const line = self.buffer.line(p.row);
                if (line.len == 0) {
                    if (self.nextCodepointPos(p.row, p.col)) |np| {
                        p = np;
                        continue;
                    } else {
                        return .{ .row = self.buffer.lineCount() - 1, .col = 0 };
                    }
                }
                const cls = unicode.classAt(line, p.col, big).?;
                if (cls != 0) break;
                if (self.nextCodepointPos(p.row, p.col)) |np| {
                    p = np;
                } else {
                    return .{ .row = p.row, .col = unicode.lastCharStart(line) };
                }
            }
            const line0 = self.buffer.line(p.row);
            const cls = unicode.classAt(line0, p.col, big).?;
            while (true) {
                const np = self.nextCodepointPos(p.row, p.col) orelse break;
                if (np.row != p.row) break;
                if (unicode.classAt(self.buffer.line(np.row), np.col, big).? != cls) break;
                p = np;
            }
            r = p.row;
            c = p.col;
        }
        return .{ .row = r, .col = c };
    }

    fn verticalTarget(self: *const Editor, want: usize, delta: isize, allow_end: bool) Pos {
        const maxr: isize = @intCast(self.buffer.lineCount() - 1);
        var tr: isize = @as(isize, @intCast(self.cursor_row)) + delta;
        if (tr < 0) tr = 0;
        if (tr > maxr) tr = maxr;
        const row: usize = @intCast(tr);
        const line = self.buffer.line(row);
        const col = unicode.byteForDisplayCol(line, want, self.tabstop, allow_end);
        return .{ .row = row, .col = @min(col, line.len) };
    }

    fn computeMotion(self: *const Editor, m: Motion, count_in: usize, count_given: bool, allow_end: bool) Pos {
        const n = @max(1, count_in);
        const line = self.currentLine();
        const page_step: isize = @intCast(if (self.page_rows > 1) self.page_rows - 1 else 1);
        const half_step: isize = @intCast(@max(1, self.page_rows / 2));
        const n_isize: isize = @intCast(n);
        switch (m) {
            .left => {
                var c = self.cursor_col;
                var i: usize = 0;
                while (i < n and c > 0) : (i += 1) c = unicode.prevBoundary(line, c);
                return .{ .row = self.cursor_row, .col = c };
            },
            .right => {
                var c = self.cursor_col;
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    const nc = unicode.nextBoundary(line, c);
                    if (nc == c) break;
                    c = nc;
                }
                return .{ .row = self.cursor_row, .col = c };
            },
            .down => return self.verticalTarget(self.wantColValue(), n_isize, allow_end),
            .up => return self.verticalTarget(self.wantColValue(), -n_isize, allow_end),
            .page_down => return self.verticalTarget(self.wantColValue(), page_step * n_isize, allow_end),
            .page_up => return self.verticalTarget(self.wantColValue(), -page_step * n_isize, allow_end),
            .half_down => return self.verticalTarget(self.wantColValue(), half_step * n_isize, allow_end),
            .half_up => return self.verticalTarget(self.wantColValue(), -half_step * n_isize, allow_end),
            .line_start => return .{ .row = self.cursor_row, .col = 0 },
            .line_first_nonblank => return .{ .row = self.cursor_row, .col = unicode.firstNonBlank(line) },
            .line_end => {
                const tr = @min(self.buffer.lineCount() - 1, self.cursor_row + n - 1);
                const tl = self.buffer.line(tr);
                return .{ .row = tr, .col = if (allow_end) tl.len else unicode.lastCharStart(tl) };
            },
            .word_forward => return self.wordForwardPos(.{ .row = self.cursor_row, .col = self.cursor_col }, n, false),
            .big_word_forward => return self.wordForwardPos(.{ .row = self.cursor_row, .col = self.cursor_col }, n, true),
            .word_backward => return self.wordBackwardPos(.{ .row = self.cursor_row, .col = self.cursor_col }, n, false),
            .big_word_backward => return self.wordBackwardPos(.{ .row = self.cursor_row, .col = self.cursor_col }, n, true),
            .word_end => return self.wordEndPos(.{ .row = self.cursor_row, .col = self.cursor_col }, n, false),
            .big_word_end => return self.wordEndPos(.{ .row = self.cursor_row, .col = self.cursor_col }, n, true),
            .goto_first => {
                const tr = if (count_given) @min(self.buffer.lineCount() - 1, n - 1) else 0;
                return .{ .row = tr, .col = unicode.firstNonBlank(self.buffer.line(tr)) };
            },
            .goto_last => {
                const tr = if (count_given) @min(self.buffer.lineCount() - 1, n - 1) else self.buffer.lineCount() - 1;
                return .{ .row = tr, .col = unicode.firstNonBlank(self.buffer.line(tr)) };
            },
        }
    }

    fn isVerticalMotion(m: Motion) bool {
        return switch (m) {
            .down, .up, .page_down, .page_up, .half_down, .half_up => true,
            else => false,
        };
    }

    fn isLinewiseMotion(m: Motion) bool {
        return switch (m) {
            .down, .up, .page_down, .page_up, .half_down, .half_up, .goto_first, .goto_last => true,
            else => false,
        };
    }

    fn executePlainMotion(self: *Editor, m: Motion, count_in: usize, count_given: bool) void {
        const allow_end = self.mode == .insert;
        const vertical = isVerticalMotion(m);
        if (vertical and self.want_col == null) {
            self.want_col = self.wantColValue();
        }
        const target = self.computeMotion(m, count_in, count_given, allow_end);
        self.cursor_row = clampUsize(target.row, 0, self.buffer.lineCount() - 1);
        self.cursor_col = self.clampColForRow(self.cursor_row, target.col, allow_end);
        if (!vertical) self.want_col = null;
    }

    fn gotoLine(self: *Editor, row_in: usize) void {
        self.cursor_row = clampUsize(row_in, 0, self.buffer.lineCount() - 1);
        self.cursor_col = unicode.firstNonBlankCursor(self.currentLine());
        self.want_col = null;
    }

    // ------------------------------------------------------------------
    // Find character motions
    // ------------------------------------------------------------------

    const FindResult = struct {
        pos: Pos,
        op_end: Pos, // inclusive endpoint for operator-pending motions
        op_backwards: bool,
    };

    fn findOnLine(self: *const Editor, kind: FindKind, target_cp: u21, count_in: usize) ?FindResult {
        const line = self.currentLine();
        const n = @max(1, count_in);
        const forward = kind == .f or kind == .t;
        var found: ?usize = null;
        if (forward) {
            var pos = unicode.nextBoundary(line, self.cursor_col);
            var seen: usize = 0;
            while (pos < line.len) {
                const d = unicode.decodeAt(line, pos);
                const cp = if (d.valid) d.cp else unicode.replacement;
                if (cp == target_cp) {
                    seen += 1;
                    if (seen == n) {
                        found = pos;
                        break;
                    }
                }
                const np = unicode.nextBoundary(line, pos);
                if (np == pos) break;
                pos = np;
            }
        } else {
            var pos = self.cursor_col;
            var seen: usize = 0;
            while (pos > 0) {
                pos = unicode.prevBoundary(line, pos);
                const d = unicode.decodeAt(line, pos);
                const cp = if (d.valid) d.cp else unicode.replacement;
                if (cp == target_cp) {
                    seen += 1;
                    if (seen == n) {
                        found = pos;
                        break;
                    }
                }
            }
        }
        const fpos = found orelse return null;
        const row = self.cursor_row;
        switch (kind) {
            .f => {
                const p = Pos{ .row = row, .col = fpos };
                return .{ .pos = p, .op_end = p, .op_backwards = false };
            },
            .t => {
                const before = unicode.prevBoundary(line, fpos);
                const p = if (before <= self.cursor_col) Pos{ .row = row, .col = self.cursor_col } else Pos{ .row = row, .col = before };
                return .{ .pos = p, .op_end = p, .op_backwards = false };
            },
            .F => {
                const p = Pos{ .row = row, .col = fpos };
                return .{ .pos = p, .op_end = p, .op_backwards = true };
            },
            .T => {
                const after = unicode.nextBoundary(line, fpos);
                const p = if (after >= self.cursor_col) Pos{ .row = row, .col = self.cursor_col } else Pos{ .row = row, .col = after };
                return .{ .pos = p, .op_end = p, .op_backwards = true };
            },
        }
    }

    fn executeFind(self: *Editor, kind: FindKind, cp: u21, count_in: usize) !void {
        self.last_find = .{ .kind = kind, .cp = cp };
        const res = self.findOnLine(kind, cp, count_in) orelse return;
        self.cursor_row = res.pos.row;
        self.cursor_col = self.clampColForRow(res.pos.row, res.pos.col, false);
        self.want_col = null;
    }

    fn repeatFindPlain(self: *Editor, opposite: bool, count_in: usize) void {
        const spec = self.last_find orelse return;
        const kind = if (opposite) spec.kind.reversed() else spec.kind;
        if (self.findOnLine(kind, spec.cp, count_in)) |res| {
            self.cursor_row = res.pos.row;
            self.cursor_col = self.clampColForRow(res.pos.row, res.pos.col, false);
            self.want_col = null;
        }
    }

    // ------------------------------------------------------------------
    // Registers, ranges and text mutations
    // ------------------------------------------------------------------

    fn setRegisterCharwise(self: *Editor, r1: usize, c1: usize, r2: usize, c2_excl: usize) !void {
        self.register.clear(self.alloc);
        self.register.linewise = false;
        if (r1 == r2) {
            try self.register.appendCopy(self.alloc, self.buffer.line(r1)[c1..c2_excl]);
            return;
        }
        try self.register.appendCopy(self.alloc, self.buffer.line(r1)[c1..]);
        var r = r1 + 1;
        while (r < r2) : (r += 1) {
            try self.register.appendCopy(self.alloc, self.buffer.line(r));
        }
        try self.register.appendCopy(self.alloc, self.buffer.line(r2)[0..c2_excl]);
    }

    fn setRegisterLinewise(self: *Editor, start_row: usize, end_row_excl: usize) !void {
        self.register.clear(self.alloc);
        self.register.linewise = true;
        var r = start_row;
        while (r < end_row_excl) : (r += 1) {
            try self.register.appendCopy(self.alloc, self.buffer.line(r));
        }
    }

    const CharRange = struct {
        start: Pos,
        end: Pos, // exclusive; end.col may equal line.len; for multi-line end.col may be 0
    };

    fn deleteCharRange(self: *Editor, range: CharRange) !void {
        try self.buffer.deleteCharRange(range.start.row, range.start.col, range.end.row, range.end.col);
    }

    /// Delete complete lines [start_row, end_row_excl), leaving one empty line
    /// when the whole buffer is removed.
    fn deleteLinesKeepOne(self: *Editor, start_row: usize, end_row_excl: usize) void {
        var count = end_row_excl - start_row;
        while (count > 0) : (count -= 1) {
            self.buffer.removeLineKeepOne(start_row);
        }
    }

    fn linewiseOperator(self: *Editor, op: Operator, start_row_in: usize, end_row_excl_in: usize) !void {
        const total = self.buffer.lineCount();
        const start = clampUsize(start_row_in, 0, total - 1);
        const end = clampUsize(end_row_excl_in, start + 1, total);
        const n = end - start;
        switch (op) {
            .yank => {
                try self.setRegisterLinewise(start, end);
                self.setMessage("{d} line{s} yanked", .{ n, if (n == 1) "" else "s" });
            },
            .delete => {
                try self.recordUndo();
                try self.setRegisterLinewise(start, end);
                self.deleteLinesKeepOne(start, end);
                self.cursor_row = @min(start, self.buffer.lineCount() - 1);
                self.cursor_col = unicode.firstNonBlankCursor(self.currentLine());
                self.want_col = null;
                self.markChanged();
                self.setMessage("{d} line{s} deleted", .{ n, if (n == 1) "" else "s" });
            },
            .change => {
                try self.captureInsertSession();
                try self.ensureInsertUndo();
                try self.setRegisterLinewise(start, end);
                // Replace a multi-line block with one empty line, or just
                // clear the line for a single-line change.
                var remove_n = n - 1;
                while (remove_n > 0) : (remove_n -= 1) {
                    var removed = self.buffer.removeLine(start + 1);
                    removed.deinit(self.alloc);
                }
                self.buffer.lineMut(start).bytes.clearRetainingCapacity();
                self.cursor_row = start;
                self.cursor_col = 0;
                self.want_col = null;
                self.markChanged();
                self.mode = .insert;
                self.clearMessage();
            },
            .indent, .outdent => {
                try self.recordUndoIndent(start, end, op == .outdent);
            },
            .none => {},
        }
    }

    /// Apply one level of indentation/outdent to rows [start, end).  Rows are
    /// modified in place only after the undo snapshot has been recorded by the
    /// caller (this helper itself does not push undo).
    fn indentRows(self: *Editor, start: usize, end: usize, outdent: bool) !bool {
        const width = self.tabstop;
        var changed_any = false;
        var spaces: [MAX_TABSTOP]u8 = @splat(' ');
        var r = start;
        while (r < end) : (r += 1) {
            const line_ref = self.buffer.lineMut(r);
            const old_len = line_ref.bytes.items.len;
            if (!outdent) {
                if (old_len == 0) continue;
                try line_ref.bytes.insertSlice(self.alloc, 0, spaces[0..width]);
                if (r == self.cursor_row) self.cursor_col += width;
                changed_any = true;
            } else {
                var remove: usize = 0;
                if (old_len > 0 and line_ref.bytes.items[0] == '\t') {
                    remove = 1;
                } else {
                    while (remove < width and remove < old_len and line_ref.bytes.items[remove] == ' ') : (remove += 1) {}
                }
                if (remove == 0) continue;
                line_ref.bytes.replaceRangeAssumeCapacity(0, remove, &.{});
                if (r == self.cursor_row) {
                    self.cursor_col = if (self.cursor_col > remove) self.cursor_col - remove else 0;
                }
                changed_any = true;
            }
        }
        return changed_any;
    }

    fn recordUndoIndent(self: *Editor, start: usize, end: usize, outdent: bool) !void {
        var snap = try self.makeSnapshot();
        const saved_cursor_col = self.cursor_col;
        const changed = self.indentRows(start, end, outdent) catch |err| {
            self.cursor_col = saved_cursor_col;
            snap.deinit();
            return err;
        };
        if (!changed) {
            self.cursor_col = saved_cursor_col;
            snap.deinit();
            return;
        }
        try self.history.pushUndo(snap);
        self.markChanged();
        if (self.cursor_row < self.buffer.lineCount()) {
            self.cursor_col = self.clampColForRow(self.cursor_row, self.cursor_col, false);
        }
        self.want_col = null;
        self.clearMessage();
    }

    /// Execute a linewise operator at the cursor (dd/yy/cc/>>/<< or motion).
    fn applyLinewiseOperator(self: *Editor, op: Operator, start_row: usize, end_row_excl: usize) !void {
        if (op == .indent or op == .outdent) {
            try self.recordUndoIndent(start_row, end_row_excl, op == .outdent);
            return;
        }
        try self.linewiseOperator(op, start_row, end_row_excl);
    }

    const CharOpMode = enum { delete, yank, change };

    fn applyCharwiseOperator(self: *Editor, op: CharOpMode, range_in: CharRange) !void {
        var range = range_in;
        if (range.end.row < range.start.row or (range.end.row == range.start.row and range.end.col <= range.start.col)) return;
        // Clamp against current buffer.
        range.start.row = @min(range.start.row, self.buffer.lineCount() - 1);
        range.start.col = @min(range.start.col, self.buffer.line(range.start.row).len);
        range.end.row = @min(range.end.row, self.buffer.lineCount() - 1);
        range.end.col = @min(range.end.col, self.buffer.line(range.end.row).len);
        if (range.end.row == range.start.row and range.end.col <= range.start.col) return;

        switch (op) {
            .yank => {
                try self.setRegisterCharwise(range.start.row, range.start.col, range.end.row, range.end.col);
                self.cursor_row = range.start.row;
                self.cursor_col = self.clampColForRow(range.start.row, range.start.col, false);
                self.want_col = null;
            },
            .delete => {
                try self.recordUndo();
                try self.setRegisterCharwise(range.start.row, range.start.col, range.end.row, range.end.col);
                try self.deleteCharRange(range);
                self.cursor_row = @min(range.start.row, self.buffer.lineCount() - 1);
                self.cursor_col = self.clampColForRow(self.cursor_row, range.start.col, false);
                self.want_col = null;
                self.markChanged();
            },
            .change => {
                try self.captureInsertSession();
                try self.ensureInsertUndo();
                try self.setRegisterCharwise(range.start.row, range.start.col, range.end.row, range.end.col);
                try self.deleteCharRange(range);
                self.cursor_row = @min(range.start.row, self.buffer.lineCount() - 1);
                self.cursor_col = self.clampColForRow(self.cursor_row, range.start.col, true);
                self.want_col = null;
                self.markChanged();
                self.mode = .insert;
                self.clearMessage();
            },
        }
    }

    fn inclusiveEndExcl(self: *const Editor, p: Pos) Pos {
        const line = self.buffer.line(p.row);
        return .{ .row = p.row, .col = unicode.nextBoundary(line, @min(p.col, line.len)) };
    }

    fn charForwardRange(self: *const Editor, end_excl: Pos) ?CharRange {
        const start = Pos{ .row = self.cursor_row, .col = self.cursor_col };
        if (!posLess(start, end_excl)) return null;
        return .{ .start = start, .end = end_excl };
    }

    fn charBackwardRange(self: *const Editor, start: Pos) ?CharRange {
        const end = Pos{ .row = self.cursor_row, .col = self.cursor_col };
        if (!posLess(start, end)) return null;
        return .{ .start = start, .end = end };
    }

    fn linewiseTargetRow(self: *const Editor, m: Motion, count_in: usize, count_given: bool) usize {
        const n = @max(1, count_in);
        const last = self.buffer.lineCount() - 1;
        const page_step = if (self.page_rows > 1) self.page_rows - 1 else 1;
        const half = @max(1, self.page_rows / 2);
        return switch (m) {
            .down => @min(last, self.cursor_row + n),
            .up => self.cursor_row -| n,
            .page_down => @min(last, self.cursor_row + page_step * n),
            .page_up => self.cursor_row -| page_step * n,
            .half_down => @min(last, self.cursor_row + half * n),
            .half_up => self.cursor_row -| half * n,
            .goto_last => if (count_given) @min(last, n - 1) else last,
            .goto_first => if (count_given) @min(last, n - 1) else 0,
            else => self.cursor_row,
        };
    }

    fn executeCharOperator(self: *Editor, op: CharOpMode, m: Motion, count_in: usize, count_given: bool) !void {
        const n = @max(1, count_in);
        const allow_end = false;
        switch (m) {
            .down, .up, .page_down, .page_up, .half_down, .half_up, .goto_first, .goto_last => {
                const target_row = self.linewiseTargetRow(m, n, count_given);
                const top = @min(self.cursor_row, target_row);
                const bottom = @max(self.cursor_row, target_row);
                if (op == .delete) {
                    try self.linewiseOperator(.delete, top, bottom + 1);
                } else if (op == .yank) {
                    try self.linewiseOperator(.yank, top, bottom + 1);
                } else {
                    try self.linewiseOperator(.change, top, bottom + 1);
                }
            },
            .line_end => {
                const p = self.computeMotion(m, n, count_given, allow_end);
                const end_excl = self.inclusiveEndExcl(p);
                try self.applyCharwiseOperator(op, self.charForwardRange(end_excl) orelse return);
            },
            .word_forward, .big_word_forward => {
                const big = m == .big_word_forward;
                if (op == .change and unicode.classAt(self.currentLine(), self.cursor_col, big) != 0) {
                    const dest = self.wordEndPos(.{ .row = self.cursor_row, .col = self.cursor_col }, n, big);
                    const end_excl = self.inclusiveEndExcl(dest);
                    try self.applyCharwiseOperator(op, self.charForwardRange(end_excl) orelse return);
                    return;
                }
                const dest = self.wordForwardPos(.{ .row = self.cursor_row, .col = self.cursor_col }, n, big);
                var end_pos = dest;
                if (end_pos.row > self.cursor_row and end_pos.col == 0) {
                    // Vim's dw does not join lines when the motion lands in
                    // column 0 of a following line.
                    end_pos = .{ .row = dest.row - 1, .col = self.buffer.line(dest.row - 1).len };
                }
                try self.applyCharwiseOperator(op, self.charForwardRange(end_pos) orelse return);
            },
            .word_backward, .big_word_backward => {
                const big = m == .big_word_backward;
                const dest = self.wordBackwardPos(.{ .row = self.cursor_row, .col = self.cursor_col }, n, big);
                try self.applyCharwiseOperator(op, self.charBackwardRange(dest) orelse return);
            },
            .word_end, .big_word_end => {
                const big = m == .big_word_end;
                const dest = self.wordEndPos(.{ .row = self.cursor_row, .col = self.cursor_col }, n, big);
                const end_excl = self.inclusiveEndExcl(dest);
                try self.applyCharwiseOperator(op, self.charForwardRange(end_excl) orelse return);
            },
            .left, .line_start, .line_first_nonblank => {
                const dest = self.computeMotion(m, n, count_given, allow_end);
                try self.applyCharwiseOperator(op, self.charBackwardRange(dest) orelse return);
            },
            .right => {
                const dest = self.computeMotion(m, n, count_given, allow_end);
                try self.applyCharwiseOperator(op, self.charForwardRange(dest) orelse return);
            },
        }
    }

    fn executeFindOperator(self: *Editor, op: CharOpMode, kind: FindKind, cp: u21, count_in: usize) !void {
        self.last_find = .{ .kind = kind, .cp = cp };
        const res = self.findOnLine(kind, cp, count_in) orelse return;
        var range: ?CharRange = null;
        if (!res.op_backwards) {
            // dfx / dtx: from cursor through the inclusive endpoint.
            const end_excl = self.inclusiveEndExcl(res.op_end);
            range = self.charForwardRange(end_excl);
        } else {
            // dFx / dTx: from the found char (or char after it) through the
            // cursor character, inclusive.
            const start = res.op_end;
            const cur = Pos{ .row = self.cursor_row, .col = self.cursor_col };
            const cursor_end = self.inclusiveEndExcl(cur);
            if (posLess(start, cursor_end)) {
                range = .{ .start = start, .end = cursor_end };
            }
        }
        if (range) |r| try self.applyCharwiseOperator(op, r);
    }

    // ------------------------------------------------------------------
    // Paste
    // ------------------------------------------------------------------

    fn paste(self: *Editor, after: bool, count_in: usize) !void {
        if (self.register.isEmpty()) return;
        const reg_n = self.register.lines.items.len;
        const times = @max(1, @min(count_in, @max(1, COUNT_LIMIT / @max(1, reg_n))));

        if (self.register.linewise) {
            // Build all cloned register lines (count copies) before touching
            // the buffer so an allocation failure leaves it unchanged.
            const total_new = reg_n * times;
            var copies: std.ArrayList(Line) = .empty;
            defer {
                for (copies.items) |*l| l.deinit(self.alloc);
                copies.deinit(self.alloc);
            }
            try copies.ensureTotalCapacity(self.alloc, total_new);
            var rep: usize = 0;
            while (rep < times) : (rep += 1) {
                for (self.register.lines.items) |*src| {
                    const copy = try src.clone(self.alloc);
                    copies.appendAssumeCapacity(copy);
                }
            }
            try self.recordUndo();
            const insert_at = if (after) self.cursor_row + 1 else self.cursor_row;
            try self.buffer.lines.ensureTotalCapacity(self.alloc, self.buffer.lineCount() + total_new);
            var idx = insert_at;
            for (copies.items) |line_copy| {
                try self.buffer.insertLine(idx, line_copy);
                idx += 1;
            }
            copies.clearRetainingCapacity();
            self.cursor_row = insert_at;
            self.cursor_col = unicode.firstNonBlankCursor(self.currentLine());
            self.want_col = null;
            self.markChanged();
            self.setMessage("{d} line{s} pasted", .{ total_new, if (total_new == 1) "" else "s" });
            return;
        }

        // Character-wise paste: build the complete new text (prefix + the
        // register's lines repeated `times` times + suffix) and split it into
        // lines before modifying the buffer.
        if (reg_n == 1 and self.register.lines.items[0].bytes.items.len == 0) return;
        const line = self.currentLine();
        var ins_col = self.cursor_col;
        if (after and line.len > 0) ins_col = unicode.nextBoundary(line, self.cursor_col);
        const prefix = line[0..ins_col];
        const suffix = line[ins_col..];

        var reg_text_len: usize = 0;
        for (self.register.lines.items, 0..) |*rl, ri| {
            reg_text_len += rl.bytes.items.len;
            if (ri + 1 < reg_n) reg_text_len += 1;
        }
        var full: std.ArrayList(u8) = .empty;
        defer full.deinit(self.alloc);
        try full.ensureTotalCapacity(self.alloc, prefix.len + reg_text_len * times + suffix.len);
        full.appendSliceAssumeCapacity(prefix);
        var rep: usize = 0;
        while (rep < times) : (rep += 1) {
            for (self.register.lines.items, 0..) |*rl, ri| {
                full.appendSliceAssumeCapacity(rl.bytes.items);
                if (ri + 1 < reg_n) full.appendAssumeCapacity('\n');
            }
        }
        full.appendSliceAssumeCapacity(suffix);

        var new_lines: std.ArrayList(Line) = .empty;
        defer {
            for (new_lines.items) |*l| l.deinit(self.alloc);
            new_lines.deinit(self.alloc);
        }
        var start: usize = 0;
        while (true) {
            const nl = std.mem.findScalarPos(u8, full.items, start, '\n');
            const end_idx = nl orelse full.items.len;
            var ln = try Line.initCopy(self.alloc, full.items[start..end_idx]);
            errdefer ln.deinit(self.alloc);
            try new_lines.append(self.alloc, ln);
            if (nl == null) break;
            start = end_idx + 1;
        }
        const result_line_count = new_lines.items.len;

        try self.recordUndo();
        const line_idx = self.cursor_row;
        try self.buffer.lines.ensureTotalCapacity(self.alloc, self.buffer.lineCount() - 1 + result_line_count);
        self.buffer.lines.items[line_idx].deinit(self.alloc);
        self.buffer.lines.items[line_idx] = new_lines.items[0];
        new_lines.items[0] = .{};
        var insert_idx = line_idx + 1;
        for (new_lines.items[1..]) |ln| {
            try self.buffer.insertLine(insert_idx, ln);
            insert_idx += 1;
        }
        new_lines.clearRetainingCapacity();

        self.cursor_row = line_idx;
        if (reg_n == 1) {
            // Single-line register (possibly repeated): leave the cursor on
            // the last inserted character, like Vim's p/P.
            const data = self.register.lines.items[0].bytes.items;
            self.cursor_col = ins_col + data.len * (times - 1) + unicode.lastCharStart(data);
        } else {
            self.cursor_col = ins_col;
        }
        self.clampNormal();
        self.want_col = null;
        self.markChanged();
        self.setMessage("{d} line{s} pasted", .{ result_line_count, if (result_line_count == 1) "" else "s" });
    }

    // ------------------------------------------------------------------
    // Normal mode editing commands
    // ------------------------------------------------------------------

    fn deleteCharsAtCursor(self: *Editor, count_in: usize) !void {
        const line = self.currentLine();
        if (line.len == 0) return;
        var end = self.cursor_col;
        var i: usize = 0;
        while (i < count_in and end < line.len) : (i += 1) end = unicode.nextBoundary(line, end);
        if (end <= self.cursor_col) return;
        try self.recordUndo();
        try self.setRegisterCharwise(self.cursor_row, self.cursor_col, self.cursor_row, end);
        self.buffer.deleteBytes(self.cursor_row, self.cursor_col, end - self.cursor_col);
        self.cursor_col = self.clampColForRow(self.cursor_row, self.cursor_col, false);
        self.want_col = null;
        self.markChanged();
    }

    fn deleteCharsBeforeCursor(self: *Editor, count_in: usize) !void {
        if (self.cursor_col == 0) return;
        const line = self.currentLine();
        var start = self.cursor_col;
        var i: usize = 0;
        while (i < count_in and start > 0) : (i += 1) start = unicode.prevBoundary(line, start);
        if (start >= self.cursor_col) return;
        try self.recordUndo();
        try self.setRegisterCharwise(self.cursor_row, start, self.cursor_row, self.cursor_col);
        self.buffer.deleteBytes(self.cursor_row, start, self.cursor_col - start);
        self.cursor_col = self.clampColForRow(self.cursor_row, start, false);
        self.want_col = null;
        self.markChanged();
    }

    fn deleteToEndOfLine(self: *Editor, count_in: usize) !void {
        // D with a count behaves like d{count}$ (operates through the end of
        // the count-th line), keeping the register and undo handling shared.
        try self.executeCharOperator(.delete, .line_end, count_in, true);
    }

    fn replaceChars(self: *Editor, cp: u21, count_in: usize) !void {
        const line = self.currentLine();
        var end = self.cursor_col;
        var i: usize = 0;
        while (i < count_in and end < line.len) : (i += 1) end = unicode.nextBoundary(line, end);
        if (end <= self.cursor_col) return;
        // Vim refuses a replacement that runs past the end of the line.
        if (end >= line.len and line.len > 0) {
            var probe = self.cursor_col;
            var j: usize = 0;
            while (j < count_in and probe < line.len) : (j += 1) probe = unicode.nextBoundary(line, probe);
            if (j < count_in) {
                self.setError("Not enough characters to replace", .{});
                return;
            }
        }
        var enc_buf: [4]u8 = undefined;
        const enc = unicode.encodeUtf8(cp, &enc_buf);
        var replacement: std.ArrayList(u8) = .empty;
        defer replacement.deinit(self.alloc);
        try replacement.ensureTotalCapacity(self.alloc, enc.len * count_in);
        var k: usize = 0;
        while (k < count_in) : (k += 1) replacement.appendSliceAssumeCapacity(enc);
        try self.recordUndo();
        const line_ref = self.buffer.lineMut(self.cursor_row);
        try line_ref.bytes.replaceRange(self.alloc, self.cursor_col, end - self.cursor_col, replacement.items);
        self.cursor_col = self.cursor_col + enc.len * (count_in - 1);
        self.cursor_col = self.clampColForRow(self.cursor_row, self.cursor_col, false);
        self.want_col = null;
        self.markChanged();
    }

    fn toggleCase(self: *Editor, count_in: usize) !void {
        const line = self.currentLine();
        if (line.len == 0) return;
        var end = self.cursor_col;
        var i: usize = 0;
        while (i < count_in and end < line.len) : (i += 1) end = unicode.nextBoundary(line, end);
        if (end <= self.cursor_col) return;
        var changed = false;
        for (line[self.cursor_col..end]) |b| {
            if ((b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z')) {
                changed = true;
                break;
            }
        }
        if (!changed) {
            self.cursor_col = self.clampColForRow(self.cursor_row, end, false);
            self.want_col = null;
            return;
        }
        try self.recordUndo();
        const line_ref = self.buffer.lineMut(self.cursor_row);
        for (line_ref.bytes.items[self.cursor_col..end]) |*b| {
            if (b.* >= 'a' and b.* <= 'z') {
                b.* = b.* - 'a' + 'A';
            } else if (b.* >= 'A' and b.* <= 'Z') {
                b.* = b.* - 'A' + 'a';
            }
        }
        self.cursor_col = self.clampColForRow(self.cursor_row, end, false);
        self.want_col = null;
        self.markChanged();
    }

    fn joinLines(self: *Editor, count_lines: usize) !void {
        const total = self.buffer.lineCount();
        if (self.cursor_row + 1 >= total) {
            self.setMessage("No lines to join", .{});
            return;
        }
        const joins = @max(1, count_lines - 1);
        var did = false;
        var snap = try self.makeSnapshot();
        errdefer snap.deinit();
        var done: usize = 0;
        while (done < joins and self.cursor_row + 1 < total) : (done += 1) {
            const row = self.cursor_row;
            const cur = self.buffer.line(row);
            const next_raw = self.buffer.line(row + 1);
            const next = std.mem.trimStart(u8, next_raw, " \t");
            var need_space = false;
            if (cur.len > 0 and next.len > 0) {
                const last = cur[cur.len - 1];
                if (last != ' ' and last != '\t') need_space = true;
            }
            const old_len = cur.len;
            if (need_space) {
                try self.buffer.lines.items[row].bytes.append(self.alloc, ' ');
            }
            if (next.len != next_raw.len) {
                const next_line_ref = self.buffer.lineMut(row + 1);
                next_line_ref.bytes.replaceRangeAssumeCapacity(0, next_raw.len - next.len, &.{});
            }
            _ = try self.buffer.joinWithNext(row);
            self.cursor_row = row;
            self.cursor_col = @min(old_len, self.buffer.line(row).len);
            did = true;
        }
        if (did) {
            try self.history.pushUndo(snap);
            self.cursor_col = self.clampColForRow(self.cursor_row, self.cursor_col, false);
            self.want_col = null;
            self.markChanged();
            self.clearMessage();
        } else {
            snap.deinit();
        }
    }

    // ------------------------------------------------------------------
    // Insert mode entry and handling
    // ------------------------------------------------------------------

    fn enterInsertAt(self: *Editor, col: usize) !void {
        try self.captureInsertSession();
        self.mode = .insert;
        self.cursor_col = col;
        self.want_col = null;
        self.resetPending();
        self.clearMessage();
    }

    fn openLine(self: *Editor, below: bool) !void {
        try self.captureInsertSession();
        try self.ensureInsertUndo();
        const row = self.cursor_row;
        const insert_row = if (below) row + 1 else row;
        try self.buffer.insertLineCopy(insert_row, "");
        self.cursor_row = insert_row;
        self.cursor_col = 0;
        self.want_col = null;
        self.markChanged();
        self.mode = .insert;
        self.clearMessage();
    }

    fn changeToEndOfLine(self: *Editor) !void {
        try self.captureInsertSession();
        const line = self.currentLine();
        if (self.cursor_col < line.len) {
            try self.ensureInsertUndo();
            try self.setRegisterCharwise(self.cursor_row, self.cursor_col, self.cursor_row, line.len);
            self.buffer.deleteBytes(self.cursor_row, self.cursor_col, line.len - self.cursor_col);
            self.markChanged();
        }
        self.want_col = null;
        self.mode = .insert;
        self.clearMessage();
    }

    fn substituteChars(self: *Editor, count_in: usize) !void {
        try self.captureInsertSession();
        const line = self.currentLine();
        var end = self.cursor_col;
        var i: usize = 0;
        while (i < count_in and end < line.len) : (i += 1) end = unicode.nextBoundary(line, end);
        if (end > self.cursor_col) {
            try self.ensureInsertUndo();
            try self.setRegisterCharwise(self.cursor_row, self.cursor_col, self.cursor_row, end);
            self.buffer.deleteBytes(self.cursor_row, self.cursor_col, end - self.cursor_col);
            self.markChanged();
        }
        self.want_col = null;
        self.mode = .insert;
        self.clearMessage();
    }

    fn insertNewline(self: *Editor) !void {
        try self.ensureInsertUndo();
        try self.buffer.splitLine(self.cursor_row, self.cursor_col);
        self.cursor_row += 1;
        self.cursor_col = 0;
        self.want_col = null;
        self.markChanged();
    }

    fn insertBackspace(self: *Editor) !void {
        if (self.cursor_col > 0) {
            try self.ensureInsertUndo();
            const line = self.currentLine();
            const start = unicode.prevBoundary(line, self.cursor_col);
            self.buffer.deleteBytes(self.cursor_row, start, self.cursor_col - start);
            self.cursor_col = start;
            self.want_col = null;
            self.markChanged();
            return;
        }
        if (self.cursor_row > 0) {
            try self.ensureInsertUndo();
            const prev_len = self.buffer.line(self.cursor_row - 1).len;
            _ = try self.buffer.joinWithNext(self.cursor_row - 1);
            self.cursor_row -= 1;
            self.cursor_col = prev_len;
            self.want_col = null;
            self.markChanged();
        }
    }

    fn insertDelete(self: *Editor) !void {
        const line = self.currentLine();
        if (self.cursor_col < line.len) {
            try self.ensureInsertUndo();
            const end = unicode.nextBoundary(line, self.cursor_col);
            self.buffer.deleteBytes(self.cursor_row, self.cursor_col, end - self.cursor_col);
            self.want_col = null;
            self.markChanged();
            return;
        }
        if (self.cursor_row + 1 < self.buffer.lineCount()) {
            try self.ensureInsertUndo();
            _ = try self.buffer.joinWithNext(self.cursor_row);
            self.want_col = null;
            self.markChanged();
        }
    }

    fn insertTab(self: *Editor) !void {
        try self.ensureInsertUndo();
        const disp = unicode.displayCol(self.currentLine(), self.cursor_col, self.tabstop);
        const ts = @max(1, self.tabstop);
        const spaces = ts - (disp % ts);
        var buf: [MAX_TABSTOP]u8 = @splat(' ');
        try self.buffer.insertBytes(self.cursor_row, self.cursor_col, buf[0..spaces]);
        self.cursor_col += spaces;
        self.want_col = null;
        self.markChanged();
    }

    fn insertCodepoint(self: *Editor, cp: u21) !void {
        var buf: [4]u8 = undefined;
        const enc = unicode.encodeUtf8(cp, &buf);
        try self.ensureInsertUndo();
        try self.buffer.insertBytes(self.cursor_row, self.cursor_col, enc);
        self.cursor_col += enc.len;
        self.want_col = null;
        self.markChanged();
    }

    fn insertMoveLeft(self: *Editor) void {
        if (self.cursor_col > 0) {
            self.cursor_col = unicode.prevBoundary(self.currentLine(), self.cursor_col);
        } else if (self.cursor_row > 0) {
            self.cursor_row -= 1;
            self.cursor_col = self.currentLine().len;
        }
        self.want_col = null;
    }

    fn insertMoveRight(self: *Editor) void {
        const line = self.currentLine();
        if (self.cursor_col < line.len) {
            self.cursor_col = unicode.nextBoundary(line, self.cursor_col);
        } else if (self.cursor_row + 1 < self.buffer.lineCount()) {
            self.cursor_row += 1;
            self.cursor_col = 0;
        }
        self.want_col = null;
    }

    fn handleInsertKey(self: *Editor, key: Key) !void {
        switch (key) {
            .char => |cp| try self.insertCodepoint(cp),
            .ctrl => |c| {
                if (c == 0x03) { // Ctrl-C acts like Esc
                    self.finishInsertSession();
                    self.clearMessage();
                } else if (c == 0x17) { // Ctrl-W: delete previous word (whitespace + word)
                    try self.insertDeleteWordBack();
                } else if (c == 0x15) { // Ctrl-U: delete to line start
                    try self.insertDeleteToLineStart();
                }
            },
            .enter => try self.insertNewline(),
            .backspace => try self.insertBackspace(),
            .delete => try self.insertDelete(),
            .tab => try self.insertTab(),
            .escape => {
                if (!self.pasting) {
                    self.finishInsertSession();
                    self.clearMessage();
                }
            },
            .left => self.insertMoveLeft(),
            .right => self.insertMoveRight(),
            .up => self.executePlainMotion(.up, 1, false),
            .down => self.executePlainMotion(.down, 1, false),
            .home => {
                self.cursor_col = 0;
                self.want_col = null;
            },
            .end => {
                self.cursor_col = self.currentLine().len;
                self.want_col = null;
            },
            .page_up => self.executePlainMotion(.page_up, 1, false),
            .page_down => self.executePlainMotion(.page_down, 1, false),
            else => {},
        }
    }

    fn insertDeleteToLineStart(self: *Editor) !void {
        if (self.cursor_col == 0) return;
        try self.ensureInsertUndo();
        self.buffer.deleteBytes(self.cursor_row, 0, self.cursor_col);
        self.cursor_col = 0;
        self.want_col = null;
        self.markChanged();
    }

    fn insertDeleteWordBack(self: *Editor) !void {
        if (self.cursor_col == 0) return;
        const line = self.currentLine();
        var pos = self.cursor_col;
        // Skip whitespace immediately before the cursor.
        while (pos > 0) {
            const p = unicode.prevBoundary(line, pos);
            const d = unicode.decodeAt(line, p);
            if (!unicode.isUnicodeSpace(if (d.valid) d.cp else ' ')) break;
            pos = p;
        }
        // Skip the word/punctuation run before that.
        if (pos > 0) {
            const p0 = unicode.prevBoundary(line, pos);
            const d0 = unicode.decodeAt(line, p0);
            const cls = unicode.charClass(if (d0.valid) d0.cp else ' ', false);
            while (pos > 0) {
                const p = unicode.prevBoundary(line, pos);
                const d = unicode.decodeAt(line, p);
                if (unicode.charClass(if (d.valid) d.cp else ' ', false) != cls) break;
                pos = p;
            }
        }
        if (pos < self.cursor_col) {
            try self.ensureInsertUndo();
            self.buffer.deleteBytes(self.cursor_row, pos, self.cursor_col - pos);
            self.cursor_col = pos;
            self.want_col = null;
            self.markChanged();
        }
    }

    // ------------------------------------------------------------------
    // Search
    // ------------------------------------------------------------------

    fn searchForwardFromCursor(self: *Editor, pattern: []const u8) ?Pos {
        if (pattern.len == 0) return null;
        const total = self.buffer.lineCount();
        const start_row = self.cursor_row;
        const line0 = self.currentLine();
        const start_byte = unicode.nextBoundary(line0, self.cursor_col);
        if (start_byte < line0.len) {
            if (std.mem.findPos(u8, line0, start_byte, pattern)) |idx| return .{ .row = start_row, .col = idx };
        } else if (start_byte == line0.len) {
            // A match could still start at line0.len only if pattern is empty.
        }
        var r = start_row + 1;
        while (r < total) : (r += 1) {
            if (std.mem.findPos(u8, self.buffer.line(r), 0, pattern)) |idx| return .{ .row = r, .col = idx };
        }
        r = 0;
        while (r < start_row) : (r += 1) {
            if (std.mem.findPos(u8, self.buffer.line(r), 0, pattern)) |idx| return .{ .row = r, .col = idx };
        }
        // Wrap onto the current line (this may return to the starting match).
        if (std.mem.findPos(u8, line0, 0, pattern)) |idx| return .{ .row = start_row, .col = idx };
        return null;
    }

    fn searchBackwardFromCursor(self: *Editor, pattern: []const u8) ?Pos {
        if (pattern.len == 0) return null;
        const total = self.buffer.lineCount();
        const start_row = self.cursor_row;
        const line0 = self.currentLine();
        if (self.cursor_col > 0) {
            const limit = @min(self.cursor_col, line0.len);
            if (std.mem.findLast(u8, line0[0..limit], pattern)) |idx| return .{ .row = start_row, .col = idx };
        }
        var r: usize = start_row;
        while (r > 0) {
            r -= 1;
            if (std.mem.findLast(u8, self.buffer.line(r), pattern)) |idx| return .{ .row = r, .col = idx };
        }
        r = total;
        while (r > start_row + 1) {
            r -= 1;
            if (std.mem.findLast(u8, self.buffer.line(r), pattern)) |idx| return .{ .row = r, .col = idx };
        }
        if (std.mem.findLast(u8, line0, pattern)) |idx| return .{ .row = start_row, .col = idx };
        return null;
    }

    fn doSearch(self: *Editor, pattern: []const u8, forward: bool) bool {
        if (pattern.len == 0) return false;
        const found = if (forward) self.searchForwardFromCursor(pattern) else self.searchBackwardFromCursor(pattern);
        if (found) |pos| {
            self.cursor_row = pos.row;
            self.cursor_col = self.clampColForRow(pos.row, pos.col, false);
            self.want_col = null;
            self.clearMessage();
            return true;
        }
        self.setError("E486: Pattern not found: {s}", .{pattern});
        return false;
    }

    fn repeatSearch(self: *Editor, opposite: bool) void {
        const pat = self.last_search orelse {
            self.setError("E35: No previous regular expression", .{});
            return;
        };
        const forward = if (opposite) !self.last_search_forward else self.last_search_forward;
        _ = self.doSearch(pat, forward);
    }

    fn finishSearchPrompt(self: *Editor) !void {
        const prompt_forward = self.search_forward;
        if (self.cmdline.items.len == 0) {
            if (self.last_search == null) {
                self.setError("E35: No previous regular expression", .{});
                self.mode = .normal;
                return;
            }
        } else {
            const copy = try self.alloc.dupe(u8, self.cmdline.items);
            if (self.last_search) |old| self.alloc.free(old);
            self.last_search = copy;
        }
        self.last_search_forward = prompt_forward;
        const pat = self.last_search.?;
        _ = self.doSearch(pat, prompt_forward);
        self.mode = .normal;
    }

    // ------------------------------------------------------------------
    // Visual mode
    // ------------------------------------------------------------------

    pub const VisualSel = struct {
        linewise: bool,
        start_row: usize,
        start_col: usize,
        end_row_excl: usize,
        end_col: usize, // exclusive end column for charwise; equals 0 for linewise
    };

    pub fn getVisualSelection(self: *const Editor) VisualSel {
        if (self.mode == .visual_line) {
            const r1 = @min(self.visual_anchor_row, self.cursor_row);
            const r2 = @max(self.visual_anchor_row, self.cursor_row);
            return .{ .linewise = true, .start_row = r1, .start_col = 0, .end_row_excl = r2 + 1, .end_col = 0 };
        }
        const a = Pos{ .row = self.visual_anchor_row, .col = self.visual_anchor_col };
        const b = Pos{ .row = self.cursor_row, .col = self.cursor_col };
        const start = if (posLess(b, a)) b else a;
        const end = if (posLess(b, a)) a else b;
        const end_line = self.buffer.line(end.row);
        const end_excl = unicode.nextBoundary(end_line, @min(end.col, end_line.len));
        return .{ .linewise = false, .start_row = start.row, .start_col = start.col, .end_row_excl = end.row, .end_col = end_excl };
    }

    fn exitVisual(self: *Editor) void {
        self.mode = .normal;
        self.resetPending();
        self.want_col = null;
        self.clampNormal();
    }

    fn visualDelete(self: *Editor) !void {
        const sel = self.getVisualSelection();
        if (sel.linewise) {
            const start = sel.start_row;
            const end = sel.end_row_excl;
            try self.recordUndo();
            try self.setRegisterLinewise(start, end);
            self.deleteLinesKeepOne(start, end);
            self.cursor_row = @min(start, self.buffer.lineCount() - 1);
            self.cursor_col = unicode.firstNonBlankCursor(self.currentLine());
            self.want_col = null;
            self.markChanged();
            self.setMessage("{d} line{s} deleted", .{ end - start, if (end - start == 1) "" else "s" });
            self.exitVisual();
            return;
        }
        if (sel.end_row_excl == sel.start_row and sel.end_col <= sel.start_col) {
            self.exitVisual();
            return;
        }
        try self.recordUndo();
        try self.setRegisterCharwise(sel.start_row, sel.start_col, sel.end_row_excl, sel.end_col);
        try self.buffer.deleteCharRange(sel.start_row, sel.start_col, sel.end_row_excl, sel.end_col);
        self.cursor_row = @min(sel.start_row, self.buffer.lineCount() - 1);
        self.cursor_col = self.clampColForRow(self.cursor_row, sel.start_col, false);
        self.want_col = null;
        self.markChanged();
        self.exitVisual();
    }

    fn visualYank(self: *Editor) !void {
        const sel = self.getVisualSelection();
        if (sel.linewise) {
            try self.setRegisterLinewise(sel.start_row, sel.end_row_excl);
            self.cursor_row = @min(sel.start_row, self.buffer.lineCount() - 1);
            self.cursor_col = unicode.firstNonBlankCursor(self.currentLine());
            self.want_col = null;
            self.setMessage("{d} line{s} yanked", .{ sel.end_row_excl - sel.start_row, if (sel.end_row_excl - sel.start_row == 1) "" else "s" });
            self.exitVisual();
            return;
        }
        if (sel.end_row_excl == sel.start_row and sel.end_col <= sel.start_col) {
            self.exitVisual();
            return;
        }
        try self.setRegisterCharwise(sel.start_row, sel.start_col, sel.end_row_excl, sel.end_col);
        self.cursor_row = @min(sel.start_row, self.buffer.lineCount() - 1);
        self.cursor_col = self.clampColForRow(self.cursor_row, sel.start_col, false);
        self.want_col = null;
        self.exitVisual();
    }

    fn visualChange(self: *Editor) !void {
        const sel = self.getVisualSelection();
        if (sel.linewise) {
            const start = sel.start_row;
            const end = sel.end_row_excl;
            try self.captureInsertSession();
            try self.ensureInsertUndo();
            try self.setRegisterLinewise(start, end);
            if (end - start == 1) {
                self.buffer.lineMut(start).bytes.clearRetainingCapacity();
            } else {
                var remove_n = end - start - 1;
                while (remove_n > 0) : (remove_n -= 1) {
                    var removed = self.buffer.removeLine(start + 1);
                    removed.deinit(self.alloc);
                }
                self.buffer.lineMut(start).bytes.clearRetainingCapacity();
            }
            self.cursor_row = start;
            self.cursor_col = 0;
            self.want_col = null;
            self.markChanged();
            self.mode = .insert;
            self.resetPending();
            self.clearMessage();
            return;
        }
        if (sel.end_row_excl == sel.start_row and sel.end_col <= sel.start_col) {
            // Empty selection: just enter Insert at the cursor.
            const col = self.cursor_col;
            self.mode = .normal;
            try self.enterInsertAt(col);
            return;
        }
        try self.captureInsertSession();
        try self.ensureInsertUndo();
        try self.setRegisterCharwise(sel.start_row, sel.start_col, sel.end_row_excl, sel.end_col);
        try self.buffer.deleteCharRange(sel.start_row, sel.start_col, sel.end_row_excl, sel.end_col);
        self.cursor_row = @min(sel.start_row, self.buffer.lineCount() - 1);
        self.cursor_col = self.clampColForRow(self.cursor_row, sel.start_col, true);
        self.want_col = null;
        self.markChanged();
        self.mode = .insert;
        self.resetPending();
        self.clearMessage();
    }

    fn visualIndent(self: *Editor, outdent: bool) !void {
        const sel = self.getVisualSelection();
        const start = sel.start_row;
        const end = if (sel.linewise) sel.end_row_excl else sel.end_row_excl + 1;
        self.mode = .normal;
        self.resetPending();
        try self.recordUndoIndent(start, end, outdent);
        self.cursor_row = clampUsize(start, 0, self.buffer.lineCount() - 1);
        self.cursor_col = unicode.firstNonBlankCursor(self.currentLine());
        self.want_col = null;
    }

    fn swapVisualAnchor(self: *Editor) void {
        const ar = self.visual_anchor_row;
        const ac = self.visual_anchor_col;
        const cr = self.cursor_row;
        const cc = self.cursor_col;
        self.visual_anchor_row = cr;
        self.visual_anchor_col = cc;
        self.cursor_row = clampUsize(ar, 0, self.buffer.lineCount() - 1);
        self.cursor_col = self.clampColForRow(self.cursor_row, ac, false);
        self.want_col = null;
    }

    fn motionForKeyChar(ch: u8) ?Motion {
        return switch (ch) {
            'h' => .left,
            'l' => .right,
            'j' => .down,
            'k' => .up,
            '0' => .line_start,
            '^' => .line_first_nonblank,
            '$' => .line_end,
            'w' => .word_forward,
            'W' => .big_word_forward,
            'b' => .word_backward,
            'B' => .big_word_backward,
            'e' => .word_end,
            'E' => .big_word_end,
            else => null,
        };
    }

    fn motionForKey(key: Key) ?Motion {
        return switch (key) {
            .left => .left,
            .right => .right,
            .down => .down,
            .up => .up,
            .home => .line_start,
            .end => .line_end,
            .page_up => .page_up,
            .page_down => .page_down,
            .ctrl => |c| switch (c) {
                0x15 => .half_up, // Ctrl-U
                0x04 => .half_down, // Ctrl-D
                0x06 => .page_down, // Ctrl-F
                0x02 => .page_up, // Ctrl-B
                else => null,
            },
            else => null,
        };
    }

    fn handleVisualKey(self: *Editor, key: Key) !void {
        if (self.pending_target != .none) {
            const pt = self.pending_target;
            self.pending_target = .none;
            const cnt = self.effCount();
            self.count = 0;
            if (key == .char and (pt == .f or pt == .F or pt == .t or pt == .T)) {
                const kind: FindKind = switch (pt) {
                    .f => .f,
                    .F => .F,
                    .t => .t,
                    .T => .T,
                    else => unreachable,
                };
                try self.executeFind(kind, key.char, cnt);
            }
            return;
        }
        if (self.pending_g) {
            self.pending_g = false;
            if (key.isChar('g')) {
                const cnt = self.effCount();
                const given = self.count > 0;
                self.count = 0;
                self.executePlainMotion(.goto_first, cnt, given);
                self.clampNormal();
                return;
            }
            self.count = 0;
            return;
        }
        if (key == .char) {
            const ch: u8 = if (key.char <= 127) @intCast(key.char) else 0;
            if (ch >= '1' and ch <= '9') {
                _ = self.accumulateCount(ch);
                return;
            }
            if (ch == '0' and self.count > 0) {
                _ = self.accumulateCount(ch);
                return;
            }
        }

        // Plain motion keys.
        if (motionForKey(key)) |m| {
            self.executePlainMotion(m, self.effCount(), self.count > 0);
            self.count = 0;
            self.clampNormal();
            return;
        }
        if (key == .ctrl) {
            if (key.isCtrl('c')) {
                self.exitVisual();
                self.clearMessage();
                return;
            }
        }
        if (key == .escape) {
            self.exitVisual();
            self.clearMessage();
            return;
        }
        if (key == .char) {
            const cp = key.char;
            if (cp <= 127) {
                const ch: u8 = @intCast(cp);
                if (motionForKeyChar(ch)) |m| {
                    self.executePlainMotion(m, self.effCount(), self.count > 0);
                    self.count = 0;
                    self.clampNormal();
                    return;
                }
                switch (ch) {
                    'v' => {
                        if (self.mode == .visual) {
                            self.exitVisual();
                        } else {
                            self.mode = .visual;
                            self.resetPending();
                        }
                        return;
                    },
                    'V' => {
                        if (self.mode == .visual_line) {
                            self.exitVisual();
                        } else {
                            self.mode = .visual_line;
                            self.visual_anchor_row = self.cursor_row;
                            self.visual_anchor_col = self.cursor_col;
                            self.resetPending();
                        }
                        return;
                    },
                    'o' => {
                        self.swapVisualAnchor();
                        return;
                    },
                    'd', 'x' => {
                        self.resetPending();
                        try self.visualDelete();
                        return;
                    },
                    'y' => {
                        self.resetPending();
                        try self.visualYank();
                        return;
                    },
                    'c' => {
                        self.resetPending();
                        try self.visualChange();
                        return;
                    },
                    '>' => {
                        self.resetPending();
                        try self.visualIndent(false);
                        return;
                    },
                    '<' => {
                        self.resetPending();
                        try self.visualIndent(true);
                        return;
                    },
                    'g' => {
                        self.pending_g = true;
                        return;
                    },
                    'G' => {
                        // G is a motion even without g; handle via goto_last.
                        const cnt = self.effCount();
                        const given = self.count > 0;
                        self.count = 0;
                        self.executePlainMotion(.goto_last, cnt, given);
                        self.clampNormal();
                        return;
                    },
                    'f', 'F', 't', 'T' => {
                        self.pending_target = switch (ch) {
                            'f' => .f,
                            'F' => .F,
                            't' => .t,
                            'T' => .T,
                            else => unreachable,
                        };
                        return;
                    },
                    ';', ',' => {
                        const spec = self.last_find orelse return;
                        const kind = if (ch == ',') spec.kind.reversed() else spec.kind;
                        const cnt = self.effCount();
                        self.count = 0;
                        if (self.findOnLine(kind, spec.cp, cnt)) |res| {
                            self.cursor_row = res.pos.row;
                            self.cursor_col = self.clampColForRow(res.pos.row, res.pos.col, false);
                            self.want_col = null;
                        }
                        return;
                    },
                    ':' => {
                        self.exitVisual();
                        self.enterPrompt(.command);
                        return;
                    },
                    '/', '?' => {
                        self.exitVisual();
                        self.search_forward = ch == '/';
                        self.enterPrompt(.search);
                        return;
                    },
                    else => {},
                }
            }
        }
        self.resetPending();
    }

    // ------------------------------------------------------------------
    // Normal mode
    // ------------------------------------------------------------------

    fn enterPrompt(self: *Editor, mode: Mode) void {
        self.mode = mode;
        self.cmdline.clearRetainingCapacity();
        self.cmd_cursor = 0;
        self.resetPending();
        self.clearMessage();
    }

    fn handleNormalKey(self: *Editor, key: Key) !void {
        // 1. Pending character target (f/F/t/T/r).
        if (self.pending_target != .none) {
            const pt = self.pending_target;
            self.pending_target = .none;
            const cnt = self.effCount();
            const op = self.pending_op;
            const saved_op_count = self.op_count;
            if (pt == .replace) {
                if (op != .none) {
                    self.resetPending();
                    return;
                }
                if (key == .char) {
                    self.count = 0;
                    try self.replaceChars(key.char, cnt);
                } else {
                    self.resetPending();
                }
                return;
            }
            const kind: FindKind = switch (pt) {
                .f => .f,
                .F => .F,
                .t => .t,
                .T => .T,
                else => unreachable,
            };
            if (key == .char) {
                if (op == .none) {
                    self.count = 0;
                    try self.executeFind(kind, key.char, cnt);
                } else if (op == .delete or op == .yank or op == .change) {
                    self.resetPending();
                    const total = @min(COUNT_LIMIT, cnt *| saved_op_count);
                    try self.executeFindOperator(switch (op) {
                        .delete => .delete,
                        .yank => .yank,
                        .change => .change,
                        else => unreachable,
                    }, kind, key.char, total);
                } else {
                    self.resetPending();
                }
            } else {
                self.resetPending();
            }
            return;
        }

        // 2. Pending 'g' prefix.
        if (self.pending_g) {
            self.pending_g = false;
            if (key.isChar('g')) {
                const cnt = self.effCount();
                const given = self.count > 0;
                if (self.pending_op != .none) {
                    const op = self.pending_op;
                    self.resetPending();
                    try self.executeOperatorMotion(op, .goto_first, cnt, given);
                } else {
                    self.count = 0;
                    self.executePlainMotion(.goto_first, cnt, given);
                    self.clampNormal();
                }
            } else {
                self.resetPending();
            }
            return;
        }

        // 3. Count digits.
        if (key == .char and key.char <= 127) {
            const ch: u8 = @intCast(key.char);
            if ((ch >= '1' and ch <= '9') or (ch == '0' and self.count > 0)) {
                _ = self.accumulateCount(ch);
                return;
            }
        }

        // 4. Operator-pending state.
        if (self.pending_op != .none) {
            try self.handleOperatorKey(key);
            return;
        }

        // 5. Non-operator keys.
        if (motionForKey(key)) |m| {
            self.executePlainMotion(m, self.effCount(), self.count > 0);
            self.count = 0;
            self.clampNormal();
            return;
        }
        if (key == .escape) {
            self.resetPending();
            self.clearMessage();
            return;
        }
        if (key == .ctrl) {
            if (key.isCtrl('c')) {
                self.resetPending();
                self.clearMessage();
                return;
            }
            if (key.isCtrl('r')) {
                const n = self.effCount();
                self.resetPending();
                try self.redo(n);
                return;
            }
            self.resetPending();
            return;
        }
        if (key != .char) {
            self.resetPending();
            return;
        }
        const cp = key.char;
        if (cp > 127) {
            self.resetPending();
            return;
        }
        const ch: u8 = @intCast(cp);
        const cnt = self.effCount();
        if (motionForKeyChar(ch)) |m| {
            self.executePlainMotion(m, cnt, self.count > 0);
            self.count = 0;
            self.clampNormal();
            return;
        }
        switch (ch) {
            'G' => {
                const given = self.count > 0;
                self.count = 0;
                self.executePlainMotion(.goto_last, cnt, given);
                self.clampNormal();
            },
            'g' => {
                self.pending_g = true;
            },
            'i' => {
                self.count = 0;
                try self.enterInsertAt(self.cursor_col);
            },
            'a' => {
                self.count = 0;
                const line = self.currentLine();
                const col = if (line.len == 0) 0 else unicode.nextBoundary(line, self.cursor_col);
                try self.enterInsertAt(col);
            },
            'I' => {
                self.count = 0;
                const col = unicode.firstNonBlank(self.currentLine());
                try self.enterInsertAt(col);
            },
            'A' => {
                self.count = 0;
                try self.enterInsertAt(self.currentLine().len);
            },
            'o' => {
                self.count = 0;
                self.resetPending();
                try self.openLine(true);
            },
            'O' => {
                self.count = 0;
                self.resetPending();
                try self.openLine(false);
            },
            'v' => {
                self.resetPending();
                self.mode = .visual;
                self.visual_anchor_row = self.cursor_row;
                self.visual_anchor_col = self.cursor_col;
                self.want_col = null;
                self.clearMessage();
            },
            'V' => {
                self.resetPending();
                self.mode = .visual_line;
                self.visual_anchor_row = self.cursor_row;
                self.visual_anchor_col = self.cursor_col;
                self.want_col = null;
                self.clearMessage();
            },
            ':' => self.enterPrompt(.command),
            '/' => {
                self.search_forward = true;
                self.enterPrompt(.search);
            },
            '?' => {
                self.search_forward = false;
                self.enterPrompt(.search);
            },
            'n' => {
                self.resetPending();
                self.repeatSearch(false);
            },
            'N' => {
                self.resetPending();
                self.repeatSearch(true);
            },
            'u' => {
                self.resetPending();
                try self.undo(cnt);
            },
            'x' => {
                self.resetPending();
                try self.deleteCharsAtCursor(cnt);
            },
            'X' => {
                self.resetPending();
                try self.deleteCharsBeforeCursor(cnt);
            },
            'D' => {
                self.resetPending();
                try self.deleteToEndOfLine(cnt);
            },
            'C' => {
                self.resetPending();
                try self.changeToEndOfLine();
            },
            's' => {
                self.resetPending();
                try self.substituteChars(cnt);
            },
            'S' => {
                self.resetPending();
                try self.linewiseOperator(.change, self.cursor_row, @min(self.buffer.lineCount(), self.cursor_row + cnt));
            },
            'Y' => {
                self.resetPending();
                try self.linewiseOperator(.yank, self.cursor_row, @min(self.buffer.lineCount(), self.cursor_row + cnt));
            },
            'p' => {
                self.resetPending();
                try self.paste(true, cnt);
            },
            'P' => {
                self.resetPending();
                try self.paste(false, cnt);
            },
            'J' => {
                self.resetPending();
                try self.joinLines(@max(2, cnt));
            },
            '~' => {
                self.resetPending();
                try self.toggleCase(cnt);
            },
            'r' => {
                self.pending_target = .replace;
            },
            'f', 'F', 't', 'T' => {
                self.pending_target = switch (ch) {
                    'f' => .f,
                    'F' => .F,
                    't' => .t,
                    'T' => .T,
                    else => unreachable,
                };
            },
            ';', ',' => {
                self.repeatFindPlain(ch == ',', cnt);
                self.count = 0;
            },
            'd', 'y', 'c', '>', '<' => {
                self.pending_op = switch (ch) {
                    'd' => .delete,
                    'y' => .yank,
                    'c' => .change,
                    '>' => .indent,
                    '<' => .outdent,
                    else => unreachable,
                };
                self.op_count = cnt;
                self.count = 0;
            },
            else => self.resetPending(),
        }
    }

    fn handleOperatorKey(self: *Editor, key: Key) !void {
        const op = self.pending_op;
        // Operator doubling: dd, yy, cc, >>, <<.
        if (key == .char and key.char <= 127) {
            const ch: u8 = @intCast(key.char);
            const repeat_op: ?Operator = switch (ch) {
                'd' => .delete,
                'y' => .yank,
                'c' => .change,
                '>' => .indent,
                '<' => .outdent,
                else => null,
            };
            if (repeat_op) |ro| {
                if (ro == op) {
                    const motion_count = self.effCount();
                    const total = @min(self.buffer.lineCount() *| 1, self.op_count *| motion_count);
                    const start = self.cursor_row;
                    const end = @min(self.buffer.lineCount(), start + @max(1, total));
                    self.resetPending();
                    try self.applyLinewiseOperator(op, start, end);
                    return;
                }
                self.resetPending();
                return;
            }
            switch (ch) {
                'g' => {
                    self.pending_g = true;
                    return;
                },
                'G' => {
                    const cnt = self.effCount();
                    const given = self.count > 0;
                    self.resetPending();
                    try self.executeOperatorMotion(op, .goto_last, cnt, given);
                    return;
                },
                'f', 'F', 't', 'T' => {
                    self.pending_target = switch (ch) {
                        'f' => .f,
                        'F' => .F,
                        't' => .t,
                        'T' => .T,
                        else => unreachable,
                    };
                    return;
                },
                ';', ',' => {
                    const spec = self.last_find orelse {
                        self.resetPending();
                        return;
                    };
                    const kind = if (ch == ',') spec.kind.reversed() else spec.kind;
                    const cnt = @min(COUNT_LIMIT, self.effCount() *| self.op_count);
                    self.resetPending();
                    switch (op) {
                        .delete => try self.executeFindOperator(.delete, kind, spec.cp, cnt),
                        .yank => try self.executeFindOperator(.yank, kind, spec.cp, cnt),
                        .change => try self.executeFindOperator(.change, kind, spec.cp, cnt),
                        else => {},
                    }
                    return;
                },
                else => {},
            }
            if (motionForKeyChar(ch)) |m| {
                const cnt = @min(COUNT_LIMIT, self.effCount() *| self.op_count);
                const given = self.count > 0;
                self.resetPending();
                try self.executeOperatorMotion(op, m, cnt, given);
                return;
            }
        } else if (motionForKey(key)) |m| {
            const cnt = @min(COUNT_LIMIT, self.effCount() *| self.op_count);
            const given = self.count > 0;
            self.resetPending();
            try self.executeOperatorMotion(op, m, cnt, given);
            return;
        }
        // Esc, Ctrl-C or any unknown key cancels the pending operator.
        self.resetPending();
    }

    fn executeOperatorMotion(self: *Editor, op: Operator, m: Motion, count_in: usize, count_given: bool) !void {
        if (op == .indent or op == .outdent) {
            const target = self.computeMotion(m, count_in, count_given, false);
            const top = @min(self.cursor_row, target.row);
            const bottom = @max(self.cursor_row, target.row);
            try self.recordUndoIndent(top, bottom + 1, op == .outdent);
            return;
        }
        const char_op: CharOpMode = switch (op) {
            .delete => .delete,
            .yank => .yank,
            .change => .change,
            else => return,
        };
        try self.executeCharOperator(char_op, m, count_in, count_given);
    }

    // ------------------------------------------------------------------
    // Command/search prompt editing
    // ------------------------------------------------------------------

    fn promptDeletePrev(self: *Editor) void {
        if (self.cmd_cursor == 0) return;
        const start = unicode.prevBoundary(self.cmdline.items, self.cmd_cursor);
        const count = self.cmd_cursor - start;
        if (count > 0) {
            const remaining = self.cmdline.items.len - self.cmd_cursor;
            std.mem.copyForwards(u8, self.cmdline.items[start..][0..remaining], self.cmdline.items[self.cmd_cursor..]);
            self.cmdline.shrinkRetainingCapacity(self.cmdline.items.len - count);
            self.cmd_cursor = start;
        }
    }

    fn promptDeleteAt(self: *Editor) void {
        if (self.cmd_cursor >= self.cmdline.items.len) return;
        const end = unicode.nextBoundary(self.cmdline.items, self.cmd_cursor);
        const count = end - self.cmd_cursor;
        if (count > 0) {
            const remaining = self.cmdline.items.len - end;
            std.mem.copyForwards(u8, self.cmdline.items[self.cmd_cursor..][0..remaining], self.cmdline.items[end..]);
            self.cmdline.shrinkRetainingCapacity(self.cmdline.items.len - count);
        }
    }

    fn promptInsert(self: *Editor, cp: u21) !void {
        var buf: [4]u8 = undefined;
        const enc = unicode.encodeUtf8(cp, &buf);
        try self.cmdline.insertSlice(self.alloc, self.cmd_cursor, enc);
        self.cmd_cursor += enc.len;
    }

    fn handlePromptKey(self: *Editor, key: Key) !void {
        switch (key) {
            .char => |cp| try self.promptInsert(cp),
            .ctrl => |c| {
                if (c == 0x03) { // Ctrl-C cancels, like Esc
                    self.mode = .normal;
                    self.cmdline.clearRetainingCapacity();
                    self.cmd_cursor = 0;
                    self.clearMessage();
                } else if (c == 0x17) { // Ctrl-W deletes previous word
                    while (self.cmd_cursor > 0) {
                        const prev = unicode.prevBoundary(self.cmdline.items, self.cmd_cursor);
                        const b = self.cmdline.items[prev];
                        self.promptDeletePrev();
                        if (b != ' ') break;
                    }
                } else if (c == 0x15) { // Ctrl-U clears the prompt
                    self.cmdline.clearRetainingCapacity();
                    self.cmd_cursor = 0;
                }
            },
            .backspace => self.promptDeletePrev(),
            .delete => self.promptDeleteAt(),
            .left => {
                if (self.cmd_cursor > 0) self.cmd_cursor = unicode.prevBoundary(self.cmdline.items, self.cmd_cursor);
            },
            .right => {
                if (self.cmd_cursor < self.cmdline.items.len) self.cmd_cursor = unicode.nextBoundary(self.cmdline.items, self.cmd_cursor);
            },
            .home => self.cmd_cursor = 0,
            .end => self.cmd_cursor = self.cmdline.items.len,
            .escape => {
                self.mode = .normal;
                self.cmdline.clearRetainingCapacity();
                self.cmd_cursor = 0;
                self.clearMessage();
            },
            .enter => {
                if (self.mode == .search) {
                    try self.finishSearchPrompt();
                    self.cmdline.clearRetainingCapacity();
                    self.cmd_cursor = 0;
                } else if (self.mode == .command) {
                    try self.executeCommandLine();
                    self.cmdline.clearRetainingCapacity();
                    self.cmd_cursor = 0;
                    if (self.mode == .command) self.mode = .normal;
                }
            },
            else => {},
        }
    }

    // ------------------------------------------------------------------
    // Ex commands
    // ------------------------------------------------------------------

    fn writeCurrent(self: *Editor, force: bool, maybe_path: ?[]const u8) bool {
        if (self.readonly and !force) {
            self.setError("E45: 'readonly' option is set (add ! to override)", .{});
            return false;
        }
        const target = if (maybe_path) |p| (if (p.len > 0) p else null) else self.filename;
        const path = target orelse {
            self.setError("E32: No file name", .{});
            return false;
        };
        const bytes = self.buffer.toBytes(self.alloc) catch {
            self.setError("E514: Write error: out of memory", .{});
            return false;
        };
        defer self.alloc.free(bytes);
        file_mod.saveAtomic(self.alloc, path, bytes, .{ .force = force }) catch |err| {
            self.setError("E514: Write error: {s}", .{file_mod.describeError(err)});
            return false;
        };
        self.saved_rev = self.rev;
        if (maybe_path != null) {
            self.setFilename(path) catch {
                self.setError("E514: Write error: out of memory", .{});
                return false;
            };
        }
        self.setMessage("\"{s}\" {d}B written", .{ displayName(path), bytes.len });
        return true;
    }

    fn reloadFromPath(self: *Editor, path_in: []const u8) bool {
        if (path_in.len == 0) {
            self.setError("E32: No file name", .{});
            return false;
        }
        // `path_in` may point into the command line or into `self.filename`,
        // both of which are invalidated below (resetAfterLoad clears the
        // prompt; setFilename frees the old name), so work on an owned copy.
        const path = self.alloc.dupe(u8, path_in) catch {
            self.setError("E484: Can't open file: out of memory", .{});
            return false;
        };
        defer self.alloc.free(path);

        const outcome = self.loadPathIntoBuffer(path) catch |err| {
            self.setError("E484: Can't open file {s}: {s}", .{ displayName(path), file_mod.describeError(err) });
            return false;
        };
        self.setFilename(path) catch {
            self.setError("E484: Can't open file {s}: out of memory", .{displayName(path)});
            return false;
        };
        self.resetAfterLoad();
        switch (outcome) {
            .loaded => |n| self.setMessage("\"{s}\" {d}L, {d}B", .{ displayName(path), self.buffer.lineCount(), n }),
            .new_file => self.setMessage("\"{s}\" [New]", .{displayName(path)}),
        }
        return true;
    }

    fn executeSet(self: *Editor, args: []const u8) void {
        const trimmed = std.mem.trim(u8, args, " \t");
        if (trimmed.len == 0) {
            self.setMessage("number={s} tabstop={d} wrap={s}", .{
                if (self.show_number) "on" else "off",
                self.tabstop,
                if (self.wrap) "on" else "off",
            });
            return;
        }
        var it = std.mem.tokenizeAny(u8, trimmed, " \t");
        while (it.next()) |raw_opt| {
            const opt = std.mem.trim(u8, raw_opt, " \t");
            if (std.mem.eql(u8, opt, "number") or std.mem.eql(u8, opt, "nu")) {
                self.show_number = true;
            } else if (std.mem.eql(u8, opt, "nonumber") or std.mem.eql(u8, opt, "nonu")) {
                self.show_number = false;
            } else if (std.mem.eql(u8, opt, "number!") or std.mem.eql(u8, opt, "nu!")) {
                self.show_number = !self.show_number;
            } else if (std.mem.eql(u8, opt, "wrap")) {
                self.wrap = true;
                self.left_col = 0;
                self.top_visual = 0;
            } else if (std.mem.eql(u8, opt, "nowrap")) {
                self.wrap = false;
                self.left_col = 0;
                self.top_visual = 0;
            } else if (std.mem.eql(u8, opt, "wrap!")) {
                self.wrap = !self.wrap;
                self.left_col = 0;
                self.top_visual = 0;
            } else if (std.mem.startsWith(u8, opt, "tabstop=") or std.mem.startsWith(u8, opt, "ts=")) {
                const eq = std.mem.findScalar(u8, opt, '=').?;
                const val = std.fmt.parseInt(usize, opt[eq + 1 ..], 10) catch {
                    self.setError("E474: Invalid argument: {s}", .{opt});
                    return;
                };
                if (val < MIN_TABSTOP or val > MAX_TABSTOP) {
                    self.setError("E474: Invalid tabstop: {d} (allowed {d}..{d})", .{ val, MIN_TABSTOP, MAX_TABSTOP });
                    return;
                }
                self.tabstop = val;
                self.want_col = null;
                self.left_col = 0;
            } else {
                self.setError("E518: Unknown option: {s}", .{opt});
                return;
            }
        }
        self.clearMessage();
    }

    fn executeCommandLine(self: *Editor) !void {
        const raw = std.mem.trim(u8, self.cmdline.items, " \t\r\n");
        if (raw.len == 0) {
            self.mode = .normal;
            self.clearMessage();
            return;
        }

        // :<number> and :$ line jumps.
        if (raw[0] >= '0' and raw[0] <= '9') {
            const num = std.fmt.parseInt(usize, raw, 10) catch {
                self.setError("E492: Not an editor command: {s}", .{raw});
                return;
            };
            if (num == 0) {
                self.setError("E16: Invalid range", .{});
                return;
            }
            self.gotoLine(num - 1);
            self.top_line = self.cursor_row;
            self.clearMessage();
            return;
        }
        if (std.mem.eql(u8, raw, "$")) {
            self.gotoLine(self.buffer.lineCount() - 1);
            self.top_line = self.cursor_row;
            self.clearMessage();
            return;
        }

        // Split command word and argument.
        var split_at: usize = 0;
        while (split_at < raw.len and raw[split_at] != ' ' and raw[split_at] != '\t') : (split_at += 1) {}
        const word = raw[0..split_at];
        const rest = std.mem.trim(u8, raw[split_at..], " \t");

        if (std.mem.eql(u8, word, "q")) {
            if (self.isModified()) {
                self.setError("E37: No write since last change (add ! to override)", .{});
                return;
            }
            self.quit_requested = true;
            return;
        }
        if (std.mem.eql(u8, word, "q!")) {
            self.quit_requested = true;
            return;
        }
        if (std.mem.eql(u8, word, "w") or std.mem.eql(u8, word, "w!")) {
            const force = std.mem.eql(u8, word, "w!");
            _ = self.writeCurrent(force, if (rest.len > 0) rest else null);
            return;
        }
        if (std.mem.eql(u8, word, "wq") or std.mem.eql(u8, word, "wq!")) {
            const force = std.mem.eql(u8, word, "wq!");
            if (self.writeCurrent(force, if (rest.len > 0) rest else null)) {
                self.quit_requested = true;
            }
            return;
        }
        if (std.mem.eql(u8, word, "x") or std.mem.eql(u8, word, "x!")) {
            const force = std.mem.eql(u8, word, "x!");
            if (self.isModified()) {
                if (!self.writeCurrent(force, if (rest.len > 0) rest else null)) return;
            }
            self.quit_requested = true;
            return;
        }
        if (std.mem.eql(u8, word, "e") or std.mem.eql(u8, word, "e!") or std.mem.eql(u8, word, "edit") or std.mem.eql(u8, word, "edit!")) {
            const bang = word[word.len - 1] == '!';
            if (self.isModified() and !bang) {
                self.setError("E37: No write since last change (add ! to override)", .{});
                return;
            }
            const path = if (rest.len > 0) rest else (self.filename orelse {
                self.setError("E32: No file name", .{});
                return;
            });
            _ = self.reloadFromPath(path);
            return;
        }
        if (std.mem.eql(u8, word, "set")) {
            self.executeSet(rest);
            return;
        }
        if (std.mem.eql(u8, word, "help") or std.mem.eql(u8, word, "h")) {
            self.show_help = true;
            self.help_scroll = 0;
            self.mode = .normal;
            self.resetPending();
            self.clearMessage();
            return;
        }
        self.setError("E492: Not an editor command: {s}", .{raw});
    }

    // ------------------------------------------------------------------
    // Help overlay
    // ------------------------------------------------------------------

    fn handleHelpKey(self: *Editor, key: Key) void {
        const page = if (self.page_rows > 1) self.page_rows - 1 else 1;
        const half = @max(1, self.page_rows / 2);
        const max_scroll = if (help_lines.len > 1) help_lines.len - 1 else 0;
        switch (key) {
            .escape => {
                self.show_help = false;
                self.clearMessage();
            },
            .ctrl => |c| {
                if (c == 0x03) {
                    self.show_help = false;
                    self.clearMessage();
                } else if (c == 0x04 or c == 0x06) { // Ctrl-D / Ctrl-F
                    self.help_scroll = @min(max_scroll, self.help_scroll + (if (c == 0x04) half else page));
                } else if (c == 0x15 or c == 0x02) { // Ctrl-U / Ctrl-B
                    self.help_scroll -|= if (c == 0x15) half else page;
                }
            },
            .down => self.help_scroll = @min(max_scroll, self.help_scroll + 1),
            .up => self.help_scroll -|= 1,
            .page_down => self.help_scroll = @min(max_scroll, self.help_scroll + page),
            .page_up => self.help_scroll -|= page,
            .home => self.help_scroll = 0,
            .end => self.help_scroll = max_scroll,
            .char => |cp| {
                if (cp > 127) return;
                switch (@as(u8, @intCast(cp))) {
                    'q', 'Q' => {
                        self.show_help = false;
                        self.clearMessage();
                    },
                    ':' => {
                        self.show_help = false;
                        self.enterPrompt(.command);
                    },
                    'j' => self.help_scroll = @min(max_scroll, self.help_scroll + 1),
                    'k' => self.help_scroll -|= 1,
                    ' ' => self.help_scroll = @min(max_scroll, self.help_scroll + page),
                    'b' => self.help_scroll -|= page,
                    'd' => self.help_scroll = @min(max_scroll, self.help_scroll + half),
                    'u' => self.help_scroll -|= half,
                    'g' => self.help_scroll = 0,
                    'G' => self.help_scroll = max_scroll,
                    else => {},
                }
            },
            else => {},
        }
    }

    // ------------------------------------------------------------------
    // Top-level key dispatch + bracketed paste
    // ------------------------------------------------------------------

    fn beginPaste(self: *Editor) !void {
        if (self.mode == .insert) {
            self.pasting = true;
            return;
        }
        if (self.mode == .command or self.mode == .search) {
            self.pasting = true;
            return;
        }
        if (self.show_help) return;
        if (self.mode == .visual or self.mode == .visual_line) {
            self.mode = .normal;
            self.resetPending();
        }
        if (self.mode == .normal) {
            self.resetPending();
            try self.captureInsertSession();
            self.mode = .insert;
            self.want_col = null;
            self.clearMessage();
            self.pasting = true;
            self.auto_paste_normal = true;
        }
    }

    fn endPaste(self: *Editor) void {
        self.pasting = false;
        if (self.auto_paste_normal and self.mode == .insert) {
            self.auto_paste_normal = false;
            self.finishInsertSession();
        }
    }

    pub fn handleKey(self: *Editor, key: Key) !void {
        if (key == .paste_start) {
            try self.beginPaste();
            return;
        }
        if (key == .paste_end) {
            self.endPaste();
            return;
        }
        if (self.show_help) {
            self.handleHelpKey(key);
            return;
        }
        if (self.pasting and self.mode == .insert) {
            // While inside a bracketed paste, ESC bytes are treated as
            // ordinary text cancellation only at paste_end.
            if (key == .escape) return;
        }
        switch (self.mode) {
            .insert => try self.handleInsertKey(key),
            .normal => try self.handleNormalKey(key),
            .visual, .visual_line => try self.handleVisualKey(key),
            .command, .search => try self.handlePromptKey(key),
        }
    }

    // ------------------------------------------------------------------
    // Viewport helper (used by tests and the renderer)
    // ------------------------------------------------------------------

    /// Ensure the cursor is inside a `rows` x `cols` text viewport for nowrap
    /// mode.  Returns nothing; updates `top_line` and `left_col`.
    pub fn scrollToCursorNowrap(self: *Editor, rows_in: usize, cols_in: usize) void {
        const rows = @max(1, rows_in);
        const cols = @max(1, cols_in);
        if (self.cursor_row < self.top_line) self.top_line = self.cursor_row;
        if (self.cursor_row >= self.top_line + rows) self.top_line = self.cursor_row - rows + 1;
        self.top_line = @min(self.top_line, self.buffer.lineCount() - 1);
        const line = self.currentLine();
        const dc = unicode.displayCol(line, self.cursor_col, self.tabstop);
        var cw: usize = 1;
        if (self.cursor_col < line.len) {
            cw = unicode.unitWidthAt(line, self.cursor_col, dc, self.tabstop);
            if (cw == 0) cw = 1;
        }
        if (dc < self.left_col) self.left_col = dc;
        if (dc + cw > self.left_col + cols) self.left_col = dc + cw - cols;
        if (self.left_col < dc and dc - self.left_col + 1 > cols) self.left_col = dc - cols + 1;
        self.top_line = @min(self.top_line, self.buffer.lineCount() - 1);
    }

    pub fn syntaxLang(self: *const Editor) syntax.Lang {
        return syntax.langForFilename(self.filename);
    }
};

pub const help_lines = [_][]const u8{
    "vela-ed (Vela Editor) - modal text editor",
    "",
    "MODES",
    "  Normal       Esc from any mode       Insert   i a I A o O s S C",
    "  Visual char  v                       Visual-Line  V",
    "  Command      :                       Search   / (forward)  ? (backward)",
    "",
    "MOTIONS (Normal / Visual; counts allowed, e.g. 5j, 3w, 2G)",
    "  h j k l      left / down / up / right (arrow keys too)",
    "  0 ^ $        line start / first non-blank / line end",
    "  w W b B e E  next / previous word, end of word (big-word variants)",
    "  gg G  {n}G   first line / last line / line number n",
    "  f F t T      find char forward/backward or till before/after; ; , repeat",
    "  Home End     start / end of line",
    "  PgUp PgDn    page up / page down",
    "  Ctrl-u Ctrl-d  half page up / down",
    "  Ctrl-b Ctrl-f  page up / down",
    "",
    "EDITING",
    "  i a I A      insert before / after cursor, at first non-blank / line end",
    "  o O          open new line below / above and enter Insert",
    "  x X          delete character under / before cursor (count allowed)",
    "  r<char>      replace character(s) under cursor",
    "  ~            toggle case of character(s)",
    "  dd D         delete line(s) / delete to end of line (dd -> register)",
    "  yy Y         yank line(s) into register",
    "  p P          paste register after / before cursor",
    "  J            join current line with next (count lines)",
    "  cw C s S     change word / to end of line / chars / whole line",
    "  u  Ctrl-r    undo / redo (counts allowed)",
    "  >> <<        indent / outdent current line (also >{motion}, <{motion})",
    "",
    "VISUAL MODE",
    "  v / V        character-wise / line-wise selection (o swaps ends)",
    "  motions      extend selection (counts allowed)",
    "  d x  y  c    delete / yank / change selection (c enters Insert)",
    "  > <          indent / outdent selected lines",
    "",
    "SEARCH",
    "  /pattern     search forward (literal text); ?pattern backward",
    "  n N          repeat search same / opposite direction",
    "  All visible matches are highlighted; the match at the cursor is orange.",
    "",
    "EX COMMANDS (press : in Normal mode)",
    "  :w  :w! [file]   write atomically (save as when file is given)",
    "  :q  :q!          quit (refuses when modified unless !)",
    "  :wq  :x  :wq!    write and quit; :x writes only when modified",
    "  :e file  :e!     edit file (reload current; ! discards changes)",
    "  :N  :$           go to line N / last line",
    "  :set number | nonumber | number!",
    "  :set tabstop=N   tab display width, 1..32 (default 4; ts=N works)",
    "  :set wrap | nowrap   soft-wrap long lines (default nowrap)",
    "  :help            show this help (q or Esc closes; j/k scroll)",
    "",
    "INSERT MODE",
    "  Type UTF-8 text, Enter splits line, Backspace/Delete work across lines,",
    "  Tab inserts spaces, arrows/Home/End navigate, Esc returns to Normal.",
    "  Ctrl-W deletes previous word, Ctrl-U deletes to line start.",
    "",
    "NOTES",
    "  Invalid UTF-8 bytes are shown as U+FFFD and never split valid sequences.",
    "  Tabs are rendered expanded; wide CJK/emoji take two cells, combining marks zero.",
    "  Saving writes a temp file in the same directory, fsyncs, then renames.",
    "  Syntax highlighting is line-level for .zig, .c and .h files.",
    "  Press q, Esc or : to leave this help screen.",
};

// ----------------------------------------------------------------------
// Tests
// ----------------------------------------------------------------------

const testing = std.testing;

fn newTestEditor(alloc: std.mem.Allocator, text: []const u8) !Editor {
    var ed = try Editor.init(alloc);
    errdefer ed.deinit();
    var fresh = try Buffer.fromBytes(alloc, text);
    errdefer fresh.deinit();
    ed.buffer.deinit();
    ed.buffer = fresh;
    ed.resetAfterLoad();
    return ed;
}

fn keyChar(c: u8) Key {
    return .{ .char = c };
}

fn feedString(ed: *Editor, s: []const u8) !void {
    var dec = input.Decoder.init(ed.alloc);
    defer dec.deinit();
    try dec.feed(s);
    while (dec.next(true)) |k| try ed.handleKey(k);
}

fn currentText(ed: *const Editor, alloc: std.mem.Allocator) ![]u8 {
    return ed.buffer.toBytes(alloc);
}

fn expectText(ed: *const Editor, expected: []const u8) !void {
    const got = try currentText(ed, std.testing.allocator);
    defer std.testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

fn expectCursor(ed: *const Editor, row: usize, col: usize) !void {
    try testing.expectEqual(row, ed.cursor_row);
    try testing.expectEqual(col, ed.cursor_col);
}

test "normal horizontal and vertical motions with counts and desired column" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "0123456789\nab\nabcdefghij\n");
    defer ed.deinit();

    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "5l");
    try expectCursor(&ed, 0, 5);
    try feedString(&ed, "3h");
    try expectCursor(&ed, 0, 2);
    try feedString(&ed, "99l");
    try expectCursor(&ed, 0, 9); // stops on last char, not past EOL

    // j keeps desired display column even through a shorter line.
    try feedString(&ed, "j");
    try expectCursor(&ed, 1, 1);
    try feedString(&ed, "j");
    try expectCursor(&ed, 2, 9); // "ab" clamped want_col, restored on long line? no, want=9
    try feedString(&ed, "2k");
    try expectCursor(&ed, 0, 9);
    try feedString(&ed, "0");
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "$");
    try expectCursor(&ed, 0, 9);
    try feedString(&ed, "^");
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "G");
    try expectCursor(&ed, 2, 0);
    try feedString(&ed, "gg");
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "2G");
    try expectCursor(&ed, 1, 0); // first non-blank
    try feedString(&ed, "0");
    try expectCursor(&ed, 1, 0); // 0 is motion when no count
}

test "vertical motion desired column is display based with wide chars and tabs" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "a中b\n12345\n\tx\n");
    defer ed.deinit();
    // Move to 'b' (display col 3, byte col 4).
    try feedString(&ed, "l");
    try expectCursor(&ed, 0, 1);
    try feedString(&ed, "l");
    try expectCursor(&ed, 0, 4);
    try feedString(&ed, "j");
    try expectCursor(&ed, 1, 3); // display col 3 -> '4'
    try feedString(&ed, "j");
    try expectCursor(&ed, 2, 0); // tab occupies cols 0..3, target 3 snaps to tab start
    try feedString(&ed, "j"); // stays last line
    try expectCursor(&ed, 2, 0);
    try feedString(&ed, "k");
    try expectCursor(&ed, 1, 3);
}

test "word motions w b e across words, punctuation, Unicode and lines" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "foo bar.baz\n\n  中文字 end\nlast");
    defer ed.deinit();

    // Line 0: foo(0) bar(4) .(7) baz(8); line 2: 中(2) 文(5) 字(8) end(12..14).
    try feedString(&ed, "w");
    try expectCursor(&ed, 0, 4); // bar
    try feedString(&ed, "w");
    try expectCursor(&ed, 0, 7); // .
    try feedString(&ed, "w");
    try expectCursor(&ed, 0, 8); // baz
    try feedString(&ed, "w");
    try expectCursor(&ed, 1, 0); // empty line is a word stop
    try feedString(&ed, "w");
    try expectCursor(&ed, 2, 2); // 中
    try feedString(&ed, "w");
    try expectCursor(&ed, 2, 12); // e of "end"
    try feedString(&ed, "w");
    try expectCursor(&ed, 3, 0); // last

    try feedString(&ed, "b");
    try expectCursor(&ed, 2, 12);
    try feedString(&ed, "b");
    try expectCursor(&ed, 2, 2);
    try feedString(&ed, "b");
    try expectCursor(&ed, 0, 8);
    try feedString(&ed, "b");
    try expectCursor(&ed, 0, 7);
    try feedString(&ed, "b");
    try expectCursor(&ed, 0, 4);
    try feedString(&ed, "b");
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "b"); // no previous word: stays at start
    try expectCursor(&ed, 0, 0);

    // e motion from the start.
    try feedString(&ed, "e");
    try expectCursor(&ed, 0, 2); // foo
    try feedString(&ed, "e");
    try expectCursor(&ed, 0, 6); // bar
    try feedString(&ed, "e");
    try expectCursor(&ed, 0, 7); // .
    try feedString(&ed, "e");
    try expectCursor(&ed, 0, 10); // baz
    try feedString(&ed, "e");
    try expectCursor(&ed, 2, 8); // 字 (skips empty line and blanks)
    try feedString(&ed, "e");
    try expectCursor(&ed, 2, 14); // d of end
    try feedString(&ed, "e");
    try expectCursor(&ed, 3, 3); // end of last word
    try feedString(&ed, "e"); // no next word
    try expectCursor(&ed, 3, 3);
}

test "word motions with count and W big-word" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "one two three.four five");
    defer ed.deinit();
    try feedString(&ed, "2w");
    try expectCursor(&ed, 0, 8); // three
    try feedString(&ed, "b");
    try expectCursor(&ed, 0, 4); // two
    try feedString(&ed, "b");
    try expectCursor(&ed, 0, 0); // one
    try feedString(&ed, "3e");
    try expectCursor(&ed, 0, 12); // end of "three"
    try feedString(&ed, "0W");
    try expectCursor(&ed, 0, 4); // two
    try feedString(&ed, "W");
    try expectCursor(&ed, 0, 8); // three.four (one WORD)
    try feedString(&ed, "W");
    try expectCursor(&ed, 0, 19); // five
    try feedString(&ed, "0B");
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "W2B");
    try expectCursor(&ed, 0, 0);
}

test "find char f F t T ; , with counts" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "a-b-c-d-e\n");
    defer ed.deinit();
    // Positions: a0 -1 b2 -3 c4 -5 d6 -7 e8.
    try feedString(&ed, "f-");
    try expectCursor(&ed, 0, 1);
    try feedString(&ed, ";");
    try expectCursor(&ed, 0, 3);
    try feedString(&ed, "2;");
    try expectCursor(&ed, 0, 7);
    try feedString(&ed, ",");
    try expectCursor(&ed, 0, 5);
    try feedString(&ed, "F-");
    try expectCursor(&ed, 0, 3);
    try feedString(&ed, "0te"); // lands on the char before 'e' (the '-')
    try expectCursor(&ed, 0, 7);
    try feedString(&ed, "0fd");
    try expectCursor(&ed, 0, 6);
    try feedString(&ed, "0Te"); // no 'e' before cursor: no move
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "$T-"); // immediately after '-' is 'e' at end
    try expectCursor(&ed, 0, 8);
    try feedString(&ed, "0t-"); // '-' is immediately after cursor: stays
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "fz"); // not found: no move
    try expectCursor(&ed, 0, 0);
}

test "find with UTF-8 target character" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "ab中cd中e\n");
    defer ed.deinit();
    try feedString(&ed, "f中");
    try expectCursor(&ed, 0, 2);
    try feedString(&ed, ";");
    try expectCursor(&ed, 0, 7);
    try feedString(&ed, "F中");
    try expectCursor(&ed, 0, 2);
}

test "page, half-page and home/end motions" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "l0\nl1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\n");
    defer ed.deinit();
    ed.page_rows = 5;
    try feedString(&ed, "l");
    try expectCursor(&ed, 0, 1);
    try feedString(&ed, "\x04"); // Ctrl-D: half page = 2
    try expectCursor(&ed, 2, 1);
    try feedString(&ed, "\x06"); // Ctrl-F: page = 4
    try expectCursor(&ed, 6, 1);
    try feedString(&ed, "\x02"); // Ctrl-B
    try expectCursor(&ed, 2, 1);
    try feedString(&ed, "\x15"); // Ctrl-U
    try expectCursor(&ed, 0, 1);
    const pgdn: Key = .page_down;
    try ed.handleKey(pgdn);
    try expectCursor(&ed, 4, 1);
    try ed.handleKey(.end);
    try expectCursor(&ed, 4, 1);
    try ed.handleKey(.home);
    try expectCursor(&ed, 4, 0);
    try ed.handleKey(.page_up);
    try expectCursor(&ed, 0, 0);
}

test "insert mode typing unicode, enter, backspace, delete, tab, arrows" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "ab\ncd\n");
    defer ed.deinit();
    try feedString(&ed, "i");
    try testing.expectEqual(Mode.insert, ed.mode);
    try feedString(&ed, "X中");
    try expectText(&ed, "X中ab\ncd\n");
    try expectCursor(&ed, 0, 4);
    try ed.handleKey(.enter);
    try expectText(&ed, "X中\nab\ncd\n");
    try expectCursor(&ed, 1, 0);
    try feedString(&ed, "Z");
    try expectText(&ed, "X中\nZab\ncd\n");
    try ed.handleKey(.backspace);
    try expectText(&ed, "X中\nab\ncd\n");
    try ed.handleKey(.home);
    try ed.handleKey(.backspace); // at start joins with previous line
    try expectText(&ed, "X中ab\ncd\n");
    try expectCursor(&ed, 0, 4);
    try ed.handleKey(.end);
    try ed.handleKey(.delete); // at EOL joins next line
    try expectText(&ed, "X中abcd\n");
    try ed.handleKey(.home);
    try ed.handleKey(.right);
    try expectCursor(&ed, 0, 1);
    try ed.handleKey(.right);
    try expectCursor(&ed, 0, 4); // skips over 中's 3 bytes
    try ed.handleKey(.left);
    try expectCursor(&ed, 0, 1);
    try ed.handleKey(.tab); // display col 1 -> 3 spaces to reach tabstop 4
    try expectText(&ed, "X   中abcd\n");
    try expectCursor(&ed, 0, 4);
    try ed.handleKey(.escape);
    try testing.expectEqual(Mode.normal, ed.mode);
    try expectCursor(&ed, 0, 4); // start of 中, unchanged and valid
}

test "insert Enter splits in the middle of a line without duplicating text" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "hello world\n");
    defer ed.deinit();
    try feedString(&ed, "5li");
    try expectCursor(&ed, 0, 5);
    try ed.handleKey(.enter);
    try expectText(&ed, "hello\n world\n");
    try expectCursor(&ed, 1, 0);
    try feedString(&ed, "X");
    try expectText(&ed, "hello\nX world\n");
    try ed.handleKey(.enter);
    try feedString(&ed, "Y");
    try expectText(&ed, "hello\nX\nY world\n");
    try ed.handleKey(.escape);
    try expectCursor(&ed, 2, 1);
    try feedString(&ed, "u"); // whole insert session undone in one step
    try expectText(&ed, "hello world\n");
}

test "insert entry variants a I A o O and Esc without edits creates no undo" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "  hello\nworld\n");
    defer ed.deinit();

    try feedString(&ed, "A!");
    try ed.handleKey(.escape);
    try expectText(&ed, "  hello!\nworld\n");
    try feedString(&ed, "I>");
    try ed.handleKey(.escape);
    try expectText(&ed, "  >hello!\nworld\n");

    try feedString(&ed, "0a_"); // a after first space
    try ed.handleKey(.escape);
    try expectText(&ed, " _ >hello!\nworld\n");

    // Enter insert and leave without typing: must not add an undo step.
    const before_depth = ed.history.undoDepth();
    try feedString(&ed, "i");
    try ed.handleKey(.escape);
    try testing.expectEqual(before_depth, ed.history.undoDepth());

    // o opens line below and enters Insert.
    try feedString(&ed, "oNEW");
    try ed.handleKey(.escape);
    try expectText(&ed, " _ >hello!\nNEW\nworld\n");
    try expectCursor(&ed, 1, 2);

    // O opens above.
    try feedString(&ed, "Otop");
    try ed.handleKey(.escape);
    try expectText(&ed, " _ >hello!\ntop\nNEW\nworld\n");
    try expectCursor(&ed, 1, 2);
}

test "insert session is a single undo step and redo restores it" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "base\n");
    defer ed.deinit();
    try feedString(&ed, "A");
    try feedString(&ed, " 123");
    try ed.handleKey(.enter);
    try feedString(&ed, "more");
    try ed.handleKey(.escape);
    try expectText(&ed, "base 123\nmore\n");
    try testing.expect(ed.isModified());
    try testing.expectEqual(@as(usize, 1), ed.history.undoDepth());

    try feedString(&ed, "u");
    try expectText(&ed, "base\n");
    try testing.expect(!ed.isModified());
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "u");
    try testing.expect(std.mem.startsWith(u8, ed.messageText(), "Already at oldest"));

    try ed.handleKey(.{ .ctrl = 0x12 }); // Ctrl-R
    try expectText(&ed, "base 123\nmore\n");
    try testing.expect(ed.isModified());
    try expectCursor(&ed, 1, 3); // redo restores the post-edit cursor
}

test "o then typing is one undo step" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "one\ntwo\n");
    defer ed.deinit();
    try feedString(&ed, "oinserted");
    try ed.handleKey(.escape);
    try expectText(&ed, "one\ninserted\ntwo\n");
    try testing.expectEqual(@as(usize, 1), ed.history.undoDepth());
    try feedString(&ed, "u");
    try expectText(&ed, "one\ntwo\n");
    try expectCursor(&ed, 0, 0);
}

test "x X r ~ with counts and UTF-8 safety" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "a中bcd\n");
    defer ed.deinit();
    try feedString(&ed, "x");
    try expectText(&ed, "中bcd\n");
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "l");
    try expectCursor(&ed, 0, 3); // b
    try feedString(&ed, "2x");
    try expectText(&ed, "中d\n");
    try feedString(&ed, "X"); // delete 中 entirely
    try expectText(&ed, "d\n");
    try testing.expectEqualStrings("中", ed.register.lines.items[0].bytes.items);

    var ed2 = try newTestEditor(alloc, "abcdef\n");
    defer ed2.deinit();
    try feedString(&ed2, "2rZ");
    try expectText(&ed2, "ZZcdef\n");
    try expectCursor(&ed2, 0, 1);
    try feedString(&ed2, "r中");
    try expectText(&ed2, "Z中cdef\n");
    try expectCursor(&ed2, 0, 1);
    try feedString(&ed2, "0~");
    try expectText(&ed2, "z中cdef\n");
    try feedString(&ed2, "l3~");
    try expectText(&ed2, "z中CDEf\n");
    try expectCursor(&ed2, 0, 7); // on last char f
    // r with count longer than the remaining line does nothing.
    try feedString(&ed2, "9rQ");
    try expectText(&ed2, "z中CDEf\n");
}

test "operator motions dw db de d$ d0 dfx dtx and cw" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "foo bar baz\nsecond line\n");
    defer ed.deinit();
    try feedString(&ed, "dw");
    try expectText(&ed, "bar baz\nsecond line\n");
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "w");
    try expectCursor(&ed, 0, 4); // baz
    try feedString(&ed, "db");
    try expectText(&ed, "baz\nsecond line\n");
    try feedString(&ed, "de");
    try expectText(&ed, "\nsecond line\n");
    try feedString(&ed, "u");
    try expectText(&ed, "baz\nsecond line\n");
    try feedString(&ed, "$");
    try feedString(&ed, "d0");
    try expectText(&ed, "z\nsecond line\n"); // d0 is exclusive of the cursor char
    try feedString(&ed, "u");
    try expectText(&ed, "baz\nsecond line\n");

    var ed2 = try newTestEditor(alloc, "alpha beta gamma\n");
    defer ed2.deinit();
    try feedString(&ed2, "dfb");
    try expectText(&ed2, "eta gamma\n");
    try feedString(&ed2, "u");
    try feedString(&ed2, "dtb");
    try expectText(&ed2, "beta gamma\n");
    try feedString(&ed2, "u");
    try feedString(&ed2, "0fb");
    try feedString(&ed2, "dFx"); // x not found, no change
    try expectText(&ed2, "alpha beta gamma\n");
    try feedString(&ed2, "0dtg"); // delete up to (not including) the g in gamma
    try expectText(&ed2, "gamma\n");

    var ed3 = try newTestEditor(alloc, "one two three\n");
    defer ed3.deinit();
    try feedString(&ed3, "cwX");
    try expectText(&ed3, "X two three\n");
    try testing.expectEqual(Mode.insert, ed3.mode);
    try ed3.handleKey(.escape);
    // 2cw changes two words ("two three") in one go.
    try feedString(&ed3, "0w2cwY");
    try ed3.handleKey(.escape);
    try expectText(&ed3, "X Y\n");
    try feedString(&ed3, "0wcwZ");
    try ed3.handleKey(.escape);
    try expectText(&ed3, "X Z\n");
}

test "dw at end of line does not join next line, d2w can cross" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "one two\nthree four\n");
    defer ed.deinit();
    try feedString(&ed, "w");
    try expectCursor(&ed, 0, 4);
    try feedString(&ed, "dw");
    try expectText(&ed, "one \nthree four\n");
    try feedString(&ed, "u");

    var ed2 = try newTestEditor(alloc, "one two\nthree four\n");
    defer ed2.deinit();
    try feedString(&ed2, "w2dw");
    try expectText(&ed2, "one four\n");
}

test "dd with count, register linewise, p and P paste" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "l0\nl1\nl2\nl3\n");
    defer ed.deinit();
    try feedString(&ed, "j2dd");
    try expectText(&ed, "l0\nl3\n");
    try expectCursor(&ed, 1, 0);
    try testing.expect(ed.register.linewise);
    try testing.expectEqual(@as(usize, 2), ed.register.lines.items.len);
    try testing.expectEqualStrings("l1", ed.register.lines.items[0].bytes.items);
    try feedString(&ed, "p");
    try expectText(&ed, "l0\nl3\nl1\nl2\n");
    try feedString(&ed, "ggP");
    try expectText(&ed, "l1\nl2\nl0\nl3\nl1\nl2\n");

    // dd on the only line leaves an empty line; undo restores.
    var ed2 = try newTestEditor(alloc, "only\n");
    defer ed2.deinit();
    try feedString(&ed2, "dd");
    try expectText(&ed2, "\n"); // one empty line remains; eol flag is preserved
    try testing.expectEqual(@as(usize, 1), ed2.buffer.lineCount());
    try feedString(&ed2, "u");
    try expectText(&ed2, "only\n");
}

test "yy Y, yank charwise, p and P cursor semantics" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "abc\ndef\n");
    defer ed.deinit();
    try feedString(&ed, "yy");
    try testing.expect(ed.register.linewise);
    try feedString(&ed, "p"); // paste abc below
    try expectText(&ed, "abc\nabc\ndef\n");
    try expectCursor(&ed, 1, 0);
    try feedString(&ed, "jY"); // cursor on def, Y yanks it linewise
    try testing.expectEqualStrings("def", ed.register.lines.items[0].bytes.items);
    try feedString(&ed, "ggp");
    try expectText(&ed, "abc\ndef\nabc\ndef\n");
    // yw yanks "abc" charwise; P inserts before cursor, p after cursor.
    var ed2 = try newTestEditor(alloc, "abc def\n");
    defer ed2.deinit();
    try feedString(&ed2, "yw");
    try testing.expect(!ed2.register.linewise);
    try testing.expectEqualStrings("abc ", ed2.register.lines.items[0].bytes.items);
    try feedString(&ed2, "$p");
    try expectText(&ed2, "abc defabc \n");
    try feedString(&ed2, "gg0P");
    try expectText(&ed2, "abc abc defabc \n");
}

test "X p P with UTF-8 text" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "中文x\n");
    defer ed.deinit();
    try feedString(&ed, "x");
    try feedString(&ed, "p");
    try expectText(&ed, "文中x\n"); // after '文', before 'x'? cursor at 0, p inserts after first char
    try feedString(&ed, "u");
    try feedString(&ed, "P");
    try expectText(&ed, "中文x\n"); // P before '文' at col 0
}

test "D, C, s, S, J and counts" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "hello world\nsecond\nthird\n");
    defer ed.deinit();
    try feedString(&ed, "wD");
    try expectText(&ed, "hello \nsecond\nthird\n");
    try feedString(&ed, "j0CEND");
    try ed.handleKey(.escape);
    try expectText(&ed, "hello \nEND\nthird\n");
    try feedString(&ed, "SSTART");
    try ed.handleKey(.escape);
    try expectText(&ed, "hello \nSTART\nthird\n");
    try feedString(&ed, "gg0sX");
    try ed.handleKey(.escape);
    try expectText(&ed, "Xello \nSTART\nthird\n");

    var ed2 = try newTestEditor(alloc, "foo\n  bar\nbaz\nqux\n");
    defer ed2.deinit();
    try feedString(&ed2, "J");
    try expectText(&ed2, "foo bar\nbaz\nqux\n");
    try feedString(&ed2, "2J");
    try expectText(&ed2, "foo bar baz\nqux\n");
    try feedString(&ed2, "u");
    try expectText(&ed2, "foo bar\nbaz\nqux\n");
}

test "undo redo multi-step and branches" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "a\nb\n");
    defer ed.deinit();
    try feedString(&ed, "x");
    try expectText(&ed, "\nb\n");
    try feedString(&ed, "jx");
    try expectText(&ed, "\n\n");
    try feedString(&ed, "ggx"); // no-op on empty line
    try expectText(&ed, "\n\n");
    try feedString(&ed, "u");
    try expectText(&ed, "\nb\n");
    try feedString(&ed, "u");
    try expectText(&ed, "a\nb\n");
    try testing.expect(!ed.isModified());
    try feedString(&ed, "\x12\x12"); // redo twice
    try expectText(&ed, "\n\n");
    try feedString(&ed, "u");
    try feedString(&ed, "ggOnew");
    try ed.handleKey(.escape);
    try expectText(&ed, "new\n\nb\n");
    // Redo branch was cleared by the new edit.
    try ed.handleKey(.{ .ctrl = 0x12 });
    try expectText(&ed, "new\n\nb\n");
    try testing.expect(std.mem.startsWith(u8, ed.messageText(), "Already at newest"));
}

test "modified flag semantics across save, undo and redo" {
    const alloc = std.testing.allocator;
    const path = try file_mod.uniqueTempPath(alloc, "modified");
    defer alloc.free(path);
    const pz = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(pz);
    defer _ = std.c.unlink(pz.ptr);

    var ed = try Editor.create(alloc, path, false);
    defer ed.deinit();
    try testing.expect(!ed.isModified());
    try testing.expect(std.mem.indexOf(u8, ed.messageText(), "[New]") != null);

    try feedString(&ed, "ihello");
    try ed.handleKey(.escape);
    try testing.expect(ed.isModified());
    try feedString(&ed, ":w\r");
    try testing.expect(!ed.isModified());
    try testing.expectEqualStrings("\"", ed.messageText()[0..1]);
    const disk = try file_mod.loadFile(alloc, path);
    defer alloc.free(disk.data);
    try testing.expectEqualStrings("hello", disk.data);

    try feedString(&ed, "A world");
    try ed.handleKey(.escape);
    try testing.expect(ed.isModified());
    try feedString(&ed, ":w\r");
    try testing.expect(!ed.isModified());
    try feedString(&ed, "u");
    try testing.expect(ed.isModified()); // back to "hello", differs from saved "hello world"
    {
        const tmp = try currentText(&ed, alloc);
        defer alloc.free(tmp);
        try testing.expectEqualStrings("hello", tmp);
    }
    try ed.handleKey(.{ .ctrl = 0x12 }); // redo back to the saved state
    try testing.expect(!ed.isModified());
    try feedString(&ed, "u"); // current "hello" (rev older than saved)
    try feedString(&ed, "A!"); // new branch edit after undo gets a fresh revision
    try ed.handleKey(.escape);
    try testing.expect(ed.isModified());
    try feedString(&ed, "u"); // undo new edit: back to "hello", still != saved
    try testing.expect(ed.isModified());
    try testing.expectEqual(@as(usize, 1), ed.history.redoDepth());
    try ed.handleKey(.{ .ctrl = 0x12 }); // redo "!"
    try testing.expect(ed.isModified());
    try feedString(&ed, ":w\r");
    try testing.expect(!ed.isModified());
    try feedString(&ed, "u");
    try testing.expect(ed.isModified()); // reverting the saved edit must flag modified
    try ed.handleKey(.{ .ctrl = 0x12 });
    try testing.expect(!ed.isModified()); // redo exactly onto the saved revision
}

test "visual char selection yank delete change and UTF-8" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "abc中def\nxyz\n");
    defer ed.deinit();
    try feedString(&ed, "vlly");
    try testing.expectEqualStrings("abc", ed.register.lines.items[0].bytes.items);
    try expectCursor(&ed, 0, 0);
    try testing.expectEqual(Mode.normal, ed.mode);
    try feedString(&ed, "v2ld");
    try expectText(&ed, "中def\nxyz\n");
    try expectCursor(&ed, 0, 0);
    try testing.expectEqualStrings("abc", ed.register.lines.items[0].bytes.items);
    try feedString(&ed, "u");
    try expectText(&ed, "abc中def\nxyz\n");

    // Select from 'c' through 'e' across lines and delete: "c\nde" goes away.
    var ed2 = try newTestEditor(alloc, "abc\ndef\nghi\n");
    defer ed2.deinit();
    try feedString(&ed2, "llvjhd");
    try expectText(&ed2, "abf\nghi\n");
    try expectCursor(&ed2, 0, 2); // on 'f'
    try feedString(&ed2, "u");
    try expectText(&ed2, "abc\ndef\nghi\n");

    // Change selection (a..e across two lines) enters insert and is one undo step.
    try feedString(&ed2, "gg0vjlcNEW");
    try testing.expectEqual(Mode.insert, ed2.mode);
    try expectText(&ed2, "NEWf\nghi\n");
    try ed2.handleKey(.escape);
    try expectText(&ed2, "NEWf\nghi\n");
    try feedString(&ed2, "u");
    try expectText(&ed2, "abc\ndef\nghi\n");

    // Visual selection of a wide character deletes the whole character.
    var ed3 = try newTestEditor(alloc, "a中b\n");
    defer ed3.deinit();
    try feedString(&ed3, "lvd");
    try expectText(&ed3, "ab\n");
}

test "visual line selection, o swap, V switching and indent" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "  one\ntwo\nthree\nfour\n");
    defer ed.deinit();
    try feedString(&ed, "Vjd");
    try expectText(&ed, "three\nfour\n");
    try expectCursor(&ed, 0, 0);
    try testing.expect(ed.register.linewise);
    try testing.expectEqual(@as(usize, 2), ed.register.lines.items.len);
    try feedString(&ed, "u");
    try expectText(&ed, "  one\ntwo\nthree\nfour\n");

    // o swaps the active end of the selection.
    try feedString(&ed, "ggjVjo");
    try expectCursor(&ed, 1, 2);
    try ed.handleKey(.escape);
    try feedString(&ed, "ggjVky");
    try testing.expect(ed.register.linewise);
    try testing.expectEqual(@as(usize, 2), ed.register.lines.items.len);
    try testing.expectEqualStrings("  one", ed.register.lines.items[0].bytes.items);
    try testing.expectEqualStrings("two", ed.register.lines.items[1].bytes.items);

    // Visual line change: replace "three" with a typed line.
    try feedString(&ed, "jjVcXX");
    try ed.handleKey(.escape);
    try expectText(&ed, "  one\ntwo\nXX\nfour\n");

    // Indent / outdent visual lines.
    try feedString(&ed, "ggVj>");
    try expectText(&ed, "      one\n    two\nXX\nfour\n");
    try feedString(&ed, "ggVj<");
    try expectText(&ed, "  one\ntwo\nXX\nfour\n");

    // >> and << on current line.
    try feedString(&ed, "3G>>");
    try expectText(&ed, "  one\ntwo\n    XX\nfour\n");
    try feedString(&ed, "<<");
    try expectText(&ed, "  one\ntwo\nXX\nfour\n");
}

test "search forward, backward, n/N, wrap and not found" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "foo bar foo\nbaz foo\nqux\nfoo end\n");
    defer ed.deinit();
    try feedString(&ed, "/foo\r");
    try expectCursor(&ed, 0, 8); // next occurrence after cursor
    try feedString(&ed, "n");
    try expectCursor(&ed, 1, 4);
    try feedString(&ed, "n");
    try expectCursor(&ed, 3, 0);
    try feedString(&ed, "n");
    try expectCursor(&ed, 0, 0); // wrap
    try feedString(&ed, "N");
    try expectCursor(&ed, 3, 0);
    try feedString(&ed, "?foo\r");
    try expectCursor(&ed, 1, 4);
    try feedString(&ed, "n");
    try expectCursor(&ed, 0, 8);
    try feedString(&ed, "n");
    try expectCursor(&ed, 0, 0);
    try feedString(&ed, "N"); // opposite of backward = forward
    try expectCursor(&ed, 0, 8);

    try feedString(&ed, "/foo\r"); // from (0,8) wraps to the next match at (1,4)
    try expectCursor(&ed, 1, 4);
    // Empty search repeats the last pattern and direction.
    try feedString(&ed, "/\r");
    try expectCursor(&ed, 3, 0);
    // Failing search keeps the cursor and reports E486.
    try feedString(&ed, "/notfound\r");
    try testing.expect(std.mem.startsWith(u8, ed.messageText(), "E486: Pattern not found"));
    try expectCursor(&ed, 3, 0);
    try testing.expectEqual(Mode.normal, ed.mode);

    // Esc cancels a search prompt without moving.
    try feedString(&ed, "/xyz");
    try expectCursor(&ed, 3, 0);
    try testing.expectEqual(Mode.search, ed.mode);
    try feedString(&ed, "\x1b");
    try testing.expectEqual(Mode.normal, ed.mode);
    try expectCursor(&ed, 3, 0);
}

test "search prompt editing with backspace, arrows, UTF-8 and unicode pattern" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "hello\n中文 test 中文\n");
    defer ed.deinit();
    try feedString(&ed, "/中x");
    try ed.handleKey(.backspace);
    try feedString(&ed, "文\r");
    try expectCursor(&ed, 1, 0);
    // Prompt editing: insert at middle with arrows.
    try feedString(&ed, "/");
    try feedString(&ed, "ab");
    try ed.handleKey(.left);
    try feedString(&ed, "Z");
    try testing.expectEqualStrings("aZb", ed.cmdline.items);
    try ed.handleKey(.delete);
    try testing.expectEqualStrings("aZ", ed.cmdline.items);
    try ed.handleKey(.home);
    try feedString(&ed, "_");
    try testing.expectEqualStrings("_aZ", ed.cmdline.items);
    try ed.handleKey(.escape);
    try testing.expectEqual(Mode.normal, ed.mode);

    // Search for "hello" starting at row 1 wraps upward.
    try feedString(&ed, "/hello\r");
    try expectCursor(&ed, 0, 0);
}

test "ex command line editing, goto, set and errors" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "l1\nl2\nl3\nl4\n");
    defer ed.deinit();
    try feedString(&ed, ":3\r");
    try expectCursor(&ed, 2, 0);
    try feedString(&ed, ":$");
    try ed.handleKey(.enter);
    try expectCursor(&ed, 3, 0);
    try feedString(&ed, ":99\r");
    try expectCursor(&ed, 3, 0); // clamped
    try feedString(&ed, ":set nonumber\r");
    try testing.expect(!ed.show_number);
    try feedString(&ed, ":set number\r");
    try testing.expect(ed.show_number);
    try feedString(&ed, ":set tabstop=8\r");
    try testing.expectEqual(@as(usize, 8), ed.tabstop);
    try feedString(&ed, ":set ts=0\r");
    try testing.expectEqual(@as(usize, 8), ed.tabstop);
    try testing.expect(std.mem.startsWith(u8, ed.messageText(), "E474"));
    try feedString(&ed, ":set bogus\r");
    try testing.expect(std.mem.startsWith(u8, ed.messageText(), "E518"));
    try feedString(&ed, ":set wrap\r");
    try testing.expect(ed.wrap);
    try feedString(&ed, ":set nowrap\r");
    try testing.expect(!ed.wrap);
    try feedString(&ed, ":bogus\r");
    try testing.expect(std.mem.startsWith(u8, ed.messageText(), "E492"));
    try feedString(&ed, ":w\r");
    try testing.expect(std.mem.startsWith(u8, ed.messageText(), "E32"));
    try testing.expect(!ed.quit_requested);

    // Command prompt editing like search.
    try feedString(&ed, ":set nonumb");
    try feedString(&ed, "er");
    try testing.expectEqualStrings("set nonumber", ed.cmdline.items);
    try ed.handleKey(.enter);
    try testing.expect(!ed.show_number);
    try feedString(&ed, ":tab");
    try feedString(&ed, "stop=2");
    try ed.handleKey(.home);
    try feedString(&ed, "set ");
    try ed.handleKey(.enter);
    try testing.expectEqual(@as(usize, 2), ed.tabstop);
}

test "ex quit, edit, write and unsaved change guards" {
    const alloc = std.testing.allocator;
    const path_a = try file_mod.uniqueTempPath(alloc, "ex-a");
    defer alloc.free(path_a);
    const path_b = try file_mod.uniqueTempPath(alloc, "ex-b");
    defer alloc.free(path_b);
    const z_a = try alloc.dupeSentinel(u8, path_a, 0);
    defer alloc.free(z_a);
    const z_b = try alloc.dupeSentinel(u8, path_b, 0);
    defer alloc.free(z_b);
    defer _ = std.c.unlink(z_a.ptr);
    defer _ = std.c.unlink(z_b.ptr);

    // Create file A on disk and B with different content.
    try file_mod.saveAtomic(alloc, path_a, "alpha\n", .{});
    try file_mod.saveAtomic(alloc, path_b, "beta\n", .{});

    var ed = try Editor.create(alloc, path_a, false);
    defer ed.deinit();
    try testing.expectEqualStrings("alpha", ed.buffer.line(0));

    // :q quits an unmodified buffer.
    try feedString(&ed, ":q\r");
    try testing.expect(ed.quit_requested);

    var ed2 = try Editor.create(alloc, path_a, false);
    defer ed2.deinit();
    try feedString(&ed2, "x");
    try testing.expect(ed2.isModified());
    try feedString(&ed2, ":q\r");
    try testing.expect(!ed2.quit_requested);
    try testing.expect(std.mem.startsWith(u8, ed2.messageText(), "E37"));
    try feedString(&ed2, ":e " ++ "placeholder");
    // Above command is unknown file; still modified, must be refused with E37.
    try feedString(&ed2, "\x1b"); // leave any prompt state
    try feedString(&ed2, ":e\r"); // no bang, modified
    try testing.expect(std.mem.startsWith(u8, ed2.messageText(), "E37"));
    // :e! discards changes and reloads the current file.
    try feedString(&ed2, ":e!\r");
    try testing.expectEqualStrings("alpha", ed2.buffer.line(0));
    try testing.expect(!ed2.isModified());
    try testing.expectEqual(Mode.normal, ed2.mode);
    try testing.expect(std.mem.startsWith(u8, ed2.messageText(), "\"vela-ed-ex-a-"));

    // :e other file, then :q! with modifications.
    const edit_b = try std.fmt.allocPrint(alloc, ":e {s}\r", .{path_b});
    defer alloc.free(edit_b);
    try feedString(&ed2, edit_b);
    try testing.expectEqualStrings("beta", ed2.buffer.line(0));
    try testing.expectEqualStrings(path_b, ed2.filename.?);
    try testing.expect(std.mem.startsWith(u8, ed2.messageText(), "\"vela-ed-ex-b-"));
    try testing.expect(std.mem.endsWith(u8, ed2.messageText(), " [New]") == false);
    try feedString(&ed2, "x");
    try feedString(&ed2, ":q!\r");
    try testing.expect(ed2.quit_requested);

    // :wq writes and quits; verify on disk.
    var ed3 = try Editor.create(alloc, path_a, false);
    defer ed3.deinit();
    try feedString(&ed3, "A!\x1b:wq\r");
    try testing.expect(ed3.quit_requested);
    const disk = try file_mod.loadFile(alloc, path_a);
    defer alloc.free(disk.data);
    try testing.expectEqualStrings("alpha!\n", disk.data);

    // :x on an unmodified buffer quits without touching disk.
    var ed4 = try Editor.create(alloc, path_a, false);
    defer ed4.deinit();
    try feedString(&ed4, ":x\r");
    try testing.expect(ed4.quit_requested);

    // :x on a modified buffer writes then quits.
    var ed5 = try Editor.create(alloc, path_a, false);
    defer ed5.deinit();
    try feedString(&ed5, "x:x\r");
    try testing.expect(ed5.quit_requested);
    const disk2 = try file_mod.loadFile(alloc, path_a);
    defer alloc.free(disk2.data);
    try testing.expectEqualStrings("lpha!\n", disk2.data);

    // :w with a path saves as and remembers the name.
    const path_c = try file_mod.uniqueTempPath(alloc, "ex-c");
    defer alloc.free(path_c);
    const z_c = try alloc.dupeSentinel(u8, path_c, 0);
    defer alloc.free(z_c);
    defer _ = std.c.unlink(z_c.ptr);
    var ed6 = try Editor.init(alloc);
    defer ed6.deinit();
    try feedString(&ed6, "inew file");
    try ed6.handleKey(.escape);
    const write_c = try std.fmt.allocPrint(alloc, ":w {s}\r", .{path_c});
    defer alloc.free(write_c);
    try feedString(&ed6, write_c);
    try testing.expectEqualStrings(path_c, ed6.filename.?);
    try testing.expect(!ed6.isModified());
    const disk3 = try file_mod.loadFile(alloc, path_c);
    defer alloc.free(disk3.data);
    try testing.expectEqualStrings("new file", disk3.data);
}

test "readonly flag requires :w! to save" {
    const alloc = std.testing.allocator;
    const path = try file_mod.uniqueTempPath(alloc, "readonly");
    defer alloc.free(path);
    const pz = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(pz);
    defer _ = std.c.unlink(pz.ptr);
    try file_mod.saveAtomic(alloc, path, "orig\n", .{});

    var ed = try Editor.create(alloc, path, true);
    defer ed.deinit();
    try testing.expect(ed.readonly);
    try feedString(&ed, "x:w\r");
    try testing.expect(std.mem.startsWith(u8, ed.messageText(), "E45"));
    try testing.expect(ed.isModified());
    try feedString(&ed, ":w!\r");
    try testing.expect(!ed.isModified());
    const disk = try file_mod.loadFile(alloc, path);
    defer alloc.free(disk.data);
    try testing.expectEqualStrings("rig\n", disk.data);
}

test "write failure shows error, keeps modified flag and buffer" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "data\n");
    defer ed.deinit();
    try feedString(&ed, "x");
    try feedString(&ed, ":w /no/such/directory-vela/file.txt\r");
    try testing.expect(std.mem.startsWith(u8, ed.messageText(), "E514"));
    try testing.expect(ed.message_error);
    try testing.expect(ed.isModified());
    try expectText(&ed, "ata\n");
    try testing.expect(!ed.quit_requested);
}

test "nonexistent file opens new buffer and :w creates it" {
    const alloc = std.testing.allocator;
    const path = try file_mod.uniqueTempPath(alloc, "newbuf");
    defer alloc.free(path);
    const pz = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(pz);
    defer _ = std.c.unlink(pz.ptr);

    var ed = try Editor.create(alloc, path, false);
    defer ed.deinit();
    try testing.expectEqual(@as(usize, 1), ed.buffer.lineCount());
    try testing.expectEqualStrings("", ed.buffer.line(0));
    try testing.expectEqualStrings(path, ed.filename.?);
    try testing.expect(std.mem.indexOf(u8, ed.messageText(), "[New]") != null);
    try testing.expect(!ed.isModified());
    try feedString(&ed, "i你好\x1b:w\r");
    try testing.expect(!ed.isModified());
    const disk = try file_mod.loadFile(alloc, path);
    defer alloc.free(disk.data);
    try testing.expectEqualStrings("你好", disk.data);
}

test "help overlay opens, scrolls and closes" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "text\n");
    defer ed.deinit();
    ed.page_rows = 10;
    try feedString(&ed, ":help\r");
    try testing.expect(ed.show_help);
    try testing.expectEqual(Mode.normal, ed.mode);
    try feedString(&ed, "jj");
    try testing.expectEqual(@as(usize, 2), ed.help_scroll);
    try ed.handleKey(.page_down);
    try testing.expect(ed.help_scroll > 2);
    try feedString(&ed, "g");
    try testing.expectEqual(@as(usize, 0), ed.help_scroll);
    try feedString(&ed, "q");
    try testing.expect(!ed.show_help);
    try testing.expectEqualStrings("text", ed.buffer.line(0));
    // :help then Esc
    try feedString(&ed, ":help\r\x1b");
    try testing.expect(!ed.show_help);
}

test "bracketed paste inserts text and returns to normal" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "ab\n");
    defer ed.deinit();
    try feedString(&ed, "l");
    try feedString(&ed, "\x1b[200~hello\nworld\x1b[201~");
    try expectText(&ed, "ahello\nworldb\n");
    try testing.expectEqual(Mode.normal, ed.mode);
    try testing.expect(!ed.pasting);
    try testing.expectEqual(@as(usize, 1), ed.history.undoDepth());
    try feedString(&ed, "u");
    try expectText(&ed, "ab\n");
}

test "cursor byte columns with UTF-8 and clamp after edit" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "中文ab\n");
    defer ed.deinit();
    try feedString(&ed, "l");
    try expectCursor(&ed, 0, 3);
    try feedString(&ed, "l");
    try expectCursor(&ed, 0, 6);
    try feedString(&ed, "x");
    try expectText(&ed, "中文b\n");
    try expectCursor(&ed, 0, 6);
    try feedString(&ed, "x");
    try expectText(&ed, "中文\n");
    try expectCursor(&ed, 0, 3); // clamped to start of last character
    try feedString(&ed, "x");
    try expectText(&ed, "中\n");
    try expectCursor(&ed, 0, 0);
    // Undo restores the pre-edit text and cursor (which was on 文).
    try feedString(&ed, "u");
    try expectText(&ed, "中文\n");
    try expectCursor(&ed, 0, 3);
}

test "viewport horizontal and vertical scrolling helper" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "0123456789abcdefghij\n第二行内容比较长一些\nthird\nfourth\n");
    defer ed.deinit();
    try feedString(&ed, "$");
    ed.scrollToCursorNowrap(2, 10);
    try testing.expect(ed.left_col > 0);
    try testing.expectEqual(@as(usize, 0), ed.top_line);
    // Cursor display column must be within the viewport.
    const dc = unicode.displayCol(ed.currentLine(), ed.cursor_col, ed.tabstop);
    try testing.expect(dc >= ed.left_col and dc < ed.left_col + 10);
    try feedString(&ed, "G");
    ed.scrollToCursorNowrap(2, 10);
    try testing.expect(ed.top_line >= 2);
    try feedString(&ed, "gg");
    ed.scrollToCursorNowrap(2, 10);
    try testing.expectEqual(@as(usize, 0), ed.top_line);
    try testing.expectEqual(@as(usize, 0), ed.left_col);

    // Wide characters count as two cells for horizontal adjustments.
    try feedString(&ed, "j$");
    ed.scrollToCursorNowrap(2, 10);
    const dc2 = unicode.displayCol(ed.currentLine(), ed.cursor_col, ed.tabstop);
    try testing.expect(dc2 >= ed.left_col and dc2 + 1 <= ed.left_col + 10);
}

test "expanded tests for syntax module are referenced" {
    // Keep the syntax import used from this module's tests too.
    try testing.expectEqual(syntax.Lang.zig, syntax.langForFilename("x.zig"));
}

test "deleteCharRange handles multi-line register pasting" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "abcdef\nghijkl\nmnop\n");
    defer ed.deinit();
    // Select from 'c' (row 0, col 2) through 'j' (row 1, col 3) inclusive.
    try feedString(&ed, "llvjld");
    try expectText(&ed, "abkl\nmnop\n");
    try testing.expectEqual(@as(usize, 2), ed.register.lines.items.len);
    try testing.expectEqualStrings("cdef", ed.register.lines.items[0].bytes.items);
    try testing.expectEqualStrings("ghij", ed.register.lines.items[1].bytes.items);
    // Pasting charwise multi-line inserts the register lines into the current line.
    try feedString(&ed, "gg$P");
    try expectText(&ed, "abkcdef\nghijl\nmnop\n");
    try feedString(&ed, "u");
    try expectText(&ed, "abkl\nmnop\n");
}

test "counts on paste, D and operator multiplication" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "one\ntwo\nthree\n");
    defer ed.deinit();
    try feedString(&ed, "yy3p");
    try expectText(&ed, "one\none\none\none\ntwo\nthree\n");
    try expectCursor(&ed, 1, 0);
    try feedString(&ed, "u"); // the whole 3p is one undo step
    try expectText(&ed, "one\ntwo\nthree\n");

    var ed2 = try newTestEditor(alloc, "abc def\n");
    defer ed2.deinit();
    try feedString(&ed2, "yw2p");
    try expectText(&ed2, "aabc abc bc def\n");
    try feedString(&ed2, "u");
    try expectText(&ed2, "abc def\n");
    try feedString(&ed2, "2P");
    try expectText(&ed2, "abc abc abc def\n");

    var ed3 = try newTestEditor(alloc, "one two three four five six\n");
    defer ed3.deinit();
    try feedString(&ed3, "2d2w");
    try expectText(&ed3, "five six\n");

    var ed4 = try newTestEditor(alloc, "hello world\nsecond line\nthird\n");
    defer ed4.deinit();
    try feedString(&ed4, "6l2D");
    try expectText(&ed4, "hello \nthird\n");
    try feedString(&ed4, "u");
    try expectText(&ed4, "hello world\nsecond line\nthird\n");
}

test "indent operators with motions and counts" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "a\nb\n\nc\n");
    defer ed.deinit();
    try feedString(&ed, ">j");
    try expectText(&ed, "    a\n    b\n\nc\n");
    try feedString(&ed, "u");
    try expectText(&ed, "a\nb\n\nc\n");
    try feedString(&ed, ">>");
    try expectText(&ed, "    a\nb\n\nc\n");
    try feedString(&ed, "<<");
    try expectText(&ed, "a\nb\n\nc\n");
    try feedString(&ed, "<<");
    try expectText(&ed, "a\nb\n\nc\n"); // no-op outdent does not change text
    try feedString(&ed, "3G>>");
    try expectText(&ed, "a\nb\n\nc\n"); // empty lines are left untouched
}

test "multi-line visual change and paste undo grouping" {
    const alloc = std.testing.allocator;
    var ed = try newTestEditor(alloc, "aaa\nbbb\nccc\n");
    defer ed.deinit();
    try feedString(&ed, "vjy");
    try testing.expectEqual(@as(usize, 2), ed.register.lines.items.len);
    try testing.expectEqualStrings("aaa", ed.register.lines.items[0].bytes.items);
    try testing.expectEqualStrings("b", ed.register.lines.items[1].bytes.items);
    try feedString(&ed, "G$p"); // charwise multi-line paste, undoable as one step
    try expectText(&ed, "aaa\nbbb\ncccaaa\nb\n");
    try feedString(&ed, "u");
    try expectText(&ed, "aaa\nbbb\nccc\n");
}

test "save preserves trailing newline and empty-file semantics" {
    const alloc = std.testing.allocator;
    const path = try file_mod.uniqueTempPath(alloc, "eol");
    defer alloc.free(path);
    const pz = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(pz);
    defer _ = std.c.unlink(pz.ptr);

    // No trailing newline in the original file.
    try file_mod.saveAtomic(alloc, path, "alpha\nbeta", .{});
    {
        var ed = try Editor.create(alloc, path, false);
        defer ed.deinit();
        try testing.expect(!ed.buffer.trailing_newline);
        try feedString(&ed, "GA!\x1b:w\r");
        try testing.expect(!ed.isModified());
    }
    {
        const disk = try file_mod.loadFile(alloc, path);
        defer alloc.free(disk.data);
        try testing.expectEqualStrings("alpha\nbeta!", disk.data);
    }

    // Trailing newline in the original file is preserved.
    try file_mod.saveAtomic(alloc, path, "one\ntwo\n", .{});
    {
        var ed = try Editor.create(alloc, path, false);
        defer ed.deinit();
        try testing.expect(ed.buffer.trailing_newline);
        try feedString(&ed, "GA!\x1b:w\r");
        try testing.expect(!ed.isModified());
    }
    {
        const disk = try file_mod.loadFile(alloc, path);
        defer alloc.free(disk.data);
        try testing.expectEqualStrings("one\ntwo!\n", disk.data);
    }

    // Empty file stays empty after load and save.
    try file_mod.saveAtomic(alloc, path, "", .{});
    {
        var ed = try Editor.create(alloc, path, false);
        defer ed.deinit();
        try testing.expectEqual(@as(usize, 1), ed.buffer.lineCount());
        try testing.expectEqualStrings("", ed.buffer.line(0));
        try feedString(&ed, ":w\r");
        try testing.expect(!ed.isModified());
        try testing.expect(std.mem.indexOf(u8, ed.messageText(), "\"vela-ed-eol-") != null);
    }
    {
        const disk = try file_mod.loadFile(alloc, path);
        defer alloc.free(disk.data);
        try testing.expectEqualStrings("", disk.data);
    }
}
