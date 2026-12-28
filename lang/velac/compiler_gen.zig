//! IR generation for VelaLang (semantic checks happen during generation).
const std = @import("std");
const util = @import("util.zig");
const ast = @import("ast.zig");
const ir = @import("ir.zig");
const types_mod = @import("types.zig");
const C = @import("compiler.zig");

const Allocator = util.Allocator;
const Error = util.Error;
const Compiler = C.Compiler;
const TypeId = types_mod.TypeId;
const Reg = ir.Reg;
const Operand = ir.Operand;
const TyInfo = ir.TyInfo;
const Value = C.Value;
const Place = C.Place;
const FuncGen = C.FuncGen;
const ConstVal = C.ConstVal;

const max_local_size: u64 = 4096;
const max_frame_slots: u64 = 6144;

fn fail(c: *Compiler, line: u32, col: u32, msg: []const u8) Error {
    return c.failAt(line, col, msg);
}

fn ptrTo(c: *Compiler, elem: TypeId) Error!TypeId {
    return c.tt.internPtr(elem) catch error.OutOfMemory;
}

fn u8Ptr(c: *Compiler) Error!TypeId {
    return ptrTo(c, c.tt.t_u8);
}

fn boolVal(c: *Compiler, op: Operand) Value {
    return .{ .ty = c.tt.t_bool, .op = op };
}
fn intVal(c: *Compiler, ty: TypeId, op: Operand) Value {
    _ = c;
    return .{ .ty = ty, .op = op };
}
fn immOp(v: i64) Operand {
    return .{ .imm = v };
}

fn constToValue(c: *Compiler, cv: ConstVal) Value {
    if (cv.kind == .bool) return .{ .ty = c.tt.t_bool, .op = .{ .imm = if (cv.bits != 0) 1 else 0 } };
    if (cv.unsigned) return .{ .ty = c.tt.t_u64, .op = .{ .imm = @bitCast(cv.bits) } };
    return .{ .ty = c.tt.t_i64, .op = .{ .imm = @bitCast(cv.bits) } };
}

fn operandAsConst(c: *Compiler, v: Value) ?ConstVal {
    if (v.op != .imm) return null;
    const t = c.tt.get(v.ty);
    return switch (t.kind) {
        .bool_ => .{ .kind = .bool, .bits = if (v.op.imm != 0) 1 else 0 },
        .int_ => .{ .kind = .int, .bits = @bitCast(v.op.imm), .unsigned = !t.signed },
        .null_ => .{ .kind = .int, .bits = 0, .unsigned = true },
        else => null,
    };
}

fn normalizedImm(c: *Compiler, ty: TypeId, cv: ConstVal) i64 {
    const t = c.tt.get(ty);
    if (t.kind == .bool_) return if (cv.bits != 0) 1 else 0;
    if (t.kind == .int_) {
        const nb = Compiler.normalizeBits(cv.bits, t.bits, t.signed);
        return @bitCast(nb);
    }
    return @bitCast(cv.bits);
}

fn convertValue(c: *Compiler, v: Value, dest: TypeId, explicit: bool, line: u32, col: u32) Error!Value {
    if (v.ty == dest) return v;
    const dt = c.tt.get(dest);
    const st = c.tt.get(v.ty);
    if (dt.kind == .void_ or dt.kind == .null_) return fail(c, line, col, "invalid conversion target");
    if (explicit) {
        switch (dt.kind) {
            .bool_ => {
                switch (st.kind) {
                    .bool_ => return Value{ .ty = dest, .op = v.op },
                    .int_, .ptr => {
                        if (v.op == .imm) return boolVal(c, .{ .imm = if (v.op.imm != 0) 1 else 0 });
                        const dst = try c.newReg();
                        try c.emitIns(.{ .cmp = .{ .dst = dst, .kind = .ne, .a = v.op, .b = .{ .imm = 0 }, .ty = c.tyInfo(v.ty) } });
                        return boolVal(c, .{ .reg = dst });
                    },
                    else => return fail(c, line, col, "invalid cast to bool"),
                }
            },
            .int_ => {
                switch (st.kind) {
                    .bool_ => {
                        if (v.op == .imm) return intVal(c, dest, .{ .imm = if (v.op.imm != 0) 1 else 0 });
                        return intVal(c, dest, v.op);
                    },
                    .null_ => return fail(c, line, col, "cannot cast null to integer"),
                    .int_ => {
                        if (v.op == .imm) {
                            return intVal(c, dest, .{ .imm = normalizedImm(c, dest, operandAsConst(c, v).?) });
                        }
                        if (st.signed == dt.signed and dt.bits >= st.bits) return intVal(c, dest, v.op);
                        const dst = try c.newReg();
                        try c.emitIns(.{ .cast = .{ .dst = dst, .src = v.op, .to = c.tyInfo(dest) } });
                        return intVal(c, dest, .{ .reg = dst });
                    },
                    .ptr => {
                        if (v.op == .imm) {
                            const cv = ConstVal{ .kind = .int, .bits = @bitCast(v.op.imm), .unsigned = true };
                            return intVal(c, dest, .{ .imm = normalizedImm(c, dest, cv) });
                        }
                        if (dt.bits >= 64) return intVal(c, dest, v.op);
                        const dst = try c.newReg();
                        try c.emitIns(.{ .cast = .{ .dst = dst, .src = v.op, .to = c.tyInfo(dest) } });
                        return intVal(c, dest, .{ .reg = dst });
                    },
                    else => return fail(c, line, col, "invalid cast to integer"),
                }
            },
            .ptr => {
                switch (st.kind) {
                    .ptr => return Value{ .ty = dest, .op = v.op },
                    .null_ => return Value{ .ty = dest, .op = .{ .imm = 0 } },
                    .int_ => {
                        // Integer value is already normalized to 64-bit according to its type.
                        return Value{ .ty = dest, .op = v.op };
                    },
                    else => return fail(c, line, col, "invalid cast to pointer"),
                }
            },
            else => return fail(c, line, col, "invalid cast target"),
        }
    }
    // Implicit conversions.
    switch (dt.kind) {
        .ptr => {
            if (st.kind == .null_) return Value{ .ty = dest, .op = .{ .imm = 0 } };
            return fail(c, line, col, "cannot implicitly convert to pointer (use an explicit cast)");
        },
        .int_ => {
            if (st.kind != .int_) return fail(c, line, col, "cannot implicitly convert to integer");
            if (v.op == .imm) {
                const cv = operandAsConst(c, v).?;
                if (!Compiler.constFitsInt(cv, dt.bits, dt.signed)) return fail(c, line, col, "constant out of range for target type");
                return intVal(c, dest, .{ .imm = normalizedImm(c, dest, cv) });
            }
            const ok = blk: {
                if (dt.bits < st.bits) break :blk false;
                if (dt.signed == st.signed) break :blk true;
                if (!st.signed and dt.signed) break :blk dt.bits > st.bits;
                break :blk false;
            };
            if (!ok) return fail(c, line, col, "implicit narrowing or sign-changing conversion; use an explicit cast");
            return intVal(c, dest, v.op);
        },
        .bool_ => {
            if (st.kind == .bool_) return Value{ .ty = dest, .op = v.op };
            return fail(c, line, col, "expected bool");
        },
        else => return fail(c, line, col, "invalid implicit conversion"),
    }
}

fn requireBool(c: *Compiler, v: Value, line: u32, col: u32) Error!Value {
    if (c.tt.isBool(v.ty)) return v;
    return fail(c, line, col, "condition/operand must have type bool");
}

fn emitConst(c: *Compiler, ty: TypeId, val: i64) Error!Value {
    const r = try c.newReg();
    try c.emitIns(.{ .imm = .{ .dst = r, .val = val } });
    return intVal(c, ty, .{ .reg = r });
}

fn isPlaceSyntax(e: *ast.Expr) bool {
    return switch (e.kind) {
        .ident, .index, .member => true,
        .unary => |u| u.op == .deref,
        else => false,
    };
}

fn placeType(c: *Compiler, p: Place) TypeId {
    _ = c;
    return switch (p) {
        .vreg => |v| v.ty,
        .mem => |m| m.ty,
    };
}

fn placeAddr(c: *Compiler, p: Place, line: u32, col: u32) Error!Operand {
    return switch (p) {
        .vreg => fail(c, line, col, "cannot take address of register variable"),
        .mem => |m| m.addr,
    };
}

fn addrOffset(c: *Compiler, base: Operand, off: i64, line: u32, col: u32) Error!Operand {
    _ = line;
    _ = col;
    if (off == 0) return base;
    const dst = try c.newReg();
    try c.emitIns(.{ .bin = .{ .dst = dst, .kind = .add, .a = base, .b = .{ .imm = off }, .ty = .{ .bits = 64, .signed = false } } });
    return .{ .reg = dst };
}

fn loadFromAddr(c: *Compiler, addr: Operand, ty: TypeId) Error!Value {
    const t = c.tt.get(ty);
    if (t.kind == .bool_) {
        const r = try c.newReg();
        try c.emitIns(.{ .load = .{ .dst = r, .addr = addr, .ty = .{ .bits = 8, .signed = false } } });
        const cond = try c.newReg();
        try c.emitIns(.{ .cmp = .{ .dst = cond, .kind = .ne, .a = .{ .reg = r }, .b = .{ .imm = 0 }, .ty = .{ .bits = 8, .signed = false } } });
        return boolVal(c, .{ .reg = cond });
    }
    if (!(t.kind == .int_ or t.kind == .ptr)) return fail(c, 0, 0, "internal: load of non-scalar type");
    const r = try c.newReg();
    try c.emitIns(.{ .load = .{ .dst = r, .addr = addr, .ty = c.tyInfo(ty) } });
    return intVal(c, ty, .{ .reg = r });
}

fn storeToAddr(c: *Compiler, addr: Operand, val: Operand, ty: TypeId) Error!void {
    try c.emitIns(.{ .store = .{ .addr = addr, .val = val, .ty = c.tyInfo(ty) } });
}

fn valueOfPlace(c: *Compiler, p: Place, line: u32, col: u32) Error!Value {
    const ty = placeType(c, p);
    const t = c.tt.get(ty);
    if (t.kind == .array) {
        const addr = try placeAddr(c, p, line, col);
        const pt = try ptrTo(c, t.elem);
        return intVal(c, pt, addr);
    }
    if (t.kind == .struct_) return fail(c, line, col, "struct value cannot be used as a scalar expression");
    if (t.kind == .void_) return fail(c, line, col, "void value cannot be used");
    switch (p) {
        .vreg => |v| return intVal(c, v.ty, .{ .reg = v.reg }),
        .mem => |m| return loadFromAddr(c, m.addr, m.ty),
    }
}

fn loadPlace(c: *Compiler, p: Place, line: u32, col: u32) Error!Value {
    return valueOfPlace(c, p, line, col);
}

fn allocSlot(c: *Compiler, size: u64, algn: u64, line: u32, col: u32) Error!u32 {
    if (size == 0 or size > max_local_size) return fail(c, line, col, "local object is too large (max 4096 bytes; use alloc() for larger buffers)");
    const f = c.fg.?.func;
    var total: u64 = 0;
    for (f.slots.items) |s| total += util.alignUp(s.size, 8);
    if (total + size > max_frame_slots) return fail(c, line, col, "stack frame is too large (use alloc())");
    const id: u32 = @intCast(f.slots.items.len);
    f.slots.append(c.alloc, .{ .size = size, .algn = algn }) catch return error.OutOfMemory;
    return id;
}

fn slotAddr(c: *Compiler, slot: u32) Error!Operand {
    const r = try c.newReg();
    try c.emitIns(.{ .lea_slot = .{ .dst = r, .slot = slot, .offset = 0 } });
    return .{ .reg = r };
}

fn emitLoadChunk(c: *Compiler, addr: Operand, size: u64, signed: bool) Error!Operand {
    const r = try c.newReg();
    const ty = TyInfo{ .bits = @intCast(size * 8), .signed = signed };
    try c.emitIns(.{ .load = .{ .dst = r, .addr = addr, .ty = ty } });
    return .{ .reg = r };
}
fn emitStoreChunk(c: *Compiler, addr: Operand, val: Operand, size: u64) Error!void {
    const ty = TyInfo{ .bits = @intCast(size * 8), .signed = false };
    try c.emitIns(.{ .store = .{ .addr = addr, .val = val, .ty = ty } });
}
fn chunkSize(rem: u64) u64 {
    if (rem >= 8) return 8;
    if (rem >= 4) return 4;
    if (rem >= 2) return 2;
    return 1;
}

fn emitMemZero(c: *Compiler, addr: Operand, size: u64) Error!void {
    if (size == 0) return;
    if (size <= 32) {
        var off: u64 = 0;
        while (off < size) {
            const ch = chunkSize(size - off);
            const a = try addrOffset(c, addr, @intCast(off), 0, 0);
            try emitStoreChunk(c, a, .{ .imm = 0 }, ch);
            off += ch;
        }
        return;
    }
    const nwords = size / 8;
    const rem = size % 8;
    const idx = try c.newReg();
    try c.emitIns(.{ .imm = .{ .dst = idx, .val = 0 } });
    const loop_bb = try c.newBlock();
    const body_bb = try c.newBlock();
    const exit_bb = try c.newBlock();
    try c.setTerm(.{ .jmp = loop_bb });
    c.switchBlock(loop_bb);
    const cond = try c.newReg();
    try c.emitIns(.{ .cmp = .{ .dst = cond, .kind = .lt, .a = .{ .reg = idx }, .b = .{ .imm = @intCast(nwords) }, .ty = .{ .bits = 64, .signed = false } } });
    try c.setTerm(.{ .br = .{ .cond = .{ .reg = cond }, .then_bb = body_bb, .else_bb = exit_bb } });
    c.switchBlock(body_bb);
    const a2 = try c.newReg();
    try c.emitIns(.{ .bin = .{ .dst = a2, .kind = .add, .a = addr, .b = .{ .reg = idx }, .ty = .{ .bits = 64, .signed = false } } });
    try emitStoreChunk(c, .{ .reg = a2 }, .{ .imm = 0 }, 8);
    const nxt = try c.newReg();
    try c.emitIns(.{ .bin = .{ .dst = nxt, .kind = .add, .a = .{ .reg = idx }, .b = .{ .imm = 1 }, .ty = .{ .bits = 64, .signed = false } } });
    try c.emitIns(.{ .copy = .{ .dst = idx, .src = .{ .reg = nxt } } });
    try c.setTerm(.{ .jmp = loop_bb });
    c.switchBlock(exit_bb);
    if (rem > 0) {
        var off: u64 = nwords * 8;
        while (off < size) {
            const ch = chunkSize(size - off);
            const a = try addrOffset(c, addr, @intCast(off), 0, 0);
            try emitStoreChunk(c, a, .{ .imm = 0 }, ch);
            off += ch;
        }
    }
}

fn emitMemCopy(c: *Compiler, dst: Operand, src: Operand, size: u64) Error!void {
    if (size == 0) return;
    if (size <= 32) {
        var off: u64 = 0;
        while (off < size) {
            const ch = chunkSize(size - off);
            const so = try addrOffset(c, src, @intCast(off), 0, 0);
            const do = try addrOffset(c, dst, @intCast(off), 0, 0);
            const cv = try emitLoadChunk(c, so, ch, false);
            try emitStoreChunk(c, do, cv, ch);
            off += ch;
        }
        return;
    }
    const nwords = size / 8;
    const rem = size % 8;
    const idx = try c.newReg();
    try c.emitIns(.{ .imm = .{ .dst = idx, .val = 0 } });
    const loop_bb = try c.newBlock();
    const body_bb = try c.newBlock();
    const exit_bb = try c.newBlock();
    try c.setTerm(.{ .jmp = loop_bb });
    c.switchBlock(loop_bb);
    const cond = try c.newReg();
    try c.emitIns(.{ .cmp = .{ .dst = cond, .kind = .lt, .a = .{ .reg = idx }, .b = .{ .imm = @intCast(nwords) }, .ty = .{ .bits = 64, .signed = false } } });
    try c.setTerm(.{ .br = .{ .cond = .{ .reg = cond }, .then_bb = body_bb, .else_bb = exit_bb } });
    c.switchBlock(body_bb);
    const sa = try c.newReg();
    try c.emitIns(.{ .bin = .{ .dst = sa, .kind = .add, .a = src, .b = .{ .reg = idx }, .ty = .{ .bits = 64, .signed = false } } });
    const da = try c.newReg();
    try c.emitIns(.{ .bin = .{ .dst = da, .kind = .add, .a = dst, .b = .{ .reg = idx }, .ty = .{ .bits = 64, .signed = false } } });
    const v = try emitLoadChunk(c, .{ .reg = sa }, 8, false);
    try emitStoreChunk(c, .{ .reg = da }, v, 8);
    const nxt = try c.newReg();
    try c.emitIns(.{ .bin = .{ .dst = nxt, .kind = .add, .a = .{ .reg = idx }, .b = .{ .imm = 1 }, .ty = .{ .bits = 64, .signed = false } } });
    try c.emitIns(.{ .copy = .{ .dst = idx, .src = .{ .reg = nxt } } });
    try c.setTerm(.{ .jmp = loop_bb });
    c.switchBlock(exit_bb);
    if (rem > 0) {
        var off: u64 = nwords * 8;
        while (off < size) {
            const ch = chunkSize(size - off);
            const so = try addrOffset(c, src, @intCast(off), 0, 0);
            const do = try addrOffset(c, dst, @intCast(off), 0, 0);
            const cv = try emitLoadChunk(c, so, ch, false);
            try emitStoreChunk(c, do, cv, ch);
            off += ch;
        }
    }
}

fn emitTrapBlock(c: *Compiler, code: u8) Error!void {
    try c.emitIns(.{ .trap = code });
    try c.setTerm(.{ .ret = .{ .imm = 0 } });
}

fn emitCheckDivZero(c: *Compiler, rhs: Operand, common: TyInfo, line: u32, col: u32) Error!void {
    if (rhs == .imm) {
        if (rhs.imm == 0) return fail(c, line, col, "division by zero in constant expression");
        return;
    }
    const cond = try c.newReg();
    try c.emitIns(.{ .cmp = .{ .dst = cond, .kind = .eq, .a = rhs, .b = .{ .imm = 0 }, .ty = common } });
    const ok_bb = try c.newBlock();
    const fail_bb = try c.newBlock();
    try c.setTerm(.{ .br = .{ .cond = .{ .reg = cond }, .then_bb = fail_bb, .else_bb = ok_bb } });
    c.switchBlock(fail_bb);
    try emitTrapBlock(c, 135);
    c.switchBlock(ok_bb);
}

fn emitCheckShift(c: *Compiler, rhs: Value, bits: u16, line: u32, col: u32) Error!void {
    const t = c.tt.get(rhs.ty);
    if (t.kind != .int_) return fail(c, line, col, "shift count must be an integer");
    if (rhs.op == .imm) {
        const raw: u64 = @bitCast(rhs.op.imm);
        // For signed/narrow types normalization makes negative values huge as
        // unsigned; either way a valid count is < bits.
        if (raw >= bits) return fail(c, line, col, "shift count out of range");
        return;
    }
    const cond = try c.newReg();
    try c.emitIns(.{ .cmp = .{ .dst = cond, .kind = .lt, .a = rhs.op, .b = .{ .imm = bits }, .ty = .{ .bits = 64, .signed = false } } });
    const ok_bb = try c.newBlock();
    const fail_bb = try c.newBlock();
    try c.setTerm(.{ .br = .{ .cond = .{ .reg = cond }, .then_bb = ok_bb, .else_bb = fail_bb } });
    c.switchBlock(fail_bb);
    try emitTrapBlock(c, 136);
    c.switchBlock(ok_bb);
}

fn emitBoundsCheck(c: *Compiler, idx: Value, len: u64, line: u32, col: u32) Error!void {
    const t = c.tt.get(idx.ty);
    if (t.kind != .int_) return fail(c, line, col, "array index must be an integer");
    if (idx.op == .imm) {
        const raw: u64 = @bitCast(idx.op.imm);
        if (raw >= len) return fail(c, line, col, "array index out of bounds");
        return;
    }
    const cond = try c.newReg();
    try c.emitIns(.{ .cmp = .{ .dst = cond, .kind = .lt, .a = idx.op, .b = .{ .imm = @intCast(len) }, .ty = .{ .bits = 64, .signed = false } } });
    const ok_bb = try c.newBlock();
    const fail_bb = try c.newBlock();
    try c.setTerm(.{ .br = .{ .cond = .{ .reg = cond }, .then_bb = ok_bb, .else_bb = fail_bb } });
    c.switchBlock(fail_bb);
    try emitTrapBlock(c, 134);
    c.switchBlock(ok_bb);
}

fn canWiden(c: *Compiler, src: TypeId, dest: TypeId) bool {
    const st = c.tt.get(src);
    const dt = c.tt.get(dest);
    if (st.kind != .int_ or dt.kind != .int_) return false;
    if (dt.bits < st.bits) return false;
    if (dt.signed == st.signed) return true;
    if (!st.signed and dt.signed) return dt.bits > st.bits;
    return false;
}

fn unifyValues(c: *Compiler, lv: *Value, rv: *Value, line: u32, col: u32) Error!TypeId {
    if (lv.ty == rv.ty) return lv.ty;
    const lt = c.tt.get(lv.ty);
    const rt = c.tt.get(rv.ty);
    if (lt.kind != .int_ or rt.kind != .int_) return fail(c, line, col, "operands must be integers of compatible types");
    if (lv.op == .imm and rv.op != .imm) {
        if (convertValue(c, lv.*, rv.ty, false, line, col)) |nv| {
            lv.* = nv;
            return rv.ty;
        } else |_| {}
    }
    if (rv.op == .imm and lv.op != .imm) {
        if (convertValue(c, rv.*, lv.ty, false, line, col)) |nv| {
            rv.* = nv;
            return lv.ty;
        } else |_| {}
    }
    if (lv.op == .imm and rv.op == .imm) {
        if (convertValue(c, rv.*, lv.ty, false, line, col)) |nv| {
            rv.* = nv;
            return lv.ty;
        } else |_| {}
        if (convertValue(c, lv.*, rv.ty, false, line, col)) |nv| {
            lv.* = nv;
            return rv.ty;
        } else |_| {}
        return fail(c, line, col, "constant operands have incompatible types; cast explicitly");
    }
    if (canWiden(c, lv.ty, rv.ty)) {
        lv.* = try convertValue(c, lv.*, rv.ty, false, line, col);
        return rv.ty;
    }
    if (canWiden(c, rv.ty, lv.ty)) {
        rv.* = try convertValue(c, rv.*, lv.ty, false, line, col);
        return lv.ty;
    }
    return fail(c, line, col, "mismatched operand types; use an explicit cast");
}

fn scaledOffset(c: *Compiler, idx: Value, scale: u64, line: u32, col: u32) Error!Operand {
    _ = line;
    _ = col;
    if (scale == 1) return idx.op;
    if (idx.op == .imm) {
        const raw: u64 = @bitCast(idx.op.imm);
        return .{ .imm = @bitCast(raw *% scale) };
    }
    const dst = try c.newReg();
    if (util.isPowerOfTwo(scale)) {
        var sh: u6 = 0;
        var t = scale;
        while (t > 1) : (t >>= 1) sh += 1;
        try c.emitIns(.{ .bin = .{ .dst = dst, .kind = .shl, .a = idx.op, .b = .{ .imm = sh }, .ty = .{ .bits = 64, .signed = false } } });
    } else {
        try c.emitIns(.{ .bin = .{ .dst = dst, .kind = .mul, .a = idx.op, .b = .{ .imm = @intCast(scale) }, .ty = .{ .bits = 64, .signed = false } } });
    }
    return .{ .reg = dst };
}

fn applyBinary(c: *Compiler, op: ast.BinOp, lv_in: Value, rv_in: Value, line: u32, col: u32) Error!Value {
    var lv = lv_in;
    var rv = rv_in;
    const lt = c.tt.get(lv.ty);
    const rt = c.tt.get(rv.ty);
    const lptr = lt.kind == .ptr;
    const rptr = rt.kind == .ptr;
    const lnull = lt.kind == .null_;
    const rnull = rt.kind == .null_;
    const is_cmp = switch (op) {
        .eq, .ne, .lt, .le, .gt, .ge => true,
        else => false,
    };

    if (lptr or rptr or lnull or rnull) {
        // Pointer comparisons against null or same-typed pointers.
        if (is_cmp) {
            var lval = lv;
            var rval = rv;
            var pty: TypeId = 0;
            if (lptr and rptr) {
                if (lval.ty != rval.ty) return fail(c, line, col, "pointer comparison requires identical pointer types");
                pty = lval.ty;
            } else if (lptr and rnull) {
                rval = Value{ .ty = lval.ty, .op = .{ .imm = 0 } };
                pty = lval.ty;
            } else if (rptr and lnull) {
                lval = Value{ .ty = rval.ty, .op = .{ .imm = 0 } };
                pty = rval.ty;
            } else if (lnull and rnull) {
                return boolVal(c, .{ .imm = if (op == .eq) 1 else if (op == .ne) 0 else 0 });
            } else return fail(c, line, col, "invalid pointer comparison");
            const kind: ir.CmpKind = switch (op) {
                .eq => .eq,
                .ne => .ne,
                .lt => .lt,
                .le => .le,
                .gt => .gt,
                .ge => .ge,
                else => unreachable,
            };
            const dst = try c.newReg();
            try c.emitIns(.{ .cmp = .{ .dst = dst, .kind = kind, .a = lval.op, .b = rval.op, .ty = .{ .bits = 64, .signed = false } } });
            return boolVal(c, .{ .reg = dst });
        }
        // Pointer +/- integer and pointer difference.
        if (op == .add) {
            var pv: Value = undefined;
            var iv: Value = undefined;
            if (lptr and rt.kind == .int_) {
                pv = lv;
                iv = rv;
            } else if (rptr and lt.kind == .int_) {
                pv = rv;
                iv = lv;
            } else return fail(c, line, col, "invalid pointer addition");
            const elem = c.tt.get(pv.ty).elem;
            const et = c.tt.get(elem);
            if (et.kind == .void_ or !et.complete or et.size == 0) return fail(c, line, col, "pointer arithmetic requires a complete non-void element type");
            const off = try scaledOffset(c, iv, et.size, line, col);
            if (off == .imm and off.imm == 0) return pv;
            const dst = try c.newReg();
            try c.emitIns(.{ .bin = .{ .dst = dst, .kind = .add, .a = pv.op, .b = off, .ty = .{ .bits = 64, .signed = false } } });
            return intVal(c, pv.ty, .{ .reg = dst });
        }
        if (op == .sub) {
            if (lptr and rt.kind == .int_) {
                const elem = c.tt.get(lv.ty).elem;
                const et = c.tt.get(elem);
                if (et.kind == .void_ or !et.complete or et.size == 0) return fail(c, line, col, "pointer arithmetic requires a complete non-void element type");
                const off = try scaledOffset(c, rv, et.size, line, col);
                if (off == .imm and off.imm == 0) return lv;
                const dst = try c.newReg();
                try c.emitIns(.{ .bin = .{ .dst = dst, .kind = .sub, .a = lv.op, .b = off, .ty = .{ .bits = 64, .signed = false } } });
                return intVal(c, lv.ty, .{ .reg = dst });
            }
            if (lptr and rptr) {
                if (lv.ty != rv.ty) return fail(c, line, col, "pointer subtraction requires identical pointer types");
                const elem = c.tt.get(lv.ty).elem;
                const et = c.tt.get(elem);
                if (et.kind == .void_ or !et.complete or et.size == 0) return fail(c, line, col, "pointer arithmetic requires a complete non-void element type");
                const diff = try c.newReg();
                try c.emitIns(.{ .bin = .{ .dst = diff, .kind = .sub, .a = lv.op, .b = rv.op, .ty = .{ .bits = 64, .signed = true } } });
                if (et.size == 1) return intVal(c, c.tt.t_i64, .{ .reg = diff });
                const q = try c.newReg();
                try c.emitIns(.{ .bin = .{ .dst = q, .kind = .div, .a = .{ .reg = diff }, .b = .{ .imm = @intCast(et.size) }, .ty = .{ .bits = 64, .signed = true } } });
                return intVal(c, c.tt.t_i64, .{ .reg = q });
            }
            return fail(c, line, col, "invalid pointer subtraction");
        }
        return fail(c, line, col, "invalid pointer operand for this operator");
    }

    // Logical operators are lowered in genBinary; reject here.
    if (op == .log_and or op == .log_or) return fail(c, line, col, "internal: logical operator");

    if (lt.kind == .bool_ or rt.kind == .bool_) {
        if (lt.kind != .bool_ or rt.kind != .bool_) return fail(c, line, col, "boolean operands require another bool");
        if (op != .eq and op != .ne) return fail(c, line, col, "boolean operands support only == and !=");
        const dst = try c.newReg();
        try c.emitIns(.{ .cmp = .{ .dst = dst, .kind = if (op == .eq) .eq else .ne, .a = lv.op, .b = rv.op, .ty = .{ .bits = 8, .signed = false } } });
        return boolVal(c, .{ .reg = dst });
    }

    if (lt.kind != .int_ or rt.kind != .int_) {
        // null comparisons with null/integers
        if (lnull or rnull) return fail(c, line, col, "null can only be compared with a pointer");
        return fail(c, line, col, "operator requires integer operands");
    }

    if (op == .shl or op == .shr) {
        // Shift result has left operand type; right operand may be any integer.
        try emitCheckShift(c, rv, lt.bits, line, col);
        const dst = try c.newReg();
        try c.emitIns(.{ .bin = .{ .dst = dst, .kind = if (op == .shl) .shl else .shr, .a = lv.op, .b = rv.op, .ty = c.tyInfo(lv.ty) } });
        return intVal(c, lv.ty, .{ .reg = dst });
    }

    const common = try unifyValues(c, &lv, &rv, line, col);
    const ci = c.tyInfo(common);
    switch (op) {
        .div, .mod => {
            try emitCheckDivZero(c, rv.op, ci, line, col);
            const dst = try c.newReg();
            try c.emitIns(.{ .bin = .{ .dst = dst, .kind = if (op == .div) .div else .mod, .a = lv.op, .b = rv.op, .ty = ci } });
            return intVal(c, common, .{ .reg = dst });
        },
        .add, .sub, .mul, .bit_and, .bit_or, .bit_xor => {
            const kind: ir.BinKind = switch (op) {
                .add => .add,
                .sub => .sub,
                .mul => .mul,
                .bit_and => .band,
                .bit_or => .bor,
                .bit_xor => .bxor,
                else => unreachable,
            };
            const dst = try c.newReg();
            try c.emitIns(.{ .bin = .{ .dst = dst, .kind = kind, .a = lv.op, .b = rv.op, .ty = ci } });
            return intVal(c, common, .{ .reg = dst });
        },
        .eq, .ne, .lt, .le, .gt, .ge => {
            const kind: ir.CmpKind = switch (op) {
                .eq => .eq,
                .ne => .ne,
                .lt => .lt,
                .le => .le,
                .gt => .gt,
                .ge => .ge,
                else => unreachable,
            };
            const dst = try c.newReg();
            try c.emitIns(.{ .cmp = .{ .dst = dst, .kind = kind, .a = lv.op, .b = rv.op, .ty = ci } });
            return boolVal(c, .{ .reg = dst });
        },
        else => return fail(c, line, col, "invalid binary operator"),
    }
}

fn genExpr(c: *Compiler, e: *ast.Expr) Error!Value {
    switch (e.kind) {
        .int_lit => |v| {
            if (v <= @as(u64, std.math.maxInt(i64))) return intVal(c, c.tt.t_i64, .{ .imm = @intCast(v) });
            return intVal(c, c.tt.t_u64, .{ .imm = @bitCast(v) });
        },
        .bool_lit => |b| return boolVal(c, .{ .imm = if (b) 1 else 0 }),
        .null_lit => return intVal(c, c.tt.t_null, .{ .imm = 0 }),
        .str_lit => |s| {
            const id = try c.addStringData(s);
            const r = try c.newReg();
            try c.emitIns(.{ .lea_data = .{ .dst = r, .data = id, .offset = 0 } });
            return intVal(c, try u8Ptr(c), .{ .reg = r });
        },
        .ident => |name| return genIdentValue(c, name, e.line, e.col),
        .unary => |u| {
            switch (u.op) {
                .plus => {
                    const v = try genExpr(c, u.operand);
                    if (c.tt.get(v.ty).kind != .int_) return fail(c, e.line, e.col, "unary '+' requires an integer");
                    return v;
                },
                .neg => {
                    const v = try genExpr(c, u.operand);
                    if (c.tt.get(v.ty).kind != .int_) return fail(c, e.line, e.col, "unary '-' requires an integer");
                    if (v.op == .imm) {
                        const bits: u64 = @bitCast(v.op.imm);
                        const cv = ConstVal{ .kind = .int, .bits = 0 -% bits, .unsigned = !c.tt.get(v.ty).signed };
                        return intVal(c, v.ty, .{ .imm = normalizedImm(c, v.ty, cv) });
                    }
                    const dst = try c.newReg();
                    try c.emitIns(.{ .un = .{ .dst = dst, .kind = .neg, .a = v.op, .ty = c.tyInfo(v.ty) } });
                    return intVal(c, v.ty, .{ .reg = dst });
                },
                .bitnot => {
                    const v = try genExpr(c, u.operand);
                    if (c.tt.get(v.ty).kind != .int_) return fail(c, e.line, e.col, "unary '~' requires an integer");
                    if (v.op == .imm) {
                        const bits: u64 = @bitCast(v.op.imm);
                        const cv = ConstVal{ .kind = .int, .bits = ~bits, .unsigned = !c.tt.get(v.ty).signed };
                        return intVal(c, v.ty, .{ .imm = normalizedImm(c, v.ty, cv) });
                    }
                    const dst = try c.newReg();
                    try c.emitIns(.{ .un = .{ .dst = dst, .kind = .bitnot, .a = v.op, .ty = c.tyInfo(v.ty) } });
                    return intVal(c, v.ty, .{ .reg = dst });
                },
                .lognot => {
                    const v = try requireBool(c, try genExpr(c, u.operand), e.line, e.col);
                    if (v.op == .imm) return boolVal(c, .{ .imm = if (v.op.imm == 0) 1 else 0 });
                    const dst = try c.newReg();
                    try c.emitIns(.{ .cmp = .{ .dst = dst, .kind = .eq, .a = v.op, .b = .{ .imm = 0 }, .ty = .{ .bits = 8, .signed = false } } });
                    return boolVal(c, .{ .reg = dst });
                },
                .addr => {
                    const p = try genPlace(c, u.operand);
                    const ty = placeType(c, p);
                    if (c.tt.get(ty).kind == .void_) return fail(c, e.line, e.col, "cannot take address of void");
                    const addr = try placeAddr(c, p, e.line, e.col);
                    return intVal(c, try ptrTo(c, ty), addr);
                },
                .deref => {
                    const p = try genPlace(c, e);
                    return valueOfPlace(c, p, e.line, e.col);
                },
                .pre_inc, .pre_dec => {
                    const p = try genPlace(c, u.operand);
                    const old = try loadPlace(c, p, e.line, e.col);
                    if (!(c.tt.get(old.ty).kind == .int_ or c.tt.get(old.ty).kind == .ptr)) return fail(c, e.line, e.col, "++/-- requires an integer or pointer");
                    const one = intVal(c, c.tt.t_i64, .{ .imm = 1 });
                    const nv = try applyBinary(c, if (u.op == .pre_inc) .add else .sub, old, one, e.line, e.col);
                    const conv = try convertValue(c, nv, old.ty, false, e.line, e.col);
                    switch (p) {
                        .vreg => |vr| try c.emitIns(.{ .copy = .{ .dst = vr.reg, .src = conv.op } }),
                        .mem => |m| try storeToAddr(c, m.addr, conv.op, m.ty),
                    }
                    return conv;
                },
            }
        },
        .postfix => |p| {
            const place = try genPlace(c, p.operand);
            var old = try loadPlace(c, place, e.line, e.col);
            if (!(c.tt.get(old.ty).kind == .int_ or c.tt.get(old.ty).kind == .ptr)) return fail(c, e.line, e.col, "++/-- requires an integer or pointer");
            // For register variables the loaded value aliases the variable's
            // vreg; snapshot it before the update overwrites that vreg.
            switch (place) {
                .vreg => {
                    const snapshot = try c.newReg();
                    try c.emitIns(.{ .copy = .{ .dst = snapshot, .src = old.op } });
                    old = intVal(c, old.ty, .{ .reg = snapshot });
                },
                .mem => {},
            }
            const one = intVal(c, c.tt.t_i64, .{ .imm = 1 });
            const nv = try applyBinary(c, if (p.op == .inc) .add else .sub, old, one, e.line, e.col);
            const conv = try convertValue(c, nv, old.ty, false, e.line, e.col);
            switch (place) {
                .vreg => |vr| try c.emitIns(.{ .copy = .{ .dst = vr.reg, .src = conv.op } }),
                .mem => |m| try storeToAddr(c, m.addr, conv.op, m.ty),
            }
            return old;
        },
        .binary => |b| {
            if (b.op == .log_and or b.op == .log_or) {
                const lv = try requireBool(c, try genExpr(c, b.lhs), b.lhs.line, b.lhs.col);
                // Always build the CFG so the right-hand side is type-checked
                // even when the left side is a constant.  codegen turns the
                // constant branch into a direct jump so side effects still
                // obey short-circuit evaluation.
                const res = try c.newReg();
                const rhs_bb = try c.newBlock();
                const short_bb = try c.newBlock();
                const join_bb = try c.newBlock();
                if (b.op == .log_and) {
                    try c.setTerm(.{ .br = .{ .cond = lv.op, .then_bb = rhs_bb, .else_bb = short_bb } });
                } else {
                    try c.setTerm(.{ .br = .{ .cond = lv.op, .then_bb = short_bb, .else_bb = rhs_bb } });
                }
                c.switchBlock(short_bb);
                try c.emitIns(.{ .imm = .{ .dst = res, .val = if (b.op == .log_and) 0 else 1 } });
                try c.setTerm(.{ .jmp = join_bb });
                c.switchBlock(rhs_bb);
                const rv = try requireBool(c, try genExpr(c, b.rhs), b.rhs.line, b.rhs.col);
                try c.emitIns(.{ .copy = .{ .dst = res, .src = rv.op } });
                try c.setTerm(.{ .jmp = join_bb });
                c.switchBlock(join_bb);
                return boolVal(c, .{ .reg = res });
            }
            const lv = try genExpr(c, b.lhs);
            const rv = try genExpr(c, b.rhs);
            return applyBinary(c, b.op, lv, rv, e.line, e.col);
        },
        .assign => |a| return genAssign(c, e, a.op, a.lhs, a.rhs),
        .ternary => |t| {
            const cond = try requireBool(c, try genExpr(c, t.cond), e.line, e.col);
            // Both arms are always analyzed for type errors; a constant
            // condition becomes a direct jump in codegen.
            const then_bb = try c.newBlock();
            const else_bb = try c.newBlock();
            const join_bb = try c.newBlock();
            try c.setTerm(.{ .br = .{ .cond = cond.op, .then_bb = then_bb, .else_bb = else_bb } });
            c.switchBlock(then_bb);
            var tv = try genExpr(c, t.then_expr);
            const then_end = c.fg.?.cur_block;
            c.switchBlock(else_bb);
            var ev = try genExpr(c, t.else_expr);
            const else_end = c.fg.?.cur_block;
            // Determine result type.
            var common: TypeId = undefined;
            if (tv.ty == ev.ty) {
                common = tv.ty;
            } else if (c.tt.isPtr(tv.ty) and c.tt.get(ev.ty).kind == .null_) {
                ev = try convertValue(c, ev, tv.ty, false, e.line, e.col);
                common = tv.ty;
            } else if (c.tt.isPtr(ev.ty) and c.tt.get(tv.ty).kind == .null_) {
                tv = try convertValue(c, tv, ev.ty, false, e.line, e.col);
                common = ev.ty;
            } else if (c.tt.isInt(tv.ty) and c.tt.isInt(ev.ty)) {
                common = try unifyValues(c, &tv, &ev, e.line, e.col);
            } else return fail(c, e.line, e.col, "ternary branches have incompatible types");
            if (!(c.tt.isScalar(common))) return fail(c, e.line, e.col, "ternary requires scalar result type");
            tv = try convertValue(c, tv, common, false, e.line, e.col);
            ev = try convertValue(c, ev, common, false, e.line, e.col);
            const res = try c.newReg();
            c.switchBlock(then_end);
            try c.emitIns(.{ .copy = .{ .dst = res, .src = tv.op } });
            try c.setTerm(.{ .jmp = join_bb });
            c.switchBlock(else_end);
            try c.emitIns(.{ .copy = .{ .dst = res, .src = ev.op } });
            try c.setTerm(.{ .jmp = join_bb });
            c.switchBlock(join_bb);
            return intVal(c, common, .{ .reg = res });
        },
        .call => |cl| return genCall(c, cl.name, cl.args, e.line, e.col),
        .index, .member => {
            const p = try genPlace(c, e);
            return valueOfPlace(c, p, e.line, e.col);
        },
        .cast => |cs| {
            const ty = try c.resolveTypeSyntax(cs.ty);
            const v = try genExpr(c, cs.operand);
            return convertValue(c, v, ty, true, e.line, e.col);
        },
        .sizeof_type => |ts| {
            const ty = try c.resolveTypeSyntax(ts);
            const t = c.tt.get(ty);
            if (!t.complete) return fail(c, e.line, e.col, "sizeof incomplete type");
            if (t.kind == .void_) return fail(c, e.line, e.col, "sizeof(void) is not allowed");
            return constToValue(c, .{ .kind = .int, .bits = t.size, .unsigned = true });
        },
        .sizeof_expr => return fail(c, e.line, e.col, "sizeof requires a parenthesized type: sizeof(Type)"),
    }
}

fn genIdentValue(c: *Compiler, name: []const u8, line: u32, col: u32) Error!Value {
    if (c.lookupLocal(name)) |e| {
        switch (e) {
            .vreg => |v| return intVal(c, v.ty, .{ .reg = v.reg }),
            .slot => |s| {
                const addr = try slotAddr(c, s.slot);
                return valueOfPlace(c, .{ .mem = .{ .ty = s.ty, .addr = addr } }, line, col);
            },
            .const_val => |cv| return constToValue(c, cv.val),
        }
    }
    if (c.globals.get(name)) |g| {
        const r = try c.newReg();
        try c.emitIns(.{ .lea_data = .{ .dst = r, .data = g.data_id, .offset = 0 } });
        return valueOfPlace(c, .{ .mem = .{ .ty = g.ty, .addr = .{ .reg = r } } }, line, col);
    }
    if (c.const_decls.contains(name)) {
        const p = try c.lookupGlobalConstPointer(name, line, col);
        return constToValue(c, p.val);
    }
    return fail(c, line, col, "unknown identifier");
}

fn genPlace(c: *Compiler, e: *ast.Expr) Error!Place {
    switch (e.kind) {
        .ident => |name| {
            if (c.lookupLocal(name)) |le| {
                switch (le) {
                    .vreg => |v| return .{ .vreg = .{ .ty = v.ty, .reg = v.reg } },
                    .slot => |s| {
                        const addr = try slotAddr(c, s.slot);
                        return .{ .mem = .{ .ty = s.ty, .addr = addr } };
                    },
                    .const_val => return fail(c, e.line, e.col, "constant is not assignable"),
                }
            }
            if (c.globals.get(name)) |g| {
                const r = try c.newReg();
                try c.emitIns(.{ .lea_data = .{ .dst = r, .data = g.data_id, .offset = 0 } });
                return .{ .mem = .{ .ty = g.ty, .addr = .{ .reg = r } } };
            }
            if (c.const_decls.contains(name)) return fail(c, e.line, e.col, "constant is not assignable");
            return fail(c, e.line, e.col, "unknown identifier");
        },
        .unary => |u| {
            if (u.op != .deref) return fail(c, e.line, e.col, "expression is not an lvalue");
            const v = try genExpr(c, u.operand);
            const t = c.tt.get(v.ty);
            if (t.kind != .ptr) return fail(c, e.line, e.col, "dereference requires a pointer");
            const et = c.tt.get(t.elem);
            if (et.kind == .void_) return fail(c, e.line, e.col, "cannot dereference void pointer");
            return .{ .mem = .{ .ty = t.elem, .addr = v.op } };
        },
        .index => |ix| return genIndexPlace(c, e, ix.base, ix.idx),
        .member => |m| {
            if (m.arrow) {
                const base_v = try genExpr(c, m.base);
                const bt = c.tt.get(base_v.ty);
                if (bt.kind != .ptr) return fail(c, e.line, e.col, "'->' requires a pointer to struct");
                const st = c.tt.get(bt.elem);
                if (st.kind != .struct_ or !st.complete) return fail(c, e.line, e.col, "'->' requires a pointer to a complete struct");
                const f = c.tt.findField(bt.elem, m.name) orelse return fail(c, e.line, e.col, "unknown struct field");
                const a = try addrOffset(c, base_v.op, @intCast(f.offset), e.line, e.col);
                return .{ .mem = .{ .ty = f.ty, .addr = a } };
            } else {
                const bp = try genPlace(c, m.base);
                const bty = placeType(c, bp);
                const st = c.tt.get(bty);
                if (st.kind != .struct_ or !st.complete) return fail(c, e.line, e.col, "'.' requires a struct value");
                const f = c.tt.findField(bty, m.name) orelse return fail(c, e.line, e.col, "unknown struct field");
                const base_addr = try placeAddr(c, bp, e.line, e.col);
                const a = try addrOffset(c, base_addr, @intCast(f.offset), e.line, e.col);
                return .{ .mem = .{ .ty = f.ty, .addr = a } };
            }
        },
        else => return fail(c, e.line, e.col, "expression is not an lvalue"),
    }
}

fn genIndexPlace(c: *Compiler, e: *ast.Expr, base_expr: *ast.Expr, idx_expr: *ast.Expr) Error!Place {
    var elem_ty: TypeId = 0;
    var base_addr: Operand = undefined;
    var arr_len: u64 = 0;
    var is_array = false;
    if (isPlaceSyntax(base_expr)) {
        const bp = try genPlace(c, base_expr);
        const bty = placeType(c, bp);
        const bt = c.tt.get(bty);
        if (bt.kind == .array) {
            is_array = true;
            arr_len = bt.len;
            elem_ty = bt.elem;
            base_addr = try placeAddr(c, bp, base_expr.line, base_expr.col);
        } else {
            const bv = try valueOfPlace(c, bp, base_expr.line, base_expr.col);
            const vt = c.tt.get(bv.ty);
            if (vt.kind != .ptr) return fail(c, e.line, e.col, "indexing requires an array or pointer");
            elem_ty = vt.elem;
            base_addr = bv.op;
        }
    } else {
        const bv = try genExpr(c, base_expr);
        const vt = c.tt.get(bv.ty);
        if (vt.kind != .ptr) return fail(c, e.line, e.col, "indexing requires an array or pointer");
        elem_ty = vt.elem;
        base_addr = bv.op;
    }
    const et = c.tt.get(elem_ty);
    if (et.kind == .void_ or !et.complete or et.size == 0) return fail(c, e.line, e.col, "cannot index pointer to incomplete/void type");
    const idx = try genExpr(c, idx_expr);
    if (is_array) {
        try emitBoundsCheck(c, idx, arr_len, e.line, e.col);
    }
    const off = try scaledOffset(c, idx, et.size, e.line, e.col);
    const addr = if (off == .imm and off.imm == 0) base_addr else blk: {
        const dst = try c.newReg();
        try c.emitIns(.{ .bin = .{ .dst = dst, .kind = .add, .a = base_addr, .b = off, .ty = .{ .bits = 64, .signed = false } } });
        break :blk @as(Operand, .{ .reg = dst });
    };
    return .{ .mem = .{ .ty = elem_ty, .addr = addr } };
}

fn genAssign(c: *Compiler, e: *ast.Expr, op: ast.AssignOp, lhs: *ast.Expr, rhs: *ast.Expr) Error!Value {
    const p = try genPlace(c, lhs);
    const lhs_ty = placeType(c, p);
    const lt = c.tt.get(lhs_ty);
    if (lt.kind == .array) return fail(c, e.line, e.col, "arrays are not assignable");
    if (lt.kind == .void_) return fail(c, e.line, e.col, "cannot assign to void");
    if (op == .assign) {
        if (lt.kind == .struct_) {
            // Struct copy: rhs must be an lvalue of the same struct type.
            if (!isPlaceSyntax(rhs)) return fail(c, e.line, e.col, "struct assignment requires a struct lvalue");
            const rp = try genPlace(c, rhs);
            if (placeType(c, rp) != lhs_ty) return fail(c, e.line, e.col, "struct assignment type mismatch");
            const da = try placeAddr(c, p, e.line, e.col);
            const sa = try placeAddr(c, rp, e.line, e.col);
            try emitMemCopy(c, da, sa, lt.size);
            return intVal(c, lhs_ty, .{ .imm = 0 });
        }
        const rv = try genExpr(c, rhs);
        if (c.tt.get(rv.ty).kind == .struct_) return fail(c, e.line, e.col, "struct value cannot be assigned here");
        const conv = try convertValue(c, rv, lhs_ty, false, e.line, e.col);
        switch (p) {
            .vreg => |v| try c.emitIns(.{ .copy = .{ .dst = v.reg, .src = conv.op } }),
            .mem => |m| try storeToAddr(c, m.addr, conv.op, m.ty),
        }
        return conv;
    }
    if (!(lt.kind == .int_ or lt.kind == .ptr)) return fail(c, e.line, e.col, "compound assignment requires an integer or pointer");
    const old = try loadPlace(c, p, e.line, e.col);
    const rv = try genExpr(c, rhs);
    const bop: ast.BinOp = switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .shl => .shl,
        .shr => .shr,
        .and_ => .bit_and,
        .or_ => .bit_or,
        .xor_ => .bit_xor,
        .assign => unreachable,
    };
    const nv = try applyBinary(c, bop, old, rv, e.line, e.col);
    if (nv.ty != lhs_ty) {
        // e.g., i32 += literal picks i32; pointer += integer keeps pointer type.
        const conv2 = try convertValue(c, nv, lhs_ty, false, e.line, e.col);
        switch (p) {
            .vreg => |v| try c.emitIns(.{ .copy = .{ .dst = v.reg, .src = conv2.op } }),
            .mem => |m| try storeToAddr(c, m.addr, conv2.op, m.ty),
        }
        return conv2;
    }
    switch (p) {
        .vreg => |v| try c.emitIns(.{ .copy = .{ .dst = v.reg, .src = nv.op } }),
        .mem => |m| try storeToAddr(c, m.addr, nv.op, m.ty),
    }
    return nv;
}

fn genCall(c: *Compiler, name: []const u8, args: []*ast.Expr, line: u32, col: u32) Error!Value {
    if (util.eql(name, "__syscall")) {
        if (args.len != 7) return fail(c, line, col, "__syscall expects exactly 7 arguments");
        var ops: [7]Operand = undefined;
        for (args, 0..) |a, i| {
            const v = try genExpr(c, a);
            const t = c.tt.get(v.ty);
            if (t.kind == .bool_) return fail(c, a.line, a.col, "__syscall arguments must be integers or pointers");
            if (!(t.kind == .int_ or t.kind == .ptr)) return fail(c, a.line, a.col, "__syscall arguments must be integers or pointers");
            ops[i] = v.op;
        }
        const dst = try c.newReg();
        try c.emitIns(.{ .syscall = .{ .dst = dst, .args = ops } });
        return intVal(c, c.tt.t_i64, .{ .reg = dst });
    }
    const idx = c.funcs.get(name) orelse return fail(c, line, col, "call to unknown function");
    const fi = &c.func_infos.items[idx];
    if (fi.body == null) return fail(c, line, col, "call to function that is declared but never defined");
    if (args.len != fi.params.len) return fail(c, line, col, "wrong number of arguments");
    var ops = c.alloc.alloc(Operand, args.len) catch return error.OutOfMemory;
    for (args, 0..) |a, i| {
        const v = try genExpr(c, a);
        const cv = try convertValue(c, v, fi.params[i].ty, false, a.line, a.col);
        ops[i] = cv.op;
    }
    if (c.tt.isVoid(fi.ret)) {
        try c.emitIns(.{ .call = .{ .dst = null, .func = idx, .args = ops } });
        return intVal(c, c.tt.t_void, .{ .imm = 0 });
    }
    const dst = try c.newReg();
    try c.emitIns(.{ .call = .{ .dst = dst, .func = idx, .args = ops } });
    return intVal(c, fi.ret, .{ .reg = dst });
}

// ---- Local initialization --------------------------------------------------

fn initIsStringForU8Array(c: *Compiler, ty: TypeId, init: *ast.Init) bool {
    const t = c.tt.get(ty);
    if (t.kind != .array) return false;
    const et = c.tt.get(t.elem);
    if (!(et.kind == .int_ and et.bits == 8 and !et.signed)) return false;
    return switch (init.*) {
        .expr => |e| e.kind == .str_lit,
        else => false,
    };
}

fn genLocalInitAt(c: *Compiler, ty: TypeId, addr: Operand, init: ?*ast.Init, line: u32, col: u32) Error!void {
    const t = c.tt.get(ty);
    // First zero the whole object for aggregate/list/absent initializers.
    if (init == null) {
        try emitMemZero(c, addr, t.size);
        return;
    }
    const ini = init.?;
    switch (ini.*) {
        .list => |items| {
            switch (t.kind) {
                .array => {
                    try emitMemZero(c, addr, t.size);
                    if (items.len > t.len) return fail(c, line, col, "too many elements in initializer");
                    const et = c.tt.get(t.elem);
                    for (items, 0..) |it, i| {
                        const off: i64 = @intCast(@as(u64, @intCast(i)) * et.size);
                        const a = try addrOffset(c, addr, off, line, col);
                        try genLocalInitAt(c, t.elem, a, it, line, col);
                    }
                },
                .struct_ => {
                    try emitMemZero(c, addr, t.size);
                    const fields = c.tt.fields(ty);
                    if (items.len > fields.len) return fail(c, line, col, "too many fields in initializer");
                    for (items, 0..) |it, i| {
                        const a = try addrOffset(c, addr, @intCast(fields[i].offset), line, col);
                        try genLocalInitAt(c, fields[i].ty, a, it, line, col);
                    }
                },
                else => {
                    if (items.len != 1) return fail(c, line, col, "scalar initializer list must contain exactly one value");
                    try genLocalInitAt(c, ty, addr, items[0], line, col);
                },
            }
        },
        .expr => |expr| {
            switch (t.kind) {
                .array => {
                    if (expr.kind == .str_lit) {
                        const et = c.tt.get(t.elem);
                        if (!(et.kind == .int_ and et.bits == 8 and !et.signed)) return fail(c, expr.line, expr.col, "string literal can only initialize a u8 array");
                        const s = expr.kind.str_lit;
                        if (s.len + 1 > t.len) return fail(c, expr.line, expr.col, "string literal does not fit array");
                        try emitMemZero(c, addr, t.size);
                        var off: u64 = 0;
                        while (off < s.len) : (off += 1) {
                            const a = try addrOffset(c, addr, @intCast(off), line, col);
                            try storeToAddr(c, a, .{ .imm = s[@intCast(off)] }, c.tt.t_u8);
                        }
                    } else return fail(c, expr.line, expr.col, "array initializer must be a string literal or { ... } list");
                },
                .struct_ => {
                    if (!isPlaceSyntax(expr)) return fail(c, expr.line, expr.col, "struct initializer must be a struct lvalue or { ... } list");
                    const rp = try genPlace(c, expr);
                    if (placeType(c, rp) != ty) return fail(c, expr.line, expr.col, "struct initializer type mismatch");
                    const sa = try placeAddr(c, rp, expr.line, expr.col);
                    try emitMemCopy(c, addr, sa, t.size);
                },
                .bool_, .int_, .ptr => {
                    const v = try genExpr(c, expr);
                    const cv = try convertValue(c, v, ty, false, expr.line, expr.col);
                    try storeToAddr(c, addr, cv.op, ty);
                },
                else => return fail(c, expr.line, expr.col, "cannot initialize this type"),
            }
        },
    }
}

fn genDecl(c: *Compiler, d: *const ast.DeclStmt) Error!void {
    const base = try c.resolveTypeSyntax(d.ty);
    for (d.vars) |v| {
        const ty = try c.resolveArrayType(base, v.dims, v.line, v.col);
        const t = c.tt.get(ty);
        if (t.kind == .void_) return fail(c, v.line, v.col, "variable cannot have type void");
        if (!t.complete) return fail(c, v.line, v.col, "variable has incomplete type");
        if (t.size == 0) return fail(c, v.line, v.col, "variable cannot have zero size");
        const fg = &c.fg.?;
        const taken = fg.addr_taken.contains(v.name);
        const can_reg = !taken and c.tt.isScalar(ty);
        // Check whether the name already exists in the current scope.
        const cur_scope = &fg.scopes.items[fg.scopes.items.len - 1];
        if (cur_scope.map.contains(v.name)) return fail(c, v.line, v.col, "duplicate local variable name");
        var list_scalar: ?*ast.Init = v.init;
        if (v.init) |ini| {
            if (ini.* == .list and c.tt.isScalar(ty)) {
                // Allow { expr } for scalar locals; handled by genLocalInitAt on slots,
                // and by unwrapping for register variables.
                if (ini.list.len != 1) return fail(c, v.line, v.col, "scalar initializer list must contain one value");
                list_scalar = ini.list[0];
            }
        }
        if (can_reg) {
            const reg = try c.newReg();
            if (list_scalar) |ini| {
                if (ini.* == .list) return fail(c, v.line, v.col, "invalid scalar initializer");
                const ev = try genExpr(c, ini.expr);
                const cv = try convertValue(c, ev, ty, false, v.line, v.col);
                if (cv.op == .imm) {
                    try c.emitIns(.{ .imm = .{ .dst = reg, .val = cv.op.imm } });
                } else {
                    try c.emitIns(.{ .copy = .{ .dst = reg, .src = cv.op } });
                }
            } else {
                try c.emitIns(.{ .imm = .{ .dst = reg, .val = 0 } });
            }
            try c.addLocal(v.name, .{ .vreg = .{ .ty = ty, .reg = reg } }, v.line, v.col);
        } else {
            if (t.size > max_local_size) return fail(c, v.line, v.col, "local object is too large (max 4096 bytes; use alloc())");
            const slot = try allocSlot(c, t.size, t.algn, v.line, v.col);
            const addr = try slotAddr(c, slot);
            try genLocalInitAt(c, ty, addr, v.init, v.line, v.col);
            try c.addLocal(v.name, .{ .slot = .{ .ty = ty, .slot = slot } }, v.line, v.col);
        }
    }
}

// ---- Address-taken analysis ------------------------------------------------

fn markAddrTakenExpr(c: *Compiler, e: *ast.Expr) Error!void {
    switch (e.kind) {
        .ident => |name| {
            c.fg.?.addr_taken.put(name, {}) catch return error.OutOfMemory;
        },
        .unary => |u| try markAddrTakenExpr(c, u.operand),
        .postfix => |p| try markAddrTakenExpr(c, p.operand),
        .binary => |b| {
            try markAddrTakenExpr(c, b.lhs);
            try markAddrTakenExpr(c, b.rhs);
        },
        .assign => |a| {
            try markAddrTakenExpr(c, a.lhs);
            try markAddrTakenExpr(c, a.rhs);
        },
        .ternary => |t| {
            try markAddrTakenExpr(c, t.cond);
            try markAddrTakenExpr(c, t.then_expr);
            try markAddrTakenExpr(c, t.else_expr);
        },
        .call => |cl| for (cl.args) |a| try markAddrTakenExpr(c, a),
        .index => |ix| {
            try markAddrTakenExpr(c, ix.base);
            try markAddrTakenExpr(c, ix.idx);
        },
        .member => |m| try markAddrTakenExpr(c, m.base),
        .cast => |cs| try markAddrTakenExpr(c, cs.operand),
        .sizeof_expr => |x| try markAddrTakenExpr(c, x),
        else => {},
    }
}

fn scanAddrTakenStmt(c: *Compiler, s: *ast.Stmt) Error!void {
    switch (s.kind) {
        .block => |stmts| for (stmts) |st| try scanAddrTakenStmt(c, st),
        .decl => |d| for (d.vars) |v| {
            if (v.init) |ini| try scanAddrTakenInit(c, ini);
            for (v.dims) |dm| try scanAddrTakenExprTop(c, dm);
        },
        .const_decl => |cd| try scanAddrTakenExprTop(c, cd.expr),
        .expr => |e| try scanAddrTakenExprTop(c, e),
        .if_ => |i| {
            try scanAddrTakenExprTop(c, i.cond);
            try scanAddrTakenStmt(c, i.then_br);
            if (i.else_br) |eb| try scanAddrTakenStmt(c, eb);
        },
        .while_ => |w| {
            try scanAddrTakenExprTop(c, w.cond);
            try scanAddrTakenStmt(c, w.body);
        },
        .for_ => |f| {
            if (f.init) |ini| switch (ini) {
                .decl => |d| for (d.vars) |v| {
                    if (v.init) |x| try scanAddrTakenInit(c, x);
                },
                .expr => |e| try scanAddrTakenExprTop(c, e),
            };
            if (f.cond) |e| try scanAddrTakenExprTop(c, e);
            if (f.post) |e| try scanAddrTakenExprTop(c, e);
            try scanAddrTakenStmt(c, f.body);
        },
        .return_ => |e| if (e) |x| try scanAddrTakenExprTop(c, x),
        else => {},
    }
}

fn scanAddrTakenInit(c: *Compiler, ini: *ast.Init) Error!void {
    switch (ini.*) {
        .expr => |e| try scanAddrTakenExprTop(c, e),
        .list => |items| for (items) |it| try scanAddrTakenInit(c, it),
    }
}

fn scanAddrTakenExprTop(c: *Compiler, e: *ast.Expr) Error!void {
    switch (e.kind) {
        .unary => |u| {
            if (u.op == .addr) {
                try markAddrTakenExpr(c, u.operand);
            }
            try scanAddrTakenExprTop(c, u.operand);
        },
        .postfix => |p| try scanAddrTakenExprTop(c, p.operand),
        .binary => |b| {
            try scanAddrTakenExprTop(c, b.lhs);
            try scanAddrTakenExprTop(c, b.rhs);
        },
        .assign => |a| {
            try scanAddrTakenExprTop(c, a.lhs);
            try scanAddrTakenExprTop(c, a.rhs);
        },
        .ternary => |t| {
            try scanAddrTakenExprTop(c, t.cond);
            try scanAddrTakenExprTop(c, t.then_expr);
            try scanAddrTakenExprTop(c, t.else_expr);
        },
        .call => |cl| for (cl.args) |a| try scanAddrTakenExprTop(c, a),
        .index => |ix| {
            try scanAddrTakenExprTop(c, ix.base);
            try scanAddrTakenExprTop(c, ix.idx);
        },
        .member => |m| try scanAddrTakenExprTop(c, m.base),
        .cast => |cs| try scanAddrTakenExprTop(c, cs.operand),
        else => {},
    }
}

// ---- Statement generation --------------------------------------------------

fn stmtAlwaysReturns(s: *ast.Stmt) bool {
    return switch (s.kind) {
        .return_ => true,
        .block => |stmts| blk: {
            for (stmts) |st| {
                if (stmtAlwaysReturns(st)) break :blk true;
            }
            break :blk false;
        },
        .if_ => |i| stmtAlwaysReturns(i.then_br) and i.else_br != null and stmtAlwaysReturns(i.else_br.?),
        else => false,
    };
}
fn bodyAlwaysReturns(stmts: []*ast.Stmt) bool {
    for (stmts) |s| {
        if (stmtAlwaysReturns(s)) return true;
    }
    return false;
}

fn genStmt(c: *Compiler, s: *ast.Stmt) Error!void {
    if (c.hasTerm()) {
        const nb = try c.newBlock();
        c.switchBlock(nb);
    }
    switch (s.kind) {
        .block => |stmts| {
            try c.pushScope();
            for (stmts) |st| try genStmt(c, st);
            c.popScope();
        },
        .decl => |d| try genDecl(c, &d),
        .const_decl => |cd| {
            const val = try c.evalConstExpr(cd.expr);
            try c.addLocal(cd.name, .{ .const_val = .{ .val = val } }, s.line, s.col);
        },
        .expr => |e| {
            _ = try genExpr(c, e);
        },
        .empty => {},
        .if_ => |i| {
            const cond = try requireBool(c, try genExpr(c, i.cond), s.line, s.col);
            const then_bb = try c.newBlock();
            const join_bb = try c.newBlock();
            const else_bb = if (i.else_br != null) try c.newBlock() else join_bb;
            try c.setTerm(.{ .br = .{ .cond = cond.op, .then_bb = then_bb, .else_bb = else_bb } });
            c.switchBlock(then_bb);
            try genStmt(c, i.then_br);
            if (!c.hasTerm()) try c.setTerm(.{ .jmp = join_bb });
            if (i.else_br) |eb| {
                c.switchBlock(else_bb);
                try genStmt(c, eb);
                if (!c.hasTerm()) try c.setTerm(.{ .jmp = join_bb });
            }
            c.switchBlock(join_bb);
        },
        .while_ => |w| {
            const cond_bb = try c.newBlock();
            const body_bb = try c.newBlock();
            const exit_bb = try c.newBlock();
            try c.setTerm(.{ .jmp = cond_bb });
            c.switchBlock(cond_bb);
            const cond = try requireBool(c, try genExpr(c, w.cond), s.line, s.col);
            try c.setTerm(.{ .br = .{ .cond = cond.op, .then_bb = body_bb, .else_bb = exit_bb } });
            c.switchBlock(body_bb);
            try c.fg.?.loops.append(c.alloc, .{ .break_bb = exit_bb, .continue_bb = cond_bb });
            try genStmt(c, w.body);
            _ = c.fg.?.loops.pop();
            if (!c.hasTerm()) try c.setTerm(.{ .jmp = cond_bb });
            c.switchBlock(exit_bb);
        },
        .for_ => |f| {
            try c.pushScope();
            if (f.init) |ini| switch (ini) {
                .decl => |d| try genDecl(c, &d),
                .expr => |e| {
                    _ = try genExpr(c, e);
                },
            };
            const cond_bb = try c.newBlock();
            const body_bb = try c.newBlock();
            const post_bb = try c.newBlock();
            const exit_bb = try c.newBlock();
            try c.setTerm(.{ .jmp = cond_bb });
            c.switchBlock(cond_bb);
            var cond: Value = undefined;
            if (f.cond) |ce| {
                cond = try requireBool(c, try genExpr(c, ce), s.line, s.col);
            } else {
                cond = boolVal(c, .{ .imm = 1 });
            }
            try c.setTerm(.{ .br = .{ .cond = cond.op, .then_bb = body_bb, .else_bb = exit_bb } });
            c.switchBlock(body_bb);
            try c.fg.?.loops.append(c.alloc, .{ .break_bb = exit_bb, .continue_bb = post_bb });
            try genStmt(c, f.body);
            _ = c.fg.?.loops.pop();
            if (!c.hasTerm()) try c.setTerm(.{ .jmp = post_bb });
            c.switchBlock(post_bb);
            if (f.post) |pe| {
                _ = try genExpr(c, pe);
            }
            try c.setTerm(.{ .jmp = cond_bb });
            c.switchBlock(exit_bb);
            c.popScope();
        },
        .return_ => |rexpr| {
            const fg = &c.fg.?;
            const rt = c.tt.get(fg.ret_ty);
            if (rt.kind == .void_) {
                if (rexpr != null) return fail(c, s.line, s.col, "void function cannot return a value");
                try c.setTerm(.{ .ret = null });
            } else {
                const re = rexpr orelse return fail(c, s.line, s.col, "non-void function must return a value");
                const v = try genExpr(c, re);
                const cv = try convertValue(c, v, fg.ret_ty, false, re.line, re.col);
                try c.setTerm(.{ .ret = cv.op });
            }
        },
        .break_ => {
            const loops = c.fg.?.loops.items;
            if (loops.len == 0) return fail(c, s.line, s.col, "break outside loop");
            try c.setTerm(.{ .jmp = loops[loops.len - 1].break_bb });
        },
        .continue_ => {
            const loops = c.fg.?.loops.items;
            if (loops.len == 0) return fail(c, s.line, s.col, "continue outside loop");
            try c.setTerm(.{ .jmp = loops[loops.len - 1].continue_bb });
        },
    }
}

fn genFunction(c: *Compiler, fi: *C.FuncInfo, body: []*ast.Stmt) Error!void {
    const rt = c.tt.get(fi.ret);
    if (rt.kind != .void_ and !bodyAlwaysReturns(body)) {
        return fail(c, fi.line, fi.col, "non-void function may reach the end without a return");
    }
    const fp = &c.ir_funcs.items[fi.ir_index];
    fp.ret = if (rt.kind == .void_) null else c.tyInfo(fi.ret);
    fp.nparams = @intCast(fi.params.len);
    c.fg = .{
        .info = fi,
        .func = fp,
        .addr_taken = std.StringHashMap(void).init(c.alloc),
        .ret_ty = fi.ret,
    };
    defer c.fg = null;
    const entry = try c.newBlock();
    c.switchBlock(entry);
    try c.pushScope();
    // Pre-scan for address-taken locals.
    for (body) |st| try scanAddrTakenStmt(c, st);
    // Parameters.
    var param_regs = c.alloc.alloc(Reg, fi.params.len) catch return error.OutOfMemory;
    for (fi.params, 0..) |p, i| {
        const reg = try c.newReg();
        param_regs[i] = reg;
        try c.emitIns(.{ .param = .{ .dst = reg, .index = @intCast(i) } });
        const pt = c.tt.get(p.ty);
        if (c.fg.?.addr_taken.contains(p.name)) {
            const slot = try allocSlot(c, pt.size, pt.algn, fi.line, fi.col);
            const addr = try slotAddr(c, slot);
            try storeToAddr(c, addr, .{ .reg = reg }, p.ty);
            try c.addLocal(p.name, .{ .slot = .{ .ty = p.ty, .slot = slot } }, fi.line, fi.col);
        } else {
            try c.addLocal(p.name, .{ .vreg = .{ .ty = p.ty, .reg = reg } }, fi.line, fi.col);
        }
    }
    fp.param_regs = param_regs;
    for (body) |st| try genStmt(c, st);
    if (!c.hasTerm()) {
        if (rt.kind == .void_) {
            try c.setTerm(.{ .ret = null });
        } else {
            try c.setTerm(.{ .ret = .{ .imm = 0 } });
        }
    }
    c.popScope();
}

fn genStart(c: *Compiler, main_idx: u32) Error!void {
    const start_idx: u32 = @intCast(c.ir_funcs.items.len);
    c.ir_funcs.append(c.alloc, .{ .name = "_start", .ret = null, .nparams = 2 }) catch return error.OutOfMemory;
    const fp = &c.ir_funcs.items[start_idx];
    c.fg = .{
        .info = undefined,
        .func = fp,
        .addr_taken = std.StringHashMap(void).init(c.alloc),
        .ret_ty = c.tt.t_void,
    };
    defer c.fg = null;
    const entry = try c.newBlock();
    c.switchBlock(entry);
    const argc = try c.newReg();
    try c.emitIns(.{ .param = .{ .dst = argc, .index = 0 } });
    const argv = try c.newReg();
    try c.emitIns(.{ .param = .{ .dst = argv, .index = 1 } });
    const ret = try c.newReg();
    const args = c.alloc.alloc(Operand, 2) catch return error.OutOfMemory;
    args[0] = .{ .reg = argc };
    args[1] = .{ .reg = argv };
    try c.emitIns(.{ .call = .{ .dst = ret, .func = main_idx, .args = args } });
    const sys_args: [7]Operand = .{ .{ .imm = 2 }, .{ .reg = ret }, .{ .imm = 0 }, .{ .imm = 0 }, .{ .imm = 0 }, .{ .imm = 0 }, .{ .imm = 0 } };
    try c.emitIns(.{ .syscall = .{ .dst = null, .args = sys_args } });
    try c.setTerm(.{ .ret = null });
}

pub fn generateAll(c: *Compiler) Error!C.CompileOutput {
    // Validate main.
    const main_idx = c.funcs.get("main") orelse {
        c.diag.errorNoPos("missing 'main' function");
        return error.CompileFailed;
    };
    const mfi = &c.func_infos.items[main_idx];
    if (mfi.is_runtime) {
        c.diag.errorNoPos("'main' must be defined by the user program");
        return error.CompileFailed;
    }
    const want_argv = try ptrTo(c, try ptrTo(c, c.tt.t_u8));
    if (mfi.ret != c.tt.t_i64 or mfi.params.len != 2 or mfi.params[0].ty != c.tt.t_i64 or mfi.params[1].ty != want_argv) {
        c.diag.errorAt(mfi.line, mfi.col, "main must have signature: i64 main(i64 argc, u8** argv)");
        return error.CompileFailed;
    }
    // Pre-create IR functions.
    for (c.func_infos.items, 0..) |fi, i| {
        c.ir_funcs.append(c.alloc, .{
            .name = fi.name,
            .ret = if (c.tt.isVoid(fi.ret)) null else c.tyInfo(fi.ret),
            .nparams = @intCast(fi.params.len),
        }) catch return error.OutOfMemory;
        c.func_infos.items[i].ir_index = @intCast(i);
    }
    for (c.func_infos.items) |*fi| {
        if (fi.defined) {
            if (fi.body) |b| try genFunction(c, fi, b);
        }
    }
    try genStart(c, main_idx);
    const entry_idx: u32 = @intCast(c.ir_funcs.items.len - 1);
    // Any prototype that is never defined is only an error if called; calls are
    // checked during generation.  Unused prototypes are harmless.
    return .{
        .funcs = c.ir_funcs.items,
        .data = c.data.items,
        .main_index = main_idx,
        .start_index = entry_idx,
        .tt = &c.tt,
    };
}
