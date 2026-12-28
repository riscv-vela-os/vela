//! Liveness analysis and linear-scan register allocation.
//!
//! Available physical registers (encoded as colors 0..23):
//!   0..4   t0..t4    (caller-saved)
//!   5..12  a0..a7    (caller-saved; arguments/return)
//!   13..23 s1..s11   (callee-saved)
//! t5 (x30) and t6 (x31) are reserved as assembler/codegen scratch registers.
//! s0 (x8) is the frame pointer; ra (x1) and sp (x2) are reserved by the ABI.
const std = @import("std");
const util = @import("util.zig");
const ir = @import("ir.zig");

const Allocator = util.Allocator;
const Error = util.Error;
const Reg = ir.Reg;

pub const num_colors: usize = 24;
pub const caller_mask: u32 = (1 << 13) - 1; // colors 0..12
pub const callee_mask: u32 = ((1 << 11) - 1) << 13; // colors 13..23
pub const all_mask: u32 = caller_mask | callee_mask;

pub const RegLoc = union(enum) {
    reg: u8, // color index 0..23
    spill: u32, // slot id in func.slots
};

pub const Result = struct {
    locs: []RegLoc,
    used_callee_mask: u32,
};

fn bitsetWords(n: usize) usize {
    return (n + 63) / 64;
}
fn bsTest(bs: []const u64, i: usize) bool {
    return (bs[i >> 6] & (@as(u64, 1) << @intCast(i & 63))) != 0;
}
fn bsSet(bs: []u64, i: usize) void {
    bs[i >> 6] |= (@as(u64, 1) << @intCast(i & 63));
}
fn bsOr(dst: []u64, src: []const u64) void {
    for (dst, src) |*d, s| d.* |= s;
}
fn bsAndNot(dst: []u64, src: []const u64) void {
    for (dst, src) |*d, s| d.* &= ~s;
}

const UseDef = struct {
    // Operates on block-local bitsets: a use is recorded only if the register
    // has not been defined earlier in the same block.
    defs: []u64,
    uses: []u64,
    words: usize,

    fn addUse(self: *UseDef, r: Reg) void {
        if (!bsTest(self.defs, r)) bsSet(self.uses, r);
    }
    fn addDef(self: *UseDef, r: Reg) void {
        bsSet(self.defs, r);
    }
    fn op(self: *UseDef, o: ir.Operand) void {
        switch (o) {
            .reg => |r| self.addUse(r),
            .imm => {},
        }
    }
    fn collectIns(self: *UseDef, ins: ir.Ins) void {
        switch (ins) {
            .imm => |x| self.addDef(x.dst),
            .copy => |x| {
                self.op(x.src);
                self.addDef(x.dst);
            },
            .bin => |x| {
                self.op(x.a);
                self.op(x.b);
                self.addDef(x.dst);
            },
            .cmp => |x| {
                self.op(x.a);
                self.op(x.b);
                self.addDef(x.dst);
            },
            .un => |x| {
                self.op(x.a);
                self.addDef(x.dst);
            },
            .cast => |x| {
                self.op(x.src);
                self.addDef(x.dst);
            },
            .load => |x| {
                self.op(x.addr);
                self.addDef(x.dst);
            },
            .store => |x| {
                self.op(x.addr);
                self.op(x.val);
            },
            .lea_slot => |x| self.addDef(x.dst),
            .lea_data => |x| self.addDef(x.dst),
            .call => |x| {
                for (x.args) |a| self.op(a);
                if (x.dst) |d| self.addDef(d);
            },
            .syscall => |x| {
                for (x.args) |a| self.op(a);
                if (x.dst) |d| self.addDef(d);
            },
            .param => |x| self.addDef(x.dst),
            .trap => {},
        }
    }
    fn collectTerm(self: *UseDef, term: ir.Term) void {
        switch (term) {
            .jmp => {},
            .br => |b| self.op(b.cond),
            .ret => |v| if (v) |o| self.op(o),
        }
    }
};

fn succCount(term: ir.Term) usize {
    return switch (term) {
        .jmp => 1,
        .br => 2,
        .ret => 0,
    };
}
fn succAt(term: ir.Term, i: usize) u32 {
    return switch (term) {
        .jmp => |t| t,
        .br => |b| if (i == 0) b.then_bb else b.else_bb,
        .ret => unreachable,
    };
}

fn forEachSetBit(bs: []const u64, ctx: anytype, comptime func: fn (@TypeOf(ctx), usize) void) void {
    for (bs, 0..) |w0, wi| {
        var w = w0;
        while (w != 0) {
            const b: usize = @intCast(@ctz(w));
            w &= w - 1;
            func(ctx, wi * 64 + b);
        }
    }
}

const IntervalUpdater = struct {
    start: []u32,
    end: []u32,
    used: []bool,
    pos: u32,
    fn apply(self: *IntervalUpdater, v: usize) void {
        if (v >= self.used.len) return;
        self.used[v] = true;
        if (self.pos < self.start[v]) self.start[v] = self.pos;
        if (self.pos > self.end[v]) self.end[v] = self.pos;
    }
};
fn updInterval(ctx: *IntervalUpdater, v: usize) void {
    ctx.apply(v);
}

const CrossMarker = struct {
    live: []u64,
    crosses: []bool,
    ignore: ?Reg,
    fn apply(self: *CrossMarker, v: usize) void {
        if (self.ignore) |ig| {
            if (v == ig) return;
        }
        if (v < self.crosses.len) self.crosses[v] = true;
    }
};
fn markCross(ctx: *CrossMarker, v: usize) void {
    ctx.apply(v);
}

const Active = struct {
    end: u32,
    color: u8,
};

// Small in-place heapsort for vreg IDs ordered by (start, id).
fn sortByStart(order: []u32, start: []const u32) void {
    const n = order.len;
    var i: usize = n / 2;
    while (i > 0) {
        i -= 1;
        siftDown(order, start, i, n);
    }
    var end = n;
    while (end > 1) {
        end -= 1;
        const tmp = order[0];
        order[0] = order[end];
        order[end] = tmp;
        siftDown(order, start, 0, end);
    }
}
fn siftDown(order: []u32, start: []const u32, root_in: usize, n: usize) void {
    var root = root_in;
    while (true) {
        const left = root * 2 + 1;
        if (left >= n) return;
        var largest = root;
        if (less(order, start, order[largest], order[left])) largest = left;
        if (left + 1 < n and less(order, start, order[largest], order[left + 1])) largest = left + 1;
        if (largest == root) return;
        const tmp = order[root];
        order[root] = order[largest];
        order[largest] = tmp;
        root = largest;
    }
}
fn less(order: []const u32, start: []const u32, a: u32, b: u32) bool {
    _ = order;
    if (start[a] != start[b]) return start[a] < start[b];
    return a < b;
}

pub fn allocate(alloc: Allocator, func: *ir.Func) Error!Result {
    const n: usize = func.nregs;
    const blocks = func.blocks.items;
    const nb = blocks.len;
    const locs = alloc.alloc(RegLoc, n) catch return error.OutOfMemory;
    for (locs) |*l| l.* = .{ .reg = 0 };
    var used_callee: u32 = 0;
    if (n == 0 or nb == 0) return .{ .locs = locs, .used_callee_mask = 0 };

    const words = bitsetWords(n);
    // Per-block use/def and live-in/out bitsets: nb * words u64 each.
    const total_words = nb * words;
    const use_all = alloc.alloc(u64, total_words) catch return error.OutOfMemory;
    const def_all = alloc.alloc(u64, total_words) catch return error.OutOfMemory;
    const in_all = alloc.alloc(u64, total_words) catch return error.OutOfMemory;
    const out_all = alloc.alloc(u64, total_words) catch return error.OutOfMemory;
    @memset(use_all, 0);
    @memset(def_all, 0);
    @memset(in_all, 0);
    @memset(out_all, 0);

    // Ensure every block has a terminator (defensive; generation guarantees it).
    for (blocks) |*b| {
        if (b.term == null) b.term = .{ .ret = null };
    }

    // 1. Block-local use/def sets.
    for (blocks, 0..) |*b, bi| {
        var ud = UseDef{
            .defs = def_all[bi * words .. (bi + 1) * words],
            .uses = use_all[bi * words .. (bi + 1) * words],
            .words = words,
        };
        for (b.ins.items) |ins| ud.collectIns(ins);
        ud.collectTerm(b.term.?);
    }

    // 2. Iterative dataflow for live-in/live-out.
    var changed = true;
    while (changed) {
        changed = false;
        var bi = nb;
        while (bi > 0) {
            bi -= 1;
            const b = &blocks[bi];
            const out_b = out_all[bi * words .. (bi + 1) * words];
            const in_b = in_all[bi * words .. (bi + 1) * words];
            const old_out = alloc.alloc(u64, words) catch return error.OutOfMemory;
            @memcpy(old_out, out_b);
            const old_in = alloc.alloc(u64, words) catch return error.OutOfMemory;
            @memcpy(old_in, in_b);
            @memset(out_b, 0);
            const term = b.term.?;
            const sc = succCount(term);
            var si: usize = 0;
            while (si < sc) : (si += 1) {
                const succ: usize = succAt(term, si);
                if (succ < nb) bsOr(out_b, in_all[succ * words .. (succ + 1) * words]);
            }
            @memcpy(in_b, use_all[bi * words .. (bi + 1) * words]);
            const tmp = alloc.alloc(u64, words) catch return error.OutOfMemory;
            @memcpy(tmp, out_b);
            bsAndNot(tmp, def_all[bi * words .. (bi + 1) * words]);
            bsOr(in_b, tmp);
            if (!std.mem.eql(u64, old_out, out_b) or !std.mem.eql(u64, old_in, in_b)) changed = true;
        }
    }

    // 3. Instruction positions.
    const block_start = alloc.alloc(u32, nb) catch return error.OutOfMemory;
    const block_term_pos = alloc.alloc(u32, nb) catch return error.OutOfMemory;
    var cur_pos: u32 = 0;
    for (blocks, 0..) |*b, bi| {
        block_start[bi] = cur_pos;
        const ni: u32 = @intCast(b.ins.items.len);
        if (cur_pos > 0x7fff_0000 - ni - 2) return error.CompileFailed;
        block_term_pos[bi] = cur_pos + ni;
        cur_pos = cur_pos + ni + 2;
    }

    const start = alloc.alloc(u32, n) catch return error.OutOfMemory;
    const end = alloc.alloc(u32, n) catch return error.OutOfMemory;
    const used = alloc.alloc(bool, n) catch return error.OutOfMemory;
    const crosses = alloc.alloc(bool, n) catch return error.OutOfMemory;
    @memset(start, std.math.maxInt(u32));
    @memset(end, 0);
    @memset(used, false);
    @memset(crosses, false);

    // Touch every def/use operand at its instruction position.
    for (blocks, 0..) |*b, bi| {
        var p = block_start[bi];
        for (b.ins.items) |ins| {
            touchIns(ins, p, start, end, used);
            p += 1;
        }
    }
    // Block boundary liveness extends intervals to cover live-in/live-out.
    for (blocks, 0..) |_, bi| {
        var up_in = IntervalUpdater{ .start = start, .end = end, .used = used, .pos = block_start[bi] };
        forEachSetBit(in_all[bi * words .. (bi + 1) * words], &up_in, updInterval);
        var up_out = IntervalUpdater{ .start = start, .end = end, .used = used, .pos = block_term_pos[bi] };
        forEachSetBit(out_all[bi * words .. (bi + 1) * words], &up_out, updInterval);
    }
    // Terminator uses.
    for (blocks, 0..) |*b, bi| {
        const p = block_term_pos[bi];
        switch (b.term.?) {
            .ret => |v| if (v) |o| touchOperand(o, p, start, end, used),
            .br => |br| touchOperand(br.cond, p, start, end, used),
            .jmp => {},
        }
    }

    // 4. Mark registers live across calls (must avoid caller-saved colors).
    const tmp_live = alloc.alloc(u64, words) catch return error.OutOfMemory;
    const d1 = alloc.alloc(u64, words) catch return error.OutOfMemory;
    const use_tmp = alloc.alloc(u64, words) catch return error.OutOfMemory;
    for (blocks, 0..) |*b, bi| {
        @memcpy(tmp_live, out_all[bi * words .. (bi + 1) * words]);
        // Terminator uses execute after the last instruction, so seed the
        // backward live set with them before walking instructions in reverse.
        switch (b.term.?) {
            .ret => |v| if (v) |o| touchOperandBits(o, tmp_live),
            .br => |br| touchOperandBits(br.cond, tmp_live),
            .jmp => {},
        }
        var ii = b.ins.items.len;
        while (ii > 0) {
            ii -= 1;
            const ins = b.ins.items[ii];
            switch (ins) {
                .call => |x| {
                    var cm = CrossMarker{ .live = tmp_live, .crosses = crosses, .ignore = x.dst };
                    forEachSetBit(tmp_live, &cm, markCross);
                },
                .syscall => |x| {
                    var cm = CrossMarker{ .live = tmp_live, .crosses = crosses, .ignore = x.dst };
                    forEachSetBit(tmp_live, &cm, markCross);
                },
                else => {},
            }
            // live = (live & ~defs) | uses
            @memset(d1, 0);
            touchDefsBits(ins, d1);
            bsAndNot(tmp_live, d1);
            @memset(use_tmp, 0);
            touchUsesBits(ins, use_tmp);
            bsOr(tmp_live, use_tmp);
        }
    }

    // 5. Linear scan.
    var order: std.ArrayList(u32) = .empty;
    for (0..n) |v| {
        if (used[v]) order.append(alloc, @intCast(v)) catch return error.OutOfMemory;
    }
    sortByStart(order.items, start);
    var active: std.ArrayList(Active) = .empty;
    // Stack-slot reuse for spilled intervals: a slot whose previous
    // occupant ended before this interval starts can be reused safely.
    var spill_slot_ids: std.ArrayList(u32) = .empty;
    var spill_ends: std.ArrayList(u32) = .empty;
    for (order.items) |v| {
        const vs = start[v];
        const ve = end[v];
        // Expire intervals that end before this one starts.
        var i: usize = 0;
        while (i < active.items.len) {
            if (active.items[i].end < vs) {
                _ = active.swapRemove(i);
            } else i += 1;
        }
        var used_mask: u32 = 0;
        for (active.items) |a| used_mask |= (@as(u32, 1) << @intCast(a.color));
        const allowed: u32 = if (crosses[v]) callee_mask else all_mask;
        const free = allowed & ~used_mask;
        if (free != 0) {
            const bit: u5 = @intCast(@ctz(free));
            const color: u8 = bit;
            locs[v] = .{ .reg = color };
            active.append(alloc, .{ .end = ve, .color = color }) catch return error.OutOfMemory;
            if ((callee_mask & (@as(u32, 1) << @intCast(color))) != 0) used_callee |= (@as(u32, 1) << @intCast(color));
        } else {
            var reuse: ?usize = null;
            for (spill_ends.items, 0..) |se, si| {
                if (se < vs) {
                    reuse = si;
                    break;
                }
            }
            if (reuse) |si| {
                spill_ends.items[si] = ve;
                locs[v] = .{ .spill = spill_slot_ids.items[si] };
            } else {
                const slot_id: u32 = @intCast(func.slots.items.len);
                func.slots.append(alloc, .{ .size = 8, .algn = 8 }) catch return error.OutOfMemory;
                spill_slot_ids.append(alloc, slot_id) catch return error.OutOfMemory;
                spill_ends.append(alloc, ve) catch return error.OutOfMemory;
                locs[v] = .{ .spill = slot_id };
            }
        }
    }
    return .{ .locs = locs, .used_callee_mask = used_callee };
}

fn touchOperand(o: ir.Operand, pos: u32, start: []u32, end: []u32, used: []bool) void {
    switch (o) {
        .reg => |r| {
            if (r < used.len) {
                used[r] = true;
                if (pos < start[r]) start[r] = pos;
                if (pos > end[r]) end[r] = pos;
            }
        },
        .imm => {},
    }
}
fn touchOperandBits(o: ir.Operand, bs: []u64) void {
    switch (o) {
        .reg => |r| if ((r >> 6) < bs.len) bsSet(bs, @intCast(r)),
        .imm => {},
    }
}
fn touchDefsBits(ins: ir.Ins, bs: []u64) void {
    switch (ins) {
        .imm => |x| bsSet(bs, x.dst),
        .copy => |x| bsSet(bs, x.dst),
        .bin => |x| bsSet(bs, x.dst),
        .cmp => |x| bsSet(bs, x.dst),
        .un => |x| bsSet(bs, x.dst),
        .cast => |x| bsSet(bs, x.dst),
        .load => |x| bsSet(bs, x.dst),
        .store => {},
        .lea_slot => |x| bsSet(bs, x.dst),
        .lea_data => |x| bsSet(bs, x.dst),
        .call => |x| if (x.dst) |d| bsSet(bs, d),
        .syscall => |x| if (x.dst) |d| bsSet(bs, d),
        .param => |x| bsSet(bs, x.dst),
        .trap => {},
    }
}
fn touchUsesBits(ins: ir.Ins, bs: []u64) void {
    switch (ins) {
        .imm => {},
        .copy => |x| touchOperandBits(x.src, bs),
        .bin => |x| {
            touchOperandBits(x.a, bs);
            touchOperandBits(x.b, bs);
        },
        .cmp => |x| {
            touchOperandBits(x.a, bs);
            touchOperandBits(x.b, bs);
        },
        .un => |x| touchOperandBits(x.a, bs),
        .cast => |x| touchOperandBits(x.src, bs),
        .load => |x| touchOperandBits(x.addr, bs),
        .store => |x| {
            touchOperandBits(x.addr, bs);
            touchOperandBits(x.val, bs);
        },
        .lea_slot => {},
        .lea_data => {},
        .call => |x| for (x.args) |a| touchOperandBits(a, bs),
        .syscall => |x| for (x.args) |a| touchOperandBits(a, bs),
        .param => {},
        .trap => {},
    }
}
fn touchIns(ins: ir.Ins, pos: u32, start: []u32, end: []u32, used: []bool) void {
    switch (ins) {
        .imm => |x| touchOperand(.{ .reg = x.dst }, pos, start, end, used),
        .copy => |x| {
            touchOperand(x.src, pos, start, end, used);
            touchOperand(.{ .reg = x.dst }, pos, start, end, used);
        },
        .bin => |x| {
            touchOperand(x.a, pos, start, end, used);
            touchOperand(x.b, pos, start, end, used);
            touchOperand(.{ .reg = x.dst }, pos, start, end, used);
        },
        .cmp => |x| {
            touchOperand(x.a, pos, start, end, used);
            touchOperand(x.b, pos, start, end, used);
            touchOperand(.{ .reg = x.dst }, pos, start, end, used);
        },
        .un => |x| {
            touchOperand(x.a, pos, start, end, used);
            touchOperand(.{ .reg = x.dst }, pos, start, end, used);
        },
        .cast => |x| {
            touchOperand(x.src, pos, start, end, used);
            touchOperand(.{ .reg = x.dst }, pos, start, end, used);
        },
        .load => |x| {
            touchOperand(x.addr, pos, start, end, used);
            touchOperand(.{ .reg = x.dst }, pos, start, end, used);
        },
        .store => |x| {
            touchOperand(x.addr, pos, start, end, used);
            touchOperand(x.val, pos, start, end, used);
        },
        .lea_slot => |x| touchOperand(.{ .reg = x.dst }, pos, start, end, used),
        .lea_data => |x| touchOperand(.{ .reg = x.dst }, pos, start, end, used),
        .call => |x| {
            for (x.args) |a| touchOperand(a, pos, start, end, used);
            if (x.dst) |d| touchOperand(.{ .reg = d }, pos, start, end, used);
        },
        .syscall => |x| {
            for (x.args) |a| touchOperand(a, pos, start, end, used);
            if (x.dst) |d| touchOperand(.{ .reg = d }, pos, start, end, used);
        },
        .param => |x| touchOperand(.{ .reg = x.dst }, pos, start, end, used),
        .trap => {},
    }
}
