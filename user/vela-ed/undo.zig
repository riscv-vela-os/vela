//! Snapshot-based undo/redo history with a byte budget.
//!
//! A lightweight modal editor values correctness over micro-optimised diffs:
//! every undo step is a deep copy of the buffer plus cursor/view state.  This
//! makes every operation (including multi-line visual edits and insert
//! sessions) undoable with exactly the same battle-tested code path.  The
//! history is bounded by `max_bytes`; the oldest snapshots are evicted first.

const std = @import("std");
const buffer_mod = @import("buffer.zig");
const Buffer = buffer_mod.Buffer;
const Line = buffer_mod.Line;

pub const default_max_bytes: usize = 16 * 1024 * 1024;

pub const Snapshot = struct {
    buffer: Buffer,
    row: usize = 0,
    col: usize = 0,
    rev: u64 = 0,
    top_line: usize = 0,
    left_col: usize = 0,
    want_col: ?usize = null,

    pub fn deinit(self: *Snapshot) void {
        self.buffer.deinit();
        self.* = undefined;
    }

    pub fn byteSize(self: *const Snapshot) usize {
        // Approximate real heap footprint: capacities of the line list and of
        // each line's byte buffer, plus the snapshot struct itself.
        var total: usize = @sizeOf(Snapshot) + self.buffer.lines.capacity * @sizeOf(Line);
        for (self.buffer.lines.items) |*ln| total += ln.bytes.capacity;
        return total;
    }
};

pub const History = struct {
    alloc: std.mem.Allocator,
    undo_stack: std.ArrayList(Snapshot) = .empty,
    redo_stack: std.ArrayList(Snapshot) = .empty,
    undo_bytes: usize = 0,
    redo_bytes: usize = 0,
    max_bytes: usize = default_max_bytes,

    pub fn init(alloc: std.mem.Allocator) History {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *History) void {
        self.clearUndo();
        self.clearRedo();
        self.undo_stack.deinit(self.alloc);
        self.redo_stack.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn clearUndo(self: *History) void {
        for (self.undo_stack.items) |*snap| snap.deinit();
        self.undo_stack.clearRetainingCapacity();
        self.undo_bytes = 0;
    }

    pub fn clearRedo(self: *History) void {
        for (self.redo_stack.items) |*snap| snap.deinit();
        self.redo_stack.clearRetainingCapacity();
        self.redo_bytes = 0;
    }

    fn trimUndo(self: *History) void {
        // Always keep the most recent snapshot, even if a single snapshot is
        // larger than the configured budget.
        while (self.undo_bytes > self.max_bytes and self.undo_stack.items.len > 1) {
            var oldest = self.undo_stack.orderedRemove(0);
            self.undo_bytes -= oldest.byteSize();
            oldest.deinit();
        }
    }

    /// Record a snapshot of the state *before* a new change.  Any redo branch
    /// is discarded, matching Vim's behavior.
    pub fn pushUndo(self: *History, snap: Snapshot) std.mem.Allocator.Error!void {
        self.clearRedo();
        const size = snap.byteSize();
        errdefer {
            var s = snap;
            s.deinit();
        }
        try self.undo_stack.append(self.alloc, snap);
        self.undo_bytes += size;
        self.trimUndo();
    }

    /// Pop the most recent undo snapshot and store `current` for redo.
    /// Returns null if there is nothing to undo (current is not consumed).
    pub fn popUndo(self: *History, current: Snapshot) std.mem.Allocator.Error!?Snapshot {
        if (self.undo_stack.items.len == 0) return null;
        const cur_size = current.byteSize();
        try self.redo_stack.append(self.alloc, current);
        const snap = self.undo_stack.pop().?;
        self.undo_bytes -= snap.byteSize();
        self.redo_bytes += cur_size;
        return snap;
    }

    /// Pop the most recent redo snapshot and store `current` for undo.
    /// Returns null if there is nothing to redo (current is not consumed).
    pub fn popRedo(self: *History, current: Snapshot) std.mem.Allocator.Error!?Snapshot {
        if (self.redo_stack.items.len == 0) return null;
        const cur_size = current.byteSize();
        try self.undo_stack.append(self.alloc, current);
        self.undo_bytes += cur_size;
        const snap = self.redo_stack.pop().?;
        self.redo_bytes -= snap.byteSize();
        self.trimUndo();
        return snap;
    }

    pub fn canUndo(self: *const History) bool {
        return self.undo_stack.items.len > 0;
    }

    pub fn canRedo(self: *const History) bool {
        return self.redo_stack.items.len > 0;
    }

    pub fn undoDepth(self: *const History) usize {
        return self.undo_stack.items.len;
    }

    pub fn redoDepth(self: *const History) usize {
        return self.redo_stack.items.len;
    }
};

fn makeSnap(alloc: std.mem.Allocator, text: []const u8, rev: u64) !Snapshot {
    return .{
        .buffer = try Buffer.fromBytes(alloc, text),
        .rev = rev,
    };
}

test "push, pop and redo basic flow" {
    const alloc = std.testing.allocator;
    var hist = History.init(alloc);
    defer hist.deinit();

    try hist.pushUndo(try makeSnap(alloc, "v1", 1));
    try std.testing.expect(hist.canUndo());
    try std.testing.expect(!hist.canRedo());
    try std.testing.expectEqual(@as(usize, 1), hist.undoDepth());

    const cur = try makeSnap(alloc, "v2", 2);
    const undone = (try hist.popUndo(cur)).?;
    defer {
        var s = undone;
        s.deinit();
    }
    try std.testing.expectEqualStrings("v1", undone.buffer.line(0));
    try std.testing.expect(!hist.canUndo());
    try std.testing.expect(hist.canRedo());
    try std.testing.expectEqual(@as(usize, 1), hist.redoDepth());

    const cur2 = try makeSnap(alloc, "v1", 1);
    const redone = (try hist.popRedo(cur2)).?;
    defer {
        var s = redone;
        s.deinit();
    }
    try std.testing.expectEqualStrings("v2", redone.buffer.line(0));
    try std.testing.expect(hist.canUndo());
    try std.testing.expect(!hist.canRedo());
}

test "empty pop returns null and does not consume" {
    const alloc = std.testing.allocator;
    var hist = History.init(alloc);
    defer hist.deinit();
    var cur = try makeSnap(alloc, "x", 1);
    defer cur.deinit();
    try std.testing.expect((try hist.popUndo(cur)) == null);
    try std.testing.expect((try hist.popRedo(cur)) == null);
    try std.testing.expectEqualStrings("x", cur.buffer.line(0));
}

test "new undo clears redo branch" {
    const alloc = std.testing.allocator;
    var hist = History.init(alloc);
    defer hist.deinit();
    try hist.pushUndo(try makeSnap(alloc, "a", 1));
    const cur = try makeSnap(alloc, "b", 2);
    var undone = (try hist.popUndo(cur)).?;
    undone.deinit();
    try std.testing.expect(hist.canRedo());
    try hist.pushUndo(try makeSnap(alloc, "c", 3));
    try std.testing.expect(!hist.canRedo());
    try std.testing.expectEqual(@as(usize, 0), hist.redoDepth());
    try std.testing.expectEqual(@as(usize, 0), hist.redo_bytes);
}

test "byte budget evicts oldest snapshots but keeps latest" {
    const alloc = std.testing.allocator;
    var hist = History.init(alloc);
    defer hist.deinit();
    hist.max_bytes = 512;

    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const text = try std.fmt.allocPrint(alloc, "snapshot number {d} with some padding text", .{i});
        defer alloc.free(text);
        try hist.pushUndo(try makeSnap(alloc, text, i + 1));
    }
    try std.testing.expect(hist.undo_bytes <= hist.max_bytes or hist.undoDepth() == 1);
    try std.testing.expect(hist.undoDepth() < 20);
    try std.testing.expect(hist.undoDepth() > 0);

    // Evicting all but one still leaves the newest snapshot undoable.
    hist.max_bytes = 1;
    try hist.pushUndo(try makeSnap(alloc, "tiny", 100));
    try std.testing.expectEqual(@as(usize, 1), hist.undoDepth());
    const cur = try makeSnap(alloc, "current", 101);
    var snap = (try hist.popUndo(cur)).?;
    defer snap.deinit();
    try std.testing.expectEqualStrings("tiny", snap.buffer.line(0));
    try std.testing.expectEqual(@as(usize, 100), snap.rev);
}
