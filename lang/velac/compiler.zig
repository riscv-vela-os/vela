//! VelaLang semantic analysis and IR generation.
const std = @import("std");
const util = @import("util.zig");
const diag_mod = @import("diag.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const ast = @import("ast.zig");
const types_mod = @import("types.zig");
const ir = @import("ir.zig");

const Allocator = util.Allocator;
const Error = util.Error;
const Diag = diag_mod.Diag;
const TypeId = types_mod.TypeId;
const Type = types_mod.Type;
const TypeTable = types_mod.TypeTable;
const Reg = ir.Reg;
const Operand = ir.Operand;
const TyInfo = ir.TyInfo;

pub const max_params = 8;
const max_object_size: u64 = 16 * 1024 * 1024;

pub const ConstKind = enum { int, bool };
pub const ConstVal = struct {
    kind: ConstKind,
    bits: u64,
    unsigned: bool = false,
};

pub const ConstState = enum { pending, evaluating, done };

pub const GlobalInfo = struct {
    ty: TypeId,
    data_id: u32,
};

pub const PendingGlobal = struct {
    name: []const u8,
    ty: TypeId,
    init: ?*ast.Init,
    data_id: u32,
    line: u32,
    col: u32,
};

pub const ParamInfo = struct {
    name: []const u8,
    ty: TypeId,
};

pub const FuncInfo = struct {
    name: []const u8,
    ret: TypeId,
    params: []ParamInfo,
    body: ?[]*ast.Stmt = null,
    is_runtime: bool = false,
    defined: bool = false,
    ir_index: u32 = 0,
    line: u32 = 0,
    col: u32 = 0,
};

pub const ConstDeclEntry = struct {
    expr: *ast.Expr,
    state: ConstState = .pending,
    val: ConstVal = .{ .kind = .int, .bits = 0 },
    line: u32,
    col: u32,
};

pub const LocalEntry = union(enum) {
    vreg: struct { ty: TypeId, reg: Reg },
    slot: struct { ty: TypeId, slot: u32 },
    const_val: struct { val: ConstVal },
};

pub const Scope = struct {
    map: std.StringHashMap(LocalEntry),
};

pub const LoopCtx = struct {
    break_bb: u32,
    continue_bb: u32,
};

pub const Value = struct {
    ty: TypeId,
    op: Operand,
};

pub const Place = union(enum) {
    vreg: struct { ty: TypeId, reg: Reg },
    mem: struct { ty: TypeId, addr: Operand },
};

pub const FuncGen = struct {
    info: *FuncInfo,
    func: *ir.Func,
    cur_block: u32 = 0,
    scopes: std.ArrayList(Scope) = .empty,
    loops: std.ArrayList(LoopCtx) = .empty,
    addr_taken: std.StringHashMap(void),
    ret_ty: TypeId,
};

pub const CompileOutput = struct {
    funcs: []ir.Func,
    data: []ir.DataObj,
    main_index: u32,
    start_index: u32,
    tt: *const TypeTable,
};

pub const Compiler = struct {
    alloc: Allocator,
    diag: *Diag,
    tt: TypeTable,
    const_decls: std.StringHashMap(ConstDeclEntry),
    consts_cache: std.StringHashMap(ConstVal),
    globals: std.StringHashMap(GlobalInfo),
    funcs: std.StringHashMap(u32),
    func_infos: std.ArrayList(FuncInfo) = .empty,
    pending_globals: std.ArrayList(PendingGlobal) = .empty,
    data: std.ArrayList(ir.DataObj) = .empty,
    ir_funcs: std.ArrayList(ir.Func) = .empty,
    string_cache: std.StringHashMap(u32),
    // per-function gen state
    fg: ?FuncGen = null,
    cur_user_main: u32 = 0,

    pub fn failAt(self: *Compiler, line: u32, col: u32, msg: []const u8) Error {
        self.diag.errorAt(line, col, msg);
        return error.CompileFailed;
    }

    pub fn newReg(self: *Compiler) Error!Reg {
        const f = self.fg.?.func;
        if (f.nregs >= 0x3fff_ffff) return self.failAt(0, 0, "too many temporaries in function");
        const r = f.nregs;
        f.nregs += 1;
        return r;
    }
    pub fn newBlock(self: *Compiler) Error!u32 {
        const f = self.fg.?.func;
        const id: u32 = @intCast(f.blocks.items.len);
        if (id >= 0x3fff_ffff) return self.failAt(0, 0, "too many basic blocks in function");
        f.blocks.append(self.alloc, .{}) catch return error.OutOfMemory;
        return id;
    }
    pub fn emitIns(self: *Compiler, ins: ir.Ins) Error!void {
        const fg = &self.fg.?;
        var blk = &fg.func.blocks.items[fg.cur_block];
        if (blk.term != null) {
            const nb = try self.newBlock();
            fg.cur_block = nb;
            blk = &fg.func.blocks.items[nb];
        }
        blk.ins.append(self.alloc, ins) catch return error.OutOfMemory;
    }
    pub fn setTerm(self: *Compiler, term: ir.Term) Error!void {
        const fg = &self.fg.?;
        const blk = &fg.func.blocks.items[fg.cur_block];
        if (blk.term != null) return self.failAt(0, 0, "internal error: block already terminated");
        blk.term = term;
    }
    pub fn hasTerm(self: *Compiler) bool {
        const fg = &self.fg.?;
        return fg.func.blocks.items[fg.cur_block].term != null;
    }
    pub fn switchBlock(self: *Compiler, bb: u32) void {
        self.fg.?.cur_block = bb;
    }

    pub fn pushScope(self: *Compiler) Error!void {
        const fg = &self.fg.?;
        fg.scopes.append(self.alloc, .{ .map = std.StringHashMap(LocalEntry).init(self.alloc) }) catch return error.OutOfMemory;
    }
    pub fn popScope(self: *Compiler) void {
        const fg = &self.fg.?;
        if (fg.scopes.items.len > 0) fg.scopes.items.len -= 1;
    }
    pub fn addLocal(self: *Compiler, name: []const u8, entry: LocalEntry, line: u32, col: u32) Error!void {
        const fg = &self.fg.?;
        const scope = &fg.scopes.items[fg.scopes.items.len - 1];
        if (scope.map.contains(name)) return self.failAt(line, col, "duplicate local variable name");
        scope.map.put(name, entry) catch return error.OutOfMemory;
    }
    pub fn lookupLocal(self: *Compiler, name: []const u8) ?LocalEntry {
        const fg = &self.fg.?;
        var i = fg.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (fg.scopes.items[i].map.get(name)) |e| return e;
        }
        return null;
    }

    // ---- Type helpers ------------------------------------------------------

    pub fn primType(self: *Compiler, p: ast.PrimKind) TypeId {
        return switch (p) {
            .void_ => self.tt.t_void,
            .bool_ => self.tt.t_bool,
            .i8 => self.tt.t_i8,
            .i16 => self.tt.t_i16,
            .i32 => self.tt.t_i32,
            .i64 => self.tt.t_i64,
            .u8 => self.tt.t_u8,
            .u16 => self.tt.t_u16,
            .u32 => self.tt.t_u32,
            .u64 => self.tt.t_u64,
            .isize => self.tt.t_i64,
            .usize => self.tt.t_u64,
        };
    }

    pub fn resolveTypeSyntax(self: *Compiler, ts: ast.TypeSyntax) Error!TypeId {
        var ty: TypeId = undefined;
        switch (ts.base) {
            .primitive => |p| ty = self.primType(p),
            .named => |name| {
                ty = self.tt.by_name.get(name) orelse return self.failAt(ts.line, ts.col, "unknown struct type");
            },
        }
        var i: u32 = 0;
        while (i < ts.ptrs) : (i += 1) {
            ty = self.tt.internPtr(ty) catch return error.OutOfMemory;
        }
        return ty;
    }

    pub fn resolveArrayType(self: *Compiler, base_ty: TypeId, dims: []*ast.Expr, line: u32, col: u32) Error!TypeId {
        _ = line;
        _ = col;
        var ty = base_ty;
        var i = dims.len;
        while (i > 0) {
            i -= 1;
            const n = try self.evalConstArrayLen(dims[i]);
            const arr = self.tt.internArray(ty, n) catch return error.OutOfMemory;
            ty = arr orelse return self.failAt(dims[i].line, dims[i].col, "invalid array size or element type");
        }
        return ty;
    }

    pub fn resolveDeclaredType(self: *Compiler, ts: ast.TypeSyntax, dims: []*ast.Expr) Error!TypeId {
        const base = try self.resolveTypeSyntax(ts);
        return self.resolveArrayType(base, dims, ts.line, ts.col);
    }

    pub fn tyInfo(self: *Compiler, ty: TypeId) TyInfo {
        const t = self.tt.get(ty);
        return switch (t.kind) {
            .bool_ => .{ .bits = 8, .signed = false },
            .int_ => .{ .bits = @intCast(t.bits), .signed = t.signed },
            .ptr => .{ .bits = 64, .signed = false },
            else => .{ .bits = 64, .signed = false },
        };
    }

    pub fn intBits(self: *Compiler, ty: TypeId) u16 {
        const t = self.tt.get(ty);
        return switch (t.kind) {
            .bool_ => 8,
            .int_ => t.bits,
            else => 64,
        };
    }

    pub fn isSignedTy(self: *Compiler, ty: TypeId) bool {
        const t = self.tt.get(ty);
        return t.kind == .int_ and t.signed;
    }

    // ---- Const evaluation --------------------------------------------------

    pub fn normalizeBits(v: u64, bits: u16, signed: bool) u64 {
        if (bits >= 64) return v;
        const mask: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
        const x = v & mask;
        if (signed and (x & (@as(u64, 1) << @intCast(bits - 1))) != 0) {
            return x | ~mask;
        }
        return x;
    }

    pub fn constInt(v: u64, unsigned: bool) ConstVal {
        return .{ .kind = .int, .bits = v, .unsigned = unsigned };
    }
    pub fn constBool(b: bool) ConstVal {
        return .{ .kind = .bool, .bits = if (b) 1 else 0 };
    }

    pub fn constFromLiteral(v: u64) ConstVal {
        return .{ .kind = .int, .bits = v, .unsigned = v > @as(u64, std.math.maxInt(i64)) };
    }

    pub fn evalConstArrayLen(self: *Compiler, expr: *ast.Expr) Error!u64 {
        const cv = try self.evalConstExpr(expr);
        if (cv.kind != .int) return self.failAt(expr.line, expr.col, "array size must be an integer constant");
        const signed_neg = (!cv.unsigned) and (@as(i64, @bitCast(cv.bits)) < 0);
        if (signed_neg or cv.bits == 0) return self.failAt(expr.line, expr.col, "array size must be positive");
        if (cv.bits > (1 << 30)) return self.failAt(expr.line, expr.col, "array size is too large");
        return cv.bits;
    }

    pub fn lookupGlobalConstPointer(self: *Compiler, name: []const u8, line: u32, col: u32) Error!*ConstDeclEntry {
        const p = self.const_decls.getPtr(name) orelse return self.failAt(line, col, "unknown constant");
        if (p.state == .done) return p;
        if (p.state == .evaluating) return self.failAt(line, col, "recursive constant definition");
        p.state = .evaluating;
        const val = try self.evalConstExpr(p.expr);
        p.val = val;
        p.state = .done;
        return p;
    }

    pub fn evalConstIdent(self: *Compiler, name: []const u8, line: u32, col: u32) Error!ConstVal {
        if (self.fg) |*fg| {
            _ = fg;
            var i = self.fg.?.scopes.items.len;
            while (i > 0) {
                i -= 1;
                if (self.fg.?.scopes.items[i].map.get(name)) |e| {
                    switch (e) {
                        .const_val => |c| return c.val,
                        else => return self.failAt(line, col, "identifier is not a compile-time constant"),
                    }
                }
            }
        }
        const p = try self.lookupGlobalConstPointer(name, line, col);
        return p.val;
    }

    pub fn evalConstCast(self: *Compiler, dest: TypeId, v: ConstVal, line: u32, col: u32) Error!ConstVal {
        const t = self.tt.get(dest);
        switch (t.kind) {
            .bool_ => return constBool(v.bits != 0),
            .int_ => return .{ .kind = .int, .bits = normalizeBits(v.bits, t.bits, t.signed), .unsigned = !t.signed },
            else => return self.failAt(line, col, "invalid constant cast target"),
        }
    }

    pub fn evalConstExpr(self: *Compiler, expr: *ast.Expr) Error!ConstVal {
        switch (expr.kind) {
            .int_lit => |v| return constFromLiteral(v),
            .bool_lit => |b| return constBool(b),
            .null_lit => return self.failAt(expr.line, expr.col, "null is not an integer constant"),
            .str_lit => return self.failAt(expr.line, expr.col, "string literal is not an integer constant"),
            .ident => |name| return self.evalConstIdent(name, expr.line, expr.col),
            .unary => |u| {
                const v = try self.evalConstExpr(u.operand);
                switch (u.op) {
                    .neg => {
                        if (v.kind != .int) return self.failAt(expr.line, expr.col, "unary '-' requires an integer");
                        return .{ .kind = .int, .bits = 0 -% v.bits, .unsigned = v.unsigned };
                    },
                    .plus => return v,
                    .bitnot => {
                        if (v.kind != .int) return self.failAt(expr.line, expr.col, "unary '~' requires an integer");
                        return .{ .kind = .int, .bits = ~v.bits, .unsigned = v.unsigned };
                    },
                    .lognot => {
                        if (v.kind != .bool) return self.failAt(expr.line, expr.col, "unary '!' requires a bool");
                        return constBool(v.bits == 0);
                    },
                    else => return self.failAt(expr.line, expr.col, "operator not allowed in constant expression"),
                }
            },
            .binary => |b| {
                // Short-circuit logical operators.
                if (b.op == .log_and or b.op == .log_or) {
                    const l = try self.evalConstExpr(b.lhs);
                    if (l.kind != .bool) return self.failAt(expr.line, expr.col, "logical operator requires bool operands");
                    if (b.op == .log_and and l.bits == 0) return constBool(false);
                    if (b.op == .log_or and l.bits != 0) return constBool(true);
                    const r = try self.evalConstExpr(b.rhs);
                    if (r.kind != .bool) return self.failAt(expr.line, expr.col, "logical operator requires bool operands");
                    return constBool(r.bits != 0);
                }
                const l = try self.evalConstExpr(b.lhs);
                const r = try self.evalConstExpr(b.rhs);
                return self.evalConstBinary(b.op, l, r, expr.line, expr.col);
            },
            .ternary => |t| {
                const c = try self.evalConstExpr(t.cond);
                if (c.kind != .bool) return self.failAt(expr.line, expr.col, "ternary condition must be bool");
                const a = try self.evalConstExpr(t.then_expr);
                const b = try self.evalConstExpr(t.else_expr);
                if (a.kind != b.kind) return self.failAt(expr.line, expr.col, "ternary branches have different kinds");
                return if (c.bits != 0) a else b;
            },
            .cast => |c| {
                const ty = try self.resolveTypeSyntax(c.ty);
                const v = try self.evalConstExpr(c.operand);
                return self.evalConstCast(ty, v, expr.line, expr.col);
            },
            .sizeof_type => |ts| {
                const ty = try self.resolveTypeSyntax(ts);
                const t = self.tt.get(ty);
                if (!t.complete) return self.failAt(expr.line, expr.col, "sizeof incomplete type");
                if (t.kind == .void_) return self.failAt(expr.line, expr.col, "sizeof(void) is not allowed");
                return constInt(t.size, true);
            },
            .sizeof_expr => return self.failAt(expr.line, expr.col, "sizeof requires a parenthesized type: sizeof(Type)"),
            else => return self.failAt(expr.line, expr.col, "expression is not a compile-time constant"),
        }
    }

    pub fn evalConstBinary(self: *Compiler, op: ast.BinOp, l: ConstVal, r: ConstVal, line: u32, col: u32) Error!ConstVal {
        // Comparisons and logical operators are handled per operator below.
        switch (op) {
            .log_and, .log_or => unreachable,
            .eq, .ne, .lt, .gt, .le, .ge => {
                if (l.kind == .bool and r.kind == .bool) {
                    const a = l.bits != 0;
                    const b = r.bits != 0;
                    const res = switch (op) {
                        .eq => a == b,
                        .ne => a != b,
                        .lt => @intFromBool(a) < @intFromBool(b) and false,
                        .gt => false,
                        .le => false,
                        .ge => false,
                        else => false,
                    };
                    // Ordering comparisons on bool are not allowed.
                    if (op != .eq and op != .ne) return self.failAt(line, col, "ordering comparison requires integers");
                    return constBool(res);
                }
                if (l.kind != .int or r.kind != .int) return self.failAt(line, col, "comparison operands must have the same kind");
                const uns = l.unsigned or r.unsigned;
                var res = false;
                if (uns) {
                    const a = l.bits;
                    const b = r.bits;
                    res = switch (op) {
                        .eq => a == b,
                        .ne => a != b,
                        .lt => a < b,
                        .gt => a > b,
                        .le => a <= b,
                        .ge => a >= b,
                        else => false,
                    };
                } else {
                    const a: i64 = @bitCast(l.bits);
                    const b: i64 = @bitCast(r.bits);
                    res = switch (op) {
                        .eq => a == b,
                        .ne => a != b,
                        .lt => a < b,
                        .gt => a > b,
                        .le => a <= b,
                        .ge => a >= b,
                        else => false,
                    };
                }
                return constBool(res);
            },
            else => {},
        }
        if (l.kind != .int or r.kind != .int) return self.failAt(line, col, "operator requires integer operands");
        const uns = l.unsigned or r.unsigned;
        const a = l.bits;
        const b = r.bits;
        switch (op) {
            .add => return constInt(a +% b, uns),
            .sub => return constInt(a -% b, uns),
            .mul => return constInt(a *% b, uns),
            .div, .mod => {
                if (b == 0) return self.failAt(line, col, "division by zero in constant expression");
                if (uns) {
                    return constInt(if (op == .div) a / b else a % b, true);
                }
                const sa: i64 = @bitCast(a);
                const sb: i64 = @bitCast(b);
                if (sa == std.math.minInt(i64) and sb == -1) {
                    return constInt(if (op == .div) @as(u64, @bitCast(sa)) else 0, false);
                }
                const q = @divTrunc(sa, sb);
                const m = @rem(sa, sb);
                return constInt(@bitCast(if (op == .div) q else m), false);
            },
            .bit_and => return constInt(a & b, uns),
            .bit_or => return constInt(a | b, uns),
            .bit_xor => return constInt(a ^ b, uns),
            .shl => {
                if (b >= 64) return self.failAt(line, col, "constant shift count out of range");
                return constInt(a << @intCast(b), l.unsigned);
            },
            .shr => {
                if (b >= 64) return self.failAt(line, col, "constant shift count out of range");
                if (l.unsigned) return constInt(a >> @intCast(b), true);
                const sa: i64 = @bitCast(a);
                return constInt(@bitCast(sa >> @intCast(b)), false);
            },
            else => return self.failAt(line, col, "unsupported constant operator"),
        }
    }

    // ---- Program registration ---------------------------------------------

    pub fn nameTakenTop(self: *Compiler, name: []const u8) bool {
        return self.const_decls.contains(name) or self.globals.contains(name) or self.funcs.contains(name);
    }

    pub fn registerConstDecl(self: *Compiler, cd: ast.ConstDecl, is_runtime: bool) Error!void {
        _ = is_runtime;
        if (util.eql(cd.name, "__syscall") or (std.mem.startsWith(u8, cd.name, "__"))) {
            return self.failAt(cd.line, cd.col, "identifier prefix '__' is reserved");
        }
        if (self.const_decls.contains(cd.name)) return self.failAt(cd.line, cd.col, "duplicate constant name");
        self.const_decls.put(cd.name, .{ .expr = cd.expr, .line = cd.line, .col = cd.col }) catch return error.OutOfMemory;
    }

    pub fn registerStruct(self: *Compiler, sd: ast.StructDecl) Error!void {
        const id = self.tt.newStruct(sd.name) catch |e| switch (e) {
            error.CompileFailed => return self.failAt(sd.line, sd.col, "duplicate struct name"),
            else => return e,
        };
        _ = id;
        // Resolve fields; self-pointers are allowed, by-value incomplete fields are not.
        var fields: std.ArrayList(types_mod.Field) = .empty;
        var offset: u64 = 0;
        var algn: u64 = 1;
        for (sd.fields) |f| {
            const ft = try self.resolveDeclaredType(f.ty, f.dims);
            const tt = self.tt.get(ft);
            if (!tt.complete) return self.failAt(f.line, f.col, "field has incomplete type");
            if (tt.kind == .void_) return self.failAt(f.line, f.col, "field cannot have type void");
            if (tt.size == 0) return self.failAt(f.line, f.col, "field cannot have zero size");
            // Duplicate field check.
            for (fields.items) |prev| {
                if (util.eql(prev.name, f.name)) return self.failAt(f.line, f.col, "duplicate struct field");
            }
            offset = util.alignUp(offset, tt.algn);
            if (offset + tt.size > max_object_size) return self.failAt(f.line, f.col, "struct is too large");
            fields.append(self.alloc, .{ .name = f.name, .ty = ft, .offset = offset }) catch return error.OutOfMemory;
            offset += tt.size;
            if (tt.algn > algn) algn = tt.algn;
        }
        if (fields.items.len == 0) return self.failAt(sd.line, sd.col, "empty struct is not allowed");
        const size = util.alignUp(offset, algn);
        const ty = self.tt.by_name.get(sd.name).?;
        self.tt.list.items[ty].size = size;
        self.tt.list.items[ty].algn = algn;
        self.tt.list.items[ty].complete = true;
        self.tt.structs.items[self.tt.list.items[ty].sid].fields = fields.items;
    }

    pub fn registerGlobalDecl(self: *Compiler, gd: ast.GlobalDecl, is_runtime: bool) Error!void {
        _ = is_runtime;
        for (gd.vars) |v| {
            const ty = try self.resolveDeclaredType(gd.ty, v.dims);
            const t = self.tt.get(ty);
            if (t.kind == .void_) return self.failAt(v.line, v.col, "variable cannot have type void");
            if (!t.complete) return self.failAt(v.line, v.col, "variable has incomplete type");
            if (t.size == 0) return self.failAt(v.line, v.col, "variable cannot have zero size");
            if (t.size > max_object_size) return self.failAt(v.line, v.col, "global object is too large");
            if (std.mem.startsWith(u8, v.name, "__")) return self.failAt(v.line, v.col, "identifier prefix '__' is reserved");
            if (self.nameTakenTop(v.name)) return self.failAt(v.line, v.col, "duplicate global name");
            const data_id: u32 = @intCast(self.data.items.len);
            self.data.append(self.alloc, .{
                .rodata = false,
                .algn = t.algn,
                .size = t.size,
                .has_init = false,
                .name = v.name,
            }) catch return error.OutOfMemory;
            self.globals.put(v.name, .{ .ty = ty, .data_id = data_id }) catch return error.OutOfMemory;
            self.pending_globals.append(self.alloc, .{
                .name = v.name,
                .ty = ty,
                .init = v.init,
                .data_id = data_id,
                .line = v.line,
                .col = v.col,
            }) catch return error.OutOfMemory;
        }
    }

    pub fn registerFunction(self: *Compiler, fd: ast.FuncDecl, is_runtime: bool) Error!void {
        const ret = try self.resolveTypeSyntax(fd.ret);
        const rt = self.tt.get(ret);
        if (!(rt.kind == .void_ or rt.kind == .bool_ or rt.kind == .int_ or rt.kind == .ptr)) {
            return self.failAt(fd.line, fd.col, "functions may only return scalar types");
        }
        if (fd.params.len > max_params) return self.failAt(fd.line, fd.col, "too many parameters (max 8)");
        var params = self.alloc.alloc(ParamInfo, fd.params.len) catch return error.OutOfMemory;
        for (fd.params, 0..) |p, i| {
            const pty = try self.resolveTypeSyntax(p.ty);
            const pt = self.tt.get(pty);
            if (!(pt.kind == .bool_ or pt.kind == .int_ or pt.kind == .ptr)) {
                return self.failAt(p.line, p.col, "parameters must have scalar types (pass structs/arrays by pointer)");
            }
            for (fd.params[0..i]) |prev| {
                if (util.eql(prev.name, p.name)) return self.failAt(p.line, p.col, "duplicate parameter name");
            }
            params[i] = .{ .name = p.name, .ty = pty };
        }
        if (std.mem.startsWith(u8, fd.name, "__")) return self.failAt(fd.line, fd.col, "identifier prefix '__' is reserved");
        if (util.eql(fd.name, "__syscall")) return self.failAt(fd.line, fd.col, "reserved builtin name");
        if (self.funcs.get(fd.name)) |idx| {
            const fi = &self.func_infos.items[idx];
            if (fi.is_runtime != is_runtime) return self.failAt(fd.line, fd.col, "cannot redefine a built-in runtime function");
            if (fi.ret != ret or fi.params.len != params.len) return self.failAt(fd.line, fd.col, "conflicting function declaration");
            for (fi.params, params) |a, b| {
                if (a.ty != b.ty) return self.failAt(fd.line, fd.col, "conflicting function declaration");
            }
            if (fd.body != null) {
                if (fi.defined) return self.failAt(fd.line, fd.col, "duplicate function definition");
                fi.defined = true;
                fi.body = fd.body;
                fi.params = params;
                fi.line = fd.line;
                fi.col = fd.col;
            }
            return;
        }
        // Disallow sharing a name with a global variable or constant.
        if (self.globals.contains(fd.name) or self.const_decls.contains(fd.name)) {
            return self.failAt(fd.line, fd.col, "name already used by a global variable or constant");
        }
        const idx: u32 = @intCast(self.func_infos.items.len);
        self.func_infos.append(self.alloc, .{
            .name = fd.name,
            .ret = ret,
            .params = params,
            .body = fd.body,
            .is_runtime = is_runtime,
            .defined = fd.body != null,
            .ir_index = idx,
            .line = fd.line,
            .col = fd.col,
        }) catch return error.OutOfMemory;
        self.funcs.put(fd.name, idx) catch return error.OutOfMemory;
    }

    pub fn registerProgram(self: *Compiler, prog: ast.Program, is_runtime: bool) Error!void {
        for (prog.consts) |cd| try self.registerConstDecl(cd, is_runtime);
        for (prog.structs) |sd| try self.registerStruct(sd);
        for (prog.globals) |gd| try self.registerGlobalDecl(gd, is_runtime);
        for (prog.funcs) |fd| try self.registerFunction(fd, is_runtime);
    }

    // ---- Global data initialization ---------------------------------------

    pub fn addStringData(self: *Compiler, bytes: []const u8) Error!u32 {
        if (self.string_cache.get(bytes)) |id| return id;
        const buf = self.alloc.alloc(u8, bytes.len + 1) catch return error.OutOfMemory;
        @memcpy(buf[0..bytes.len], bytes);
        buf[bytes.len] = 0;
        const id: u32 = @intCast(self.data.items.len);
        self.data.append(self.alloc, .{
            .rodata = true,
            .algn = 1,
            .size = buf.len,
            .has_init = true,
            .init = buf,
            .name = "<string>",
        }) catch return error.OutOfMemory;
        self.string_cache.put(bytes, id) catch return error.OutOfMemory;
        return id;
    }

    pub fn writeLittle(buf: []u8, off: u64, value: u64, nbytes: usize) void {
        var i: usize = 0;
        while (i < nbytes) : (i += 1) {
            buf[@intCast(off + i)] = @truncate(value >> @intCast(i * 8));
        }
    }

    pub fn constFitsInt(cv: ConstVal, bits: u16, signed: bool) bool {
        if (cv.kind != .int) return false;
        if (bits >= 64) {
            if (signed) {
                // 64-bit signed accepts any signed value or any unsigned value
                // that fits in the signed range.
                if (!cv.unsigned) return true;
                return cv.bits <= @as(u64, std.math.maxInt(i64));
            }
            // unsigned 64-bit destination accepts any unsigned bit pattern or
            // a non-negative signed value.
            return cv.unsigned or @as(i64, @bitCast(cv.bits)) >= 0;
        }
        if (cv.unsigned) {
            const max: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
            return cv.bits <= max;
        }
        const sv: i64 = @bitCast(cv.bits);
        if (signed) {
            const half: i64 = @as(i64, 1) << @intCast(bits - 1);
            return sv >= -half and sv <= half - 1;
        }
        if (sv < 0) return false;
        const max: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
        return @as(u64, @intCast(sv)) <= max;
    }

    pub fn constToDestination(cv: ConstVal, bits: u16, signed: bool) u64 {
        return normalizeBits(cv.bits, bits, signed);
    }

    pub fn fillGlobalInit(self: *Compiler, ty: TypeId, off: u64, init: *ast.Init, buf: []u8, relocs: *std.ArrayList(ir.Reloc)) Error!void {
        const t = self.tt.get(ty);
        switch (init.*) {
            .list => |items| {
                switch (t.kind) {
                    .array => {
                        const et = self.tt.get(t.elem);
                        if (items.len > t.len) return self.failAt(0, 0, "too many elements in initializer");
                        for (items, 0..) |it, i| {
                            try self.fillGlobalInit(t.elem, off + @as(u64, @intCast(i)) * et.size, it, buf, relocs);
                        }
                    },
                    .struct_ => {
                        const fields = self.tt.fields(ty);
                        if (items.len > fields.len) return self.failAt(0, 0, "too many fields in initializer");
                        for (items, 0..) |it, i| {
                            try self.fillGlobalInit(fields[i].ty, off + fields[i].offset, it, buf, relocs);
                        }
                    },
                    else => {
                        if (items.len == 0) return self.failAt(0, 0, "scalar initializer list cannot be empty");
                        if (items.len > 1) return self.failAt(0, 0, "too many values in scalar initializer");
                        try self.fillGlobalInit(ty, off, items[0], buf, relocs);
                    },
                }
                return;
            },
            .expr => |expr| {
                switch (t.kind) {
                    .int_, .bool_ => {
                        const cv = try self.evalConstExpr(expr);
                        if (t.kind == .bool_) {
                            if (cv.kind != .bool) return self.failAt(expr.line, expr.col, "expected bool constant initializer");
                            writeLittle(buf, off, if (cv.bits != 0) 1 else 0, 1);
                        } else {
                            if (cv.kind != .int) return self.failAt(expr.line, expr.col, "expected integer constant initializer");
                            if (!constFitsInt(cv, t.bits, t.signed)) return self.failAt(expr.line, expr.col, "constant does not fit target type");
                            const nb = constToDestination(cv, t.bits, t.signed);
                            writeLittle(buf, off, nb, @intCast(t.size));
                        }
                    },
                    .ptr => {
                        // null / string literal / &global / (T*)0
                        switch (expr.kind) {
                            .null_lit => return,
                            .str_lit => |s| {
                                // Only u8* (or void*? not supported) allowed implicitly.
                                const st = self.tt.get(t.elem);
                                if (!(st.kind == .int_ and st.bits == 8 and !st.signed)) {
                                    return self.failAt(expr.line, expr.col, "string literal only initializes u8*");
                                }
                                const sid = try self.addStringData(s);
                                relocs.append(self.alloc, .{ .offset = off, .target = sid, .addend = 0 }) catch return error.OutOfMemory;
                            },
                            .unary => |u| {
                                if (u.op == .addr and u.operand.kind == .ident) {
                                    const g = self.globals.get(u.operand.kind.ident) orelse return self.failAt(expr.line, expr.col, "unknown global in address initializer");
                                    if (t.elem != g.ty) return self.failAt(expr.line, expr.col, "global pointer initializer type mismatch");
                                    relocs.append(self.alloc, .{ .offset = off, .target = g.data_id, .addend = 0 }) catch return error.OutOfMemory;
                                } else return self.failAt(expr.line, expr.col, "unsupported global pointer initializer");
                            },
                            else => return self.failAt(expr.line, expr.col, "global pointer initializer must be null, a string literal, or &global"),
                        }
                    },
                    .array => {
                        // u8 array initialized from a string literal
                        const st = self.tt.get(t.elem);
                        if (expr.kind == .str_lit and st.kind == .int_ and st.bits == 8 and !st.signed) {
                            const s = expr.kind.str_lit;
                            if (s.len + 1 > t.len) return self.failAt(expr.line, expr.col, "string literal does not fit array");
                            @memcpy(buf[@intCast(off)..][0..s.len], s);
                            buf[@intCast(off + s.len)] = 0;
                        } else {
                            return self.failAt(expr.line, expr.col, "array initializer must use { ... } or a string literal");
                        }
                    },
                    .struct_ => return self.failAt(expr.line, expr.col, "global struct initializer must use { ... }"),
                    .void_, .null_ => return self.failAt(expr.line, expr.col, "cannot initialize this type"),
                }
            },
        }
    }

    pub fn finalizeGlobals(self: *Compiler) Error!void {
        var total_init: u64 = 0;
        var total_bss: u64 = 0;
        for (self.pending_globals.items) |pg| {
            const obj = &self.data.items[pg.data_id];
            if (pg.init == null) {
                total_bss += obj.size;
                if (total_bss > 64 * 1024 * 1024) return self.failAt(pg.line, pg.col, "uninitialized data is too large");
                continue;
            }
            const buf = self.alloc.alloc(u8, @intCast(obj.size)) catch return error.OutOfMemory;
            @memset(buf, 0);
            var relocs: std.ArrayList(ir.Reloc) = .empty;
            self.fillGlobalInit(pg.ty, 0, pg.init.?, buf, &relocs) catch |e| switch (e) {
                error.CompileFailed => {
                    if (self.diag.error_count == 0) self.diag.errorAt(pg.line, pg.col, "invalid global initializer");
                    return e;
                },
                else => return e,
            };
            var nonzero = false;
            for (buf) |b| {
                if (b != 0) {
                    nonzero = true;
                    break;
                }
            }
            const obj2 = &self.data.items[pg.data_id];
            if (nonzero or relocs.items.len > 0) {
                obj2.has_init = true;
                obj2.init = buf;
                obj2.relocs = relocs;
                total_init += obj2.size;
                if (total_init > 32 * 1024 * 1024) return self.failAt(pg.line, pg.col, "initialized data is too large");
            } else {
                total_bss += obj2.size;
                if (total_bss > 64 * 1024 * 1024) return self.failAt(pg.line, pg.col, "uninitialized data is too large");
            }
        }
    }
};

pub fn create(alloc: Allocator, diag: *Diag) Error!Compiler {
    var c = Compiler{
        .alloc = alloc,
        .diag = diag,
        .tt = TypeTable.init(alloc) catch return error.OutOfMemory,
        .const_decls = std.StringHashMap(ConstDeclEntry).init(alloc),
        .consts_cache = std.StringHashMap(ConstVal).init(alloc),
        .globals = std.StringHashMap(GlobalInfo).init(alloc),
        .funcs = std.StringHashMap(u32).init(alloc),
        .string_cache = std.StringHashMap(u32).init(alloc),
    };
    _ = &c;
    return c;
}
