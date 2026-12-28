//! RV64IM code generation from allocated TAC IR, plus data layout and ELF output.
const std = @import("std");
const util = @import("util.zig");
const diag_mod = @import("diag.zig");
const ir = @import("ir.zig");
const types_mod = @import("types.zig");
const regalloc = @import("regalloc.zig");
const rv = @import("riscv.zig");
const C = @import("compiler.zig");

const Allocator = util.Allocator;
const Error = util.Error;
const Diag = diag_mod.Diag;
const Reg = ir.Reg;
const Operand = ir.Operand;
const TyInfo = ir.TyInfo;

const max_frame_size: u64 = 8192;
const max_total_image: u64 = 64 * 1024 * 1024;

// Color -> physical register mapping.
const color_regs = [regalloc.num_colors]u8{
    rv.t0, rv.t1, rv.t2, rv.t3, rv.t4,
    rv.a0, 11, 12, 13, 14, 15, 16, 17, // a0..a7
    rv.s1, 18, 19, 20, 21, 22, 23, 24, 25, 26, rv.s11, // s1..s11
};

const CallFixup = struct { offset: u64, func: u32 };
const DataFixup = struct { offset: u64, rd: u8, data: u32, addend: i64 };
const LocalFixup = struct { offset: u64, target: u32, epilogue: bool };
const MoveReg = struct { src: u8, dst: u8 };

pub const EmitOutput = struct {
    text: []u8,
    func_offsets: []u64,
    data: []ir.DataObj,
    entry: u64,
    rodata_base: u64,
    data_base: u64,
    rodata_size: u64,
    data_filesz: u64,
    data_memsz: u64,
};

pub const Codegen = struct {
    alloc: Allocator,
    diag: *Diag,
    code: rv.Code,
    calls: std.ArrayList(CallFixup) = .empty,
    data_fixups: std.ArrayList(DataFixup) = .empty,
    // per-function state
    locs: []regalloc.RegLoc = &.{},
    slot_offsets: []u64 = &.{},
    block_offsets: []u64 = &.{},
    local_fixups: std.ArrayList(LocalFixup) = .empty,
    func_frame: u64 = 0,
    save_slot: [regalloc.num_colors]u32 = std.mem.zeroes([regalloc.num_colors]u32),

    fn fail(self: *Codegen, msg: []const u8) Error {
        self.diag.errorNoPos(msg);
        return error.CompileFailed;
    }
    fn failAt(self: *Codegen, line: u32, col: u32, msg: []const u8) Error {
        self.diag.errorAt(line, col, msg);
        return error.CompileFailed;
    }

    fn emit(self: *Codegen, ins: u32) Error!u64 {
        return self.code.emit32(ins) catch return error.OutOfMemory;
    }
    fn pos(self: *Codegen) u64 {
        return self.code.pos();
    }

    // ---- Immediates and basic sequences -----------------------------------

    fn loadImm(self: *Codegen, rd: u8, v: i64) Error!void {
        if (v >= -2048 and v <= 2047) {
            _ = try self.emit(rv.encI(@intCast(v), rv.zero, 0, rd, rv.op_opimm));
            return;
        }
        if (v >= -2147483648 and v <= 2147483647) {
            const w: u32 = @truncate(@as(u64, @bitCast(v)));
            const lo: u32 = w & 0xfff;
            var hi: u32 = w >> 12;
            var lo_s: i32 = @intCast(lo);
            if (lo >= 0x800) {
                hi = (hi + 1) & 0xfffff;
                lo_s = lo_s - 4096;
            }
            _ = try self.emit(rv.encU(hi, rd, rv.op_lui));
            if (lo_s != 0) _ = try self.emit(rv.encI(lo_s, rd, 0, rd, rv.op_opimm32));
            return;
        }
        // General 64-bit value: build in base 2^11 from the top chunk down.
        // Each chunk is in [0, 2047] and fits addi's signed 12-bit immediate.
        const u: u64 = @bitCast(v);
        var chunks: [6]u32 = undefined;
        var i: usize = 0;
        while (i < 6) : (i += 1) {
            chunks[i] = @intCast((u >> @intCast(i * 11)) & 0x7ff);
        }
        _ = try self.emit(rv.encI(@intCast(chunks[5]), rv.zero, 0, rd, rv.op_opimm));
        i = 5;
        while (i > 0) {
            i -= 1;
            _ = try self.emit(rv.encI(11, rd, 1, rd, rv.op_opimm)); // slli rd, rd, 11
            if (chunks[i] != 0) _ = try self.emit(rv.encI(@intCast(chunks[i]), rd, 0, rd, rv.op_opimm));
        }
    }

    fn emitMv(self: *Codegen, rd: u8, rs: u8) Error!void {
        if (rd != rs) _ = try self.emit(rv.encI(0, rs, 0, rd, rv.op_opimm));
    }

    fn normalizeReg(self: *Codegen, rd: u8, ty: TyInfo) Error!void {
        if (ty.bits >= 64) return;
        const sh: i32 = 64 - @as(i32, ty.bits);
        const top: i32 = if (ty.signed) 0x400 else 0;
        _ = try self.emit(rv.encI(sh, rd, 1, rd, rv.op_opimm)); // slli
        _ = try self.emit(rv.encI(sh | top, rd, 5, rd, rv.op_opimm)); // srli/srai
    }

    fn emitLoad(self: *Codegen, rd: u8, base: u8, off: i32, ty: TyInfo) Error!void {
        var f3: u32 = rv.funct3_ld;
        switch (ty.bits) {
            8 => f3 = if (ty.signed) rv.funct3_lb else rv.funct3_lbu,
            16 => f3 = if (ty.signed) rv.funct3_lh else rv.funct3_lhu,
            32 => f3 = if (ty.signed) rv.funct3_lw else rv.funct3_lwu,
            else => f3 = rv.funct3_ld,
        }
        _ = try self.emit(rv.encI(off, base, f3, rd, rv.op_load));
    }
    fn emitStore(self: *Codegen, rs2: u8, base: u8, off: i32, bits: u8) Error!void {
        const f3: u32 = switch (bits) {
            8 => rv.funct3_sb,
            16 => rv.funct3_sh,
            32 => rv.funct3_sw,
            else => rv.funct3_sd,
        };
        _ = try self.emit(rv.encS(off, rs2, base, f3, rv.op_store));
    }

    // ---- Frame/slot/spill helpers -----------------------------------------

    fn loadSpill(self: *Codegen, rd: u8, slot: u32) Error!void {
        const off = self.slot_offsets[slot];
        if (off <= 2048) {
            _ = try self.emit(rv.encI(-@as(i32, @intCast(off)), rv.s0, rv.funct3_ld, rd, rv.op_load));
        } else {
            // Build the address in rd itself so the other scratch register is
            // never clobbered while it holds a live operand.
            try self.loadImm(rd, -@as(i64, @intCast(off)));
            _ = try self.emit(rv.encR(0, rd, rv.s0, 0, rd, rv.op_op)); // add rd, s0, rd
            _ = try self.emit(rv.encI(0, rd, rv.funct3_ld, rd, rv.op_load));
        }
    }
    fn storeSpill(self: *Codegen, rs: u8, slot: u32) Error!void {
        const off = self.slot_offsets[slot];
        if (off <= 2048) {
            _ = try self.emit(rv.encS(-@as(i32, @intCast(off)), rs, rv.s0, rv.funct3_sd, rv.op_store));
        } else {
            const tmp: u8 = if (rs == rv.t5) rv.t6 else rv.t5;
            try self.loadImm(tmp, -@as(i64, @intCast(off)));
            _ = try self.emit(rv.encR(0, tmp, rv.s0, 0, tmp, rv.op_op));
            _ = try self.emit(rv.encS(0, rs, tmp, rv.funct3_sd, rv.op_store));
        }
    }
    fn storeAtFp(self: *Codegen, rs: u8, offset: u64) Error!void {
        if (offset <= 2048) {
            _ = try self.emit(rv.encS(-@as(i32, @intCast(offset)), rs, rv.s0, rv.funct3_sd, rv.op_store));
        } else {
            try self.loadImm(rv.t5, -@as(i64, @intCast(offset)));
            _ = try self.emit(rv.encR(0, rv.t5, rv.s0, 0, rv.t5, rv.op_op));
            _ = try self.emit(rv.encS(0, rs, rv.t5, rv.funct3_sd, rv.op_store));
        }
    }
    fn loadAtFp(self: *Codegen, rd: u8, offset: u64) Error!void {
        if (offset <= 2048) {
            _ = try self.emit(rv.encI(-@as(i32, @intCast(offset)), rv.s0, rv.funct3_ld, rd, rv.op_load));
        } else {
            try self.loadImm(rv.t5, -@as(i64, @intCast(offset)));
            _ = try self.emit(rv.encR(0, rv.t5, rv.s0, 0, rv.t5, rv.op_op));
            _ = try self.emit(rv.encI(0, rv.t5, rv.funct3_ld, rd, rv.op_load));
        }
    }
    fn storeAtSpOffset(self: *Codegen, rs: u8, offset: u64) Error!void {
        if (offset <= 2048) {
            _ = try self.emit(rv.encS(@intCast(offset), rs, rv.sp, rv.funct3_sd, rv.op_store));
        } else {
            try self.loadImm(rv.t5, @intCast(offset));
            _ = try self.emit(rv.encR(0, rv.t5, rv.sp, 0, rv.t5, rv.op_op));
            _ = try self.emit(rv.encS(0, rs, rv.t5, rv.funct3_sd, rv.op_store));
        }
    }
    fn loadAtSpOffset(self: *Codegen, rd: u8, offset: u64) Error!void {
        if (offset <= 2048) {
            _ = try self.emit(rv.encI(@intCast(offset), rv.sp, rv.funct3_ld, rd, rv.op_load));
        } else {
            try self.loadImm(rv.t5, @intCast(offset));
            _ = try self.emit(rv.encR(0, rv.t5, rv.sp, 0, rv.t5, rv.op_op));
            _ = try self.emit(rv.encI(0, rv.t5, rv.funct3_ld, rd, rv.op_load));
        }
    }

    // ---- Operand access ----------------------------------------------------

    fn opInReg(self: *Codegen, op: Operand, scratch: u8) Error!u8 {
        switch (op) {
            .imm => |v| {
                try self.loadImm(scratch, v);
                return scratch;
            },
            .reg => |r| switch (self.locs[r]) {
                .reg => |c| return color_regs[c],
                .spill => |slot| {
                    try self.loadSpill(scratch, slot);
                    return scratch;
                },
            },
        }
    }
    fn dstReg(self: *Codegen, v: Reg) ?u8 {
        return switch (self.locs[v]) {
            .reg => |c| color_regs[c],
            .spill => null,
        };
    }
    fn storeDst(self: *Codegen, v: Reg, tmp_reg: u8) Error!void {
        switch (self.locs[v]) {
            .reg => {},
            .spill => |slot| try self.storeSpill(tmp_reg, slot),
        }
    }
    fn dstResultReg(self: *Codegen, v: Reg, budget_scratch: u8) u8 {
        return if (self.dstReg(v)) |r| r else budget_scratch;
    }

    // Parallel register-to-register moves (cycle safe, uses t5 as temp).
    fn parallelMoveRegs(self: *Codegen, moves_in: []const MoveReg) Error!void {
        var moves: [16]MoveReg = undefined;
        var n: usize = 0;
        for (moves_in) |m| {
            if (m.src != m.dst) {
                moves[n] = m;
                n += 1;
            }
        }
        while (n > 0) {
            var progressed = false;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const d = moves[i].dst;
                var used_as_src = false;
                var j: usize = 0;
                while (j < n) : (j += 1) {
                    if (j != i and moves[j].src == d) {
                        used_as_src = true;
                        break;
                    }
                }
                if (!used_as_src) {
                    try self.emitMv(d, moves[i].src);
                    var k = i;
                    while (k + 1 < n) : (k += 1) moves[k] = moves[k + 1];
                    n -= 1;
                    progressed = true;
                    break;
                }
            }
            if (!progressed) {
                // Cycle: save one source into t5 and rewrite pending moves.
                const saved = moves[0].src;
                try self.emitMv(rv.t5, saved);
                var k: usize = 0;
                while (k < n) : (k += 1) {
                    if (moves[k].src == saved) moves[k].src = rv.t5;
                }
            }
        }
    }

    fn emitCallArgs(self: *Codegen, args: []const Operand, dst_regs: []const u8) Error!void {
        // 1. Register-source parallel moves.
        var reg_moves: [16]MoveReg = undefined;
        var nr: usize = 0;
        for (args, 0..) |a, i| {
            if (a == .reg) {
                switch (self.locs[a.reg]) {
                    .reg => |c| {
                        reg_moves[nr] = .{ .src = color_regs[c], .dst = dst_regs[i] };
                        nr += 1;
                    },
                    .spill => {},
                }
            }
        }
        try self.parallelMoveRegs(reg_moves[0..nr]);
        // 2. Immediate and spill sources are written after register moves.
        for (args, 0..) |a, i| {
            switch (a) {
                .imm => |v| try self.loadImm(dst_regs[i], v),
                .reg => |r| switch (self.locs[r]) {
                    .reg => {},
                    .spill => |slot| try self.loadSpill(dst_regs[i], slot),
                },
            }
        }
    }

    // ---- ALU operations ----------------------------------------------------

    fn emitBinOp(self: *Codegen, dst: u8, kind: ir.BinKind, ra: u8, rb: u8, ty: TyInfo) Error!void {
        switch (kind) {
            .add => _ = try self.emit(rv.encR(0, rb, ra, 0, dst, rv.op_op)),
            .sub => _ = try self.emit(rv.encR(0x20, rb, ra, 0, dst, rv.op_op)),
            .mul => _ = try self.emit(rv.encR(1, rb, ra, 0, dst, rv.op_op)),
            .div => _ = try self.emit(rv.encR(1, rb, ra, if (ty.signed) 4 else 5, dst, rv.op_op)),
            .mod => _ = try self.emit(rv.encR(1, rb, ra, if (ty.signed) 6 else 7, dst, rv.op_op)),
            .shl => _ = try self.emit(rv.encR(0, rb, ra, 1, dst, rv.op_op)),
            .shr => _ = try self.emit(rv.encR(if (ty.signed) 0x20 else 0, rb, ra, 5, dst, rv.op_op)),
            .band => _ = try self.emit(rv.encR(0, rb, ra, 7, dst, rv.op_op)),
            .bor => _ = try self.emit(rv.encR(0, rb, ra, 6, dst, rv.op_op)),
            .bxor => _ = try self.emit(rv.encR(0, rb, ra, 4, dst, rv.op_op)),
        }
    }

    fn emitIns(self: *Codegen, ins: ir.Ins) Error!void {
        switch (ins) {
            .imm => |x| {
                if (self.dstReg(x.dst)) |d| {
                    try self.loadImm(d, x.val);
                } else {
                    try self.loadImm(rv.t5, x.val);
                    try self.storeDst(x.dst, rv.t5);
                }
            },
            .copy => |x| {
                switch (self.locs[x.dst]) {
                    .reg => |c| {
                        const d = color_regs[c];
                        switch (x.src) {
                            .imm => |v| try self.loadImm(d, v),
                            .reg => |r| switch (self.locs[r]) {
                                .reg => |sc| {
                                    if (color_regs[sc] != d) try self.emitMv(d, color_regs[sc]);
                                },
                                .spill => |slot| try self.loadSpill(d, slot),
                            },
                        }
                    },
                    .spill => |dslot| {
                        switch (x.src) {
                            .reg => |r| switch (self.locs[r]) {
                                .spill => |sslot| {
                                    if (sslot != dslot) {
                                        try self.loadSpill(rv.t5, sslot);
                                        try self.storeSpill(rv.t5, dslot);
                                    }
                                },
                                .reg => |sc| try self.storeSpill(color_regs[sc], dslot),
                            },
                            .imm => |v| {
                                try self.loadImm(rv.t5, v);
                                try self.storeSpill(rv.t5, dslot);
                            },
                        }
                    },
                }
            },
            .bin => |x| {
                const kind = x.kind;
                var a = x.a;
                var b = x.b;
                // Commutative immediate on the left -> move to the right.
                if (a == .imm and b != .imm) {
                    switch (kind) {
                        .add, .mul, .band, .bor, .bxor => {
                            const t = a;
                            a = b;
                            b = t;
                        },
                        else => {},
                    }
                }
                const dscratch = self.dstReg(x.dst) == null;
                // Try immediate forms when b is an immediate.
                if (b == .imm) {
                    const imm: i64 = b.imm;
                    switch (kind) {
                        .add => if (imm >= -2048 and imm <= 2047) {
                            const ra = try self.opInReg(a, rv.t5);
                            const d = if (dscratch) rv.t5 else self.dstReg(x.dst).?;
                            if (dscratch and ra == rv.t5) {
                                // overwrite t5; OK since source read before write
                            }
                            _ = try self.emit(rv.encI(@intCast(imm), ra, 0, d, rv.op_opimm));
                            try self.normalizeReg(d, x.ty);
                            if (dscratch) try self.storeDst(x.dst, d);
                            return;
                        },
                        .sub => if (-imm >= -2048 and -imm <= 2047) {
                            const ra = try self.opInReg(a, rv.t5);
                            const d = if (dscratch) rv.t5 else self.dstReg(x.dst).?;
                            _ = try self.emit(rv.encI(@intCast(-imm), ra, 0, d, rv.op_opimm));
                            try self.normalizeReg(d, x.ty);
                            if (dscratch) try self.storeDst(x.dst, d);
                            return;
                        },
                        .band, .bor, .bxor => if (imm >= -2048 and imm <= 2047) {
                            const ra = try self.opInReg(a, rv.t5);
                            const d = if (dscratch) rv.t5 else self.dstReg(x.dst).?;
                            const f3: u32 = switch (kind) {
                                .band => 7,
                                .bor => 6,
                                else => 4,
                            };
                            _ = try self.emit(rv.encI(@intCast(imm), ra, f3, d, rv.op_opimm));
                            try self.normalizeReg(d, x.ty);
                            if (dscratch) try self.storeDst(x.dst, d);
                            return;
                        },
                        .shl, .shr => if (imm >= 0 and imm < 64) {
                            const ra = try self.opInReg(a, rv.t5);
                            const d = if (dscratch) rv.t5 else self.dstReg(x.dst).?;
                            const f3: u32 = if (kind == .shl) 1 else 5;
                            const top: u32 = if (kind == .shr and x.ty.signed) 0x400 else 0;
                            const sh: u32 = @intCast(imm);
                            _ = try self.emit(rv.encI(@intCast(top | sh), ra, f3, d, rv.op_opimm));
                            try self.normalizeReg(d, x.ty);
                            if (dscratch) try self.storeDst(x.dst, d);
                            return;
                        },
                        else => {},
                    }
                }
                var ra: u8 = undefined;
                var rb: u8 = undefined;
                var d: u8 = undefined;
                var tmp_to_store: u8 = 0;
                if (self.dstReg(x.dst)) |dr| {
                    d = dr;
                    ra = try self.opInReg(a, rv.t5);
                    rb = try self.opInReg(b, rv.t6);
                } else {
                    // Destination spilled: choose result scratch based on which
                    // operand scratches are occupied.
                    const a_is_alloc = switch (a) {
                        .reg => |r| self.locs[r] == .reg,
                        .imm => false,
                    };
                    const b_is_alloc = switch (b) {
                        .reg => |r| self.locs[r] == .reg,
                        .imm => false,
                    };
                    if (a_is_alloc and b_is_alloc) {
                        rb = try self.opInReg(b, rv.t6);
                        ra = try self.opInReg(a, rv.t5);
                        d = rv.t5;
                    } else if (a_is_alloc) {
                        ra = try self.opInReg(a, rv.t5);
                        rb = try self.opInReg(b, rv.t6);
                        d = rv.t6;
                    } else {
                        rb = try self.opInReg(b, rv.t6);
                        ra = try self.opInReg(a, rv.t5);
                        d = rv.t5;
                    }
                    tmp_to_store = d;
                }
                try self.emitBinOp(d, kind, ra, rb, x.ty);
                try self.normalizeReg(d, x.ty);
                if (tmp_to_store != 0) try self.storeDst(x.dst, tmp_to_store);
            },
            .cmp => |x| {
                const dscratch = self.dstReg(x.dst) == null;
                var ra: u8 = undefined;
                var rb: u8 = undefined;
                var d: u8 = undefined;
                var tmp_store: u8 = 0;
                if (!dscratch) {
                    d = self.dstReg(x.dst).?;
                    ra = try self.opInReg(x.a, rv.t5);
                    rb = try self.opInReg(x.b, rv.t6);
                } else {
                    const a_alloc = switch (x.a) {
                        .reg => |r| self.locs[r] == .reg,
                        .imm => false,
                    };
                    const b_alloc = switch (x.b) {
                        .reg => |r| self.locs[r] == .reg,
                        .imm => false,
                    };
                    if (a_alloc and b_alloc) {
                        rb = try self.opInReg(x.b, rv.t6);
                        ra = try self.opInReg(x.a, rv.t5);
                        d = rv.t5;
                    } else if (a_alloc) {
                        ra = try self.opInReg(x.a, rv.t5);
                        rb = try self.opInReg(x.b, rv.t6);
                        d = rv.t6;
                    } else {
                        rb = try self.opInReg(x.b, rv.t6);
                        ra = try self.opInReg(x.a, rv.t5);
                        d = rv.t5;
                    }
                    tmp_store = d;
                }
                switch (x.kind) {
                    .eq => {
                        _ = try self.emit(rv.encR(0, rb, ra, 4, d, rv.op_op)); // xor
                        _ = try self.emit(rv.encI(1, d, 3, d, rv.op_opimm)); // sltiu d, d, 1
                    },
                    .ne => {
                        _ = try self.emit(rv.encR(0, rb, ra, 4, d, rv.op_op)); // xor
                        _ = try self.emit(rv.encR(0, d, rv.zero, 3, d, rv.op_op)); // sltu d, zero, d
                    },
                    .lt => {
                        const f3: u32 = if (x.ty.signed) 2 else 3;
                        _ = try self.emit(rv.encR(0, rb, ra, f3, d, rv.op_op));
                    },
                    .gt => {
                        const f3: u32 = if (x.ty.signed) 2 else 3;
                        _ = try self.emit(rv.encR(0, ra, rb, f3, d, rv.op_op));
                    },
                    .le => {
                        const f3: u32 = if (x.ty.signed) 2 else 3;
                        _ = try self.emit(rv.encR(0, ra, rb, f3, d, rv.op_op));
                        _ = try self.emit(rv.encI(1, d, 4, d, rv.op_opimm)); // xori d,d,1
                    },
                    .ge => {
                        const f3: u32 = if (x.ty.signed) 2 else 3;
                        _ = try self.emit(rv.encR(0, rb, ra, f3, d, rv.op_op));
                        _ = try self.emit(rv.encI(1, d, 4, d, rv.op_opimm)); // xori d,d,1
                    },
                }
                if (tmp_store != 0) try self.storeDst(x.dst, tmp_store);
            },
            .un => |x| {
                const dscratch = self.dstReg(x.dst) == null;
                const d = if (dscratch) rv.t5 else self.dstReg(x.dst).?;
                const ra = try self.opInReg(x.a, if (d == rv.t5) rv.t6 else rv.t5);
                switch (x.kind) {
                    .neg => _ = try self.emit(rv.encR(0x20, ra, rv.zero, 0, d, rv.op_op)),
                    .bitnot => _ = try self.emit(rv.encI(-1, ra, 4, d, rv.op_opimm)),
                }
                try self.normalizeReg(d, x.ty);
                if (dscratch) try self.storeDst(x.dst, d);
            },
            .cast => |x| {
                const dscratch = self.dstReg(x.dst) == null;
                const d = if (dscratch) rv.t5 else self.dstReg(x.dst).?;
                const ra = try self.opInReg(x.src, if (d == rv.t5) rv.t6 else rv.t5);
                if (ra != d) try self.emitMv(d, ra);
                try self.normalizeReg(d, x.to);
                if (dscratch) try self.storeDst(x.dst, d);
            },
            .load => |x| {
                const dscratch = self.dstReg(x.dst) == null;
                const d = if (dscratch) rv.t5 else self.dstReg(x.dst).?;
                const addr = try self.opInReg(x.addr, if (d == rv.t5) rv.t6 else rv.t5);
                try self.emitLoad(d, addr, 0, x.ty);
                if (dscratch) try self.storeDst(x.dst, d);
            },
            .store => |x| {
                // Need address in t5 and value in t6 (or allocated regs).
                const addr_r = try self.opInReg(x.addr, rv.t5);
                const val_r = try self.opInReg(x.val, rv.t6);
                // If addr_r is t6 (unlikely: addr uses t5) value uses t6; both distinct?
                // opInReg(x.addr, t5) never returns t6, and value uses t6 -> distinct.
                try self.emitStore(val_r, addr_r, 0, x.ty.bits);
            },
            .lea_slot => |x| {
                const dscratch = self.dstReg(x.dst) == null;
                const d = if (dscratch) rv.t5 else self.dstReg(x.dst).?;
                const base_off = self.slot_offsets[x.slot];
                const delta: i64 = -@as(i64, @intCast(base_off)) + x.offset;
                if (delta >= -2048 and delta <= 2047) {
                    _ = try self.emit(rv.encI(@intCast(delta), rv.s0, 0, d, rv.op_opimm));
                } else {
                    try self.loadImm(d, delta);
                    _ = try self.emit(rv.encR(0, d, rv.s0, 0, d, rv.op_op));
                }
                if (dscratch) try self.storeDst(x.dst, d);
            },
            .lea_data => |x| {
                const dscratch = self.dstReg(x.dst) == null;
                const d = if (dscratch) rv.t5 else self.dstReg(x.dst).?;
                const off = try self.emit(rv.encU(0, d, rv.op_lui));
                _ = try self.emit(rv.encI(0, d, 0, d, rv.op_opimm));
                self.data_fixups.append(self.alloc, .{ .offset = off, .rd = d, .data = x.data, .addend = x.offset }) catch return error.OutOfMemory;
                if (dscratch) try self.storeDst(x.dst, d);
            },
            .call => |x| {
                var dst_regs: [8]u8 = undefined;
                for (0..x.args.len) |i| dst_regs[i] = rv.a0 + @as(u8, @intCast(i));
                try self.emitCallArgs(x.args, dst_regs[0..x.args.len]);
                const off = try self.emit(rv.encJ(0, rv.ra, rv.op_jal));
                self.calls.append(self.alloc, .{ .offset = off, .func = x.func }) catch return error.OutOfMemory;
                if (x.dst) |dst| {
                    switch (self.locs[dst]) {
                        .reg => |c| try self.emitMv(color_regs[c], rv.a0),
                        .spill => |slot| try self.storeSpill(rv.a0, slot),
                    }
                }
            },
            .syscall => |x| {
                const dst_regs = [7]u8{ rv.a7, rv.a0, 11, 12, 13, 14, 15 };
                try self.emitCallArgs(x.args[0..7], &dst_regs);
                _ = try self.emit(rv.ecall_insn);
                if (x.dst) |dst| {
                    switch (self.locs[dst]) {
                        .reg => |c| try self.emitMv(color_regs[c], rv.a0),
                        .spill => |slot| try self.storeSpill(rv.a0, slot),
                    }
                }
            },
            .param => {}, // emitted in prologue
            .trap => |code| {
                _ = try self.emit(rv.encI(@intCast(code), rv.zero, 0, rv.a0, rv.op_opimm));
                _ = try self.emit(rv.encI(2, rv.zero, 0, rv.a7, rv.op_opimm));
                _ = try self.emit(rv.ecall_insn);
            },
        }
    }

    fn emitTerm(self: *Codegen, func: *ir.Func, term: ir.Term) Error!void {
        switch (term) {
            .jmp => |target| {
                const off = try self.emit(rv.encJ(0, rv.zero, rv.op_jal));
                self.local_fixups.append(self.alloc, .{ .offset = off, .target = target, .epilogue = false }) catch return error.OutOfMemory;
            },
            .br => |br| {
                if (br.cond == .imm) {
                    const target = if (br.cond.imm != 0) br.then_bb else br.else_bb;
                    const off = try self.emit(rv.encJ(0, rv.zero, rv.op_jal));
                    self.local_fixups.append(self.alloc, .{ .offset = off, .target = target, .epilogue = false }) catch return error.OutOfMemory;
                    return;
                }
                const cond_reg = try self.opInReg(br.cond, rv.t5);
                // bne cond, x0, +8 ; jal else ; jal then
                _ = try self.emit(rv.encB(8, rv.zero, cond_reg, rv.funct3_bne, rv.op_branch));
                const off_else = try self.emit(rv.encJ(0, rv.zero, rv.op_jal));
                self.local_fixups.append(self.alloc, .{ .offset = off_else, .target = br.else_bb, .epilogue = false }) catch return error.OutOfMemory;
                const off_then = try self.emit(rv.encJ(0, rv.zero, rv.op_jal));
                self.local_fixups.append(self.alloc, .{ .offset = off_then, .target = br.then_bb, .epilogue = false }) catch return error.OutOfMemory;
            },
            .ret => |val| {
                if (func.ret) |_| {
                    if (val) |v| {
                        switch (v) {
                            .imm => |imm| try self.loadImm(rv.a0, imm),
                            .reg => |r| switch (self.locs[r]) {
                                .reg => |c| try self.emitMv(rv.a0, color_regs[c]),
                                .spill => |slot| try self.loadSpill(rv.a0, slot),
                            },
                        }
                    } else {
                        _ = try self.emit(rv.encI(0, rv.zero, 0, rv.a0, rv.op_opimm));
                    }
                }
                const off = try self.emit(rv.encJ(0, rv.zero, rv.op_jal));
                self.local_fixups.append(self.alloc, .{ .offset = off, .target = 0, .epilogue = true }) catch return error.OutOfMemory;
            },
        }
    }

    fn emitFunction(self: *Codegen, func: *ir.Func) Error!u64 {
        if (func.blocks.items.len == 0) return 0;
        const func_start = self.pos();
        const ra_res = regalloc.allocate(self.alloc, func) catch |e| switch (e) {
            error.CompileFailed => return error.CompileFailed,
            else => return error.OutOfMemory,
        };
        self.locs = ra_res.locs;

        // Allocate save slots for used callee-saved colors.
        self.save_slot = std.mem.zeroes([regalloc.num_colors]u32);
        for (0..regalloc.num_colors) |c| {
            if ((ra_res.used_callee_mask & (@as(u32, 1) << @intCast(c))) != 0) {
                const sid: u32 = @intCast(func.slots.items.len);
                func.slots.append(self.alloc, .{ .size = 8, .algn = 8 }) catch return error.OutOfMemory;
                self.save_slot[c] = sid;
            }
        }
        // Frame layout: fp = old sp; saved ra at fp-8, saved s0 at fp-16.
        self.slot_offsets = self.alloc.alloc(u64, func.slots.items.len) catch return error.OutOfMemory;
        var bottom: u64 = 16;
        for (func.slots.items, 0..) |slot, i| {
            const algn = @max(slot.algn, 1);
            const off = util.alignUp(bottom, algn) + slot.size;
            self.slot_offsets[i] = off;
            bottom = off;
        }
        const frame_size = util.alignUp(bottom, 16);
        self.func_frame = frame_size;
        if (frame_size > max_frame_size) {
            var mbuf: [192]u8 = undefined;
            const msg = std.fmt.bufPrint(&mbuf, "function '{s}' needs a {d}-byte stack frame (limit {d}; use alloc() for large buffers)", .{ func.name, frame_size, max_frame_size }) catch "stack frame is too large (use alloc() for large buffers)";
            return self.fail(msg);
        }

        self.block_offsets = self.alloc.alloc(u64, func.blocks.items.len) catch return error.OutOfMemory;
        @memset(self.block_offsets, std.math.maxInt(u64));
        self.local_fixups.clearRetainingCapacity();

        // ---- Prologue ----
        if (frame_size <= 2048) {
            _ = try self.emit(rv.encI(-@as(i32, @intCast(frame_size)), rv.sp, 0, rv.sp, rv.op_opimm));
        } else {
            try self.loadImm(rv.t5, -@as(i64, @intCast(frame_size)));
            _ = try self.emit(rv.encR(0, rv.t5, rv.sp, 0, rv.sp, rv.op_op));
        }
        try self.storeAtSpOffset(rv.ra, frame_size - 8);
        try self.storeAtSpOffset(rv.s0, frame_size - 16);
        if (frame_size <= 2047) {
            _ = try self.emit(rv.encI(@intCast(frame_size), rv.sp, 0, rv.s0, rv.op_opimm));
        } else {
            try self.loadImm(rv.t5, @intCast(frame_size));
            _ = try self.emit(rv.encR(0, rv.t5, rv.sp, 0, rv.s0, rv.op_op));
        }
        for (0..regalloc.num_colors) |c| {
            if ((ra_res.used_callee_mask & (@as(u32, 1) << @intCast(c))) != 0) {
                try self.storeAtFp(color_regs[c], self.slot_offsets[self.save_slot[c]]);
            }
        }
        // Parameter moves from a0.. to allocated locations.
        const entry = &func.blocks.items[0];
        var mem_moves: [8]struct { src: u8, slot: u32 } = undefined;
        var nmem: usize = 0;
        var reg_moves: [8]MoveReg = undefined;
        var nreg: usize = 0;
        for (entry.ins.items) |ins| {
            switch (ins) {
                .param => |p| {
                    if (p.index >= 8) return self.fail("internal: parameter index out of range");
                    const src: u8 = rv.a0 + p.index;
                    switch (self.locs[p.dst]) {
                        .spill => |slot| {
                            mem_moves[nmem] = .{ .src = src, .slot = slot };
                            nmem += 1;
                        },
                        .reg => |c| {
                            reg_moves[nreg] = .{ .src = src, .dst = color_regs[c] };
                            nreg += 1;
                        },
                    }
                },
                else => {},
            }
        }
        for (mem_moves[0..nmem]) |m| try self.storeSpill(m.src, m.slot);
        try self.parallelMoveRegs(reg_moves[0..nreg]);

        // ---- Blocks ----
        for (func.blocks.items, 0..) |*blk, bi| {
            self.block_offsets[bi] = self.pos();
            for (blk.ins.items) |ins| {
                if (ins == .param) continue;
                try self.emitIns(ins);
            }
            if (blk.term) |t| try self.emitTerm(func, t);
        }
        // ---- Epilogue ----
        const epilogue_off = self.pos();
        for (0..regalloc.num_colors) |c| {
            if ((ra_res.used_callee_mask & (@as(u32, 1) << @intCast(c))) != 0) {
                try self.loadAtFp(color_regs[c], self.slot_offsets[self.save_slot[c]]);
            }
        }
        // ld ra, -8(s0)
        _ = try self.emit(rv.encI(-8, rv.s0, rv.funct3_ld, rv.ra, rv.op_load));
        // mv sp, s0
        try self.emitMv(rv.sp, rv.s0);
        // ld s0, -16(sp)
        _ = try self.emit(rv.encI(-16, rv.sp, rv.funct3_ld, rv.s0, rv.op_load));
        // ret (jalr x0, 0(ra))
        _ = try self.emit(rv.encI(0, rv.ra, 0, rv.zero, rv.op_jalr));

        // ---- Patch local control-flow fixups ----
        for (self.local_fixups.items) |fx| {
            const target_off = if (fx.epilogue) epilogue_off else self.block_offsets[fx.target];
            if (target_off == std.math.maxInt(u64)) return self.fail("internal: missing block offset");
            const delta: i64 = @as(i64, @intCast(target_off)) - @as(i64, @intCast(fx.offset));
            if (delta < -(1 << 20) or delta >= (1 << 20) or (delta & 1) != 0) return self.fail("function too large for local branch range");
            self.code.patch32(fx.offset, rv.encJ(@intCast(delta), rv.zero, rv.op_jal));
        }
        return func_start;
    }

    // ---- Top level ---------------------------------------------------------
};

pub fn emitProgram(alloc: Allocator, diag: *Diag, out: *const C.CompileOutput) Error!EmitOutput {
    var cg = Codegen{
        .alloc = alloc,
        .diag = diag,
        .code = rv.Code.init(alloc),
        .save_slot = std.mem.zeroes([regalloc.num_colors]u32),
        .data_fixups = .empty,
        .calls = .empty,
    };
    const nfuncs = out.funcs.len;
    const func_offsets = alloc.alloc(u64, nfuncs) catch return error.OutOfMemory;
    @memset(func_offsets, 0);
    // Copy functions because regalloc mutates slots and we want mutable funcs.
    // out.funcs is already heap memory owned by the compiler arena; cast away
    // const through a mutable slice copy of pointers is unnecessary: make a
    // mutable copy of the array of Func structs.
    const funcs = alloc.alloc(ir.Func, nfuncs) catch return error.OutOfMemory;
    for (out.funcs, 0..) |f, i| funcs[i] = f;
    for (funcs, 0..) |*f, i| {
        const off = try cg.emitFunction(f);
        func_offsets[i] = off;
        if (cg.pos() > max_total_image) return cg.fail("generated code is too large");
    }
    // Patch cross-function calls.
    for (cg.calls.items) |cf| {
        if (cf.func >= nfuncs) return cg.fail("internal: call target index out of range");
        if (funcs[cf.func].blocks.items.len == 0) return cg.fail("call to undefined function");
        const delta: i64 = @as(i64, @intCast(func_offsets[cf.func])) - @as(i64, @intCast(cf.offset));
        if (delta < -(1 << 20) or delta >= (1 << 20) or (delta & 1) != 0) return cg.fail("call target out of range (text too large)");
        cg.code.patch32(cf.offset, rv.encJ(@intCast(delta), rv.ra, rv.op_jal));
    }

    const text = cg.code.buf.items;
    const text_size: u64 = text.len;
    // ---- Data layout ----
    const rodata_base: u64 = if (text_size == 0) 0 else util.alignUp(text_size, 4096);
    var ro_off: u64 = 0;
    for (out.data) |*obj| {
        if (!obj.rodata) continue;
        const a = @max(obj.algn, 1);
        ro_off = util.alignUp(ro_off, a);
        obj.addr = rodata_base + ro_off;
        obj.file_offset = 0x1000 + obj.addr;
        ro_off += obj.size;
    }
    // Keep the read-only PT_LOAD non-empty so it never overlaps the RW
    // segment's virtual address (a single zero pad byte is harmless).
    const rodata_size: u64 = if (ro_off == 0) 1 else ro_off;
    const data_base = util.alignUp(rodata_base + rodata_size, 4096);
    var d_off: u64 = 0;
    // Initialized data first, then bss.
    for (out.data) |*obj| {
        if (obj.rodata or !obj.has_init) continue;
        const a = @max(obj.algn, 1);
        d_off = util.alignUp(d_off, a);
        obj.addr = data_base + d_off;
        obj.file_offset = 0x1000 + obj.addr;
        d_off += obj.size;
    }
    const data_filesz = d_off;
    var b_off = util.alignUp(d_off, 8);
    for (out.data) |*obj| {
        if (obj.rodata or obj.has_init) continue;
        const a = @max(obj.algn, 1);
        b_off = util.alignUp(b_off, a);
        obj.addr = data_base + b_off;
        obj.file_offset = 0;
        b_off += obj.size;
    }
    const data_memsz = b_off;
    const image_end = data_base + data_memsz;
    if (image_end > 0x7000_0000) return cg.fail("image virtual address space exceeds 0x70000000");

    // Apply data relocations to initialized buffers.
    for (out.data) |*obj| {
        if (!obj.has_init) continue;
        for (obj.relocs.items) |rel| {
            if (rel.target >= out.data.len) return cg.fail("internal: bad data relocation target");
            const target_addr = out.data[rel.target].addr +% @as(u64, @bitCast(rel.addend));
            if (rel.offset + 8 > obj.init.len) return cg.fail("internal: bad data relocation offset");
            const v = target_addr;
            var k: usize = 0;
            while (k < 8) : (k += 1) {
                obj.init[@intCast(rel.offset + k)] = @truncate(v >> @intCast(k * 8));
            }
        }
    }
    // Patch absolute data address fixups (lui + addi pairs).
    for (cg.data_fixups.items) |fx| {
        if (fx.data >= out.data.len) return cg.fail("internal: bad lea_data target");
        const addr_i: i64 = @as(i64, @intCast(out.data[fx.data].addr)) + fx.addend;
        if (addr_i < 0 or addr_i >= 0x7000_0000) return cg.fail("data address out of supported range");
        const addr: u64 = @intCast(addr_i);
        var hi: u32 = @intCast((addr >> 12) & 0xfffff);
        var lo: i64 = @intCast(addr & 0xfff);
        if (lo >= 0x800) {
            hi = (hi + 1) & 0xfffff;
            lo -= 4096;
        }
        cg.code.patch32(fx.offset, rv.encU(hi, fx.rd, rv.op_lui));
        cg.code.patch32(fx.offset + 4, rv.encI(@intCast(lo), fx.rd, 0, fx.rd, rv.op_opimm));
    }

    const entry = func_offsets[out.start_index];
    return .{
        .text = cg.code.buf.items,
        .func_offsets = func_offsets,
        .data = out.data,
        .entry = entry,
        .rodata_base = rodata_base,
        .data_base = data_base,
        .rodata_size = rodata_size,
        .data_filesz = data_filesz,
        .data_memsz = data_memsz,
    };
}
