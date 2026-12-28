//! Typed three-address intermediate representation.
const std = @import("std");

pub const Reg = u32;

pub const TyInfo = struct {
    bits: u8, // 8, 16, 32 or 64
    signed: bool,
};

pub const Operand = union(enum) {
    imm: i64,
    reg: Reg,
};

pub const BinKind = enum { add, sub, mul, div, mod, shl, shr, band, bor, bxor };
pub const CmpKind = enum { eq, ne, lt, gt, le, ge };
pub const UnKind = enum { neg, bitnot };

pub const Ins = union(enum) {
    imm: struct { dst: Reg, val: i64 },
    copy: struct { dst: Reg, src: Operand },
    bin: struct { dst: Reg, kind: BinKind, a: Operand, b: Operand, ty: TyInfo },
    cmp: struct { dst: Reg, kind: CmpKind, a: Operand, b: Operand, ty: TyInfo },
    un: struct { dst: Reg, kind: UnKind, a: Operand, ty: TyInfo },
    cast: struct { dst: Reg, src: Operand, to: TyInfo },
    load: struct { dst: Reg, addr: Operand, ty: TyInfo },
    store: struct { addr: Operand, val: Operand, ty: TyInfo },
    lea_slot: struct { dst: Reg, slot: u32, offset: i64 },
    lea_data: struct { dst: Reg, data: u32, offset: i64 },
    call: struct { dst: ?Reg, func: u32, args: []Operand },
    /// Raw syscall: args[0] = syscall number (placed in a7), args[1..6] = a0..a5.
    syscall: struct { dst: ?Reg, args: [7]Operand },
    param: struct { dst: Reg, index: u8 },
    /// Abort the process via SYS_exit with this status code.
    trap: u8,
};

pub const Term = union(enum) {
    jmp: u32,
    br: struct { cond: Operand, then_bb: u32, else_bb: u32 },
    ret: ?Operand,
};

pub const Block = struct {
    ins: std.ArrayList(Ins) = .empty,
    term: ?Term = null,
};

pub const Slot = struct {
    size: u64,
    algn: u64,
};

pub const Func = struct {
    name: []const u8,
    ret: ?TyInfo,
    nparams: u8,
    blocks: std.ArrayList(Block) = .empty,
    nregs: u32 = 0,
    slots: std.ArrayList(Slot) = .empty,
    param_regs: []Reg = &.{},
};

pub const Reloc = struct {
    offset: u64,
    target: u32, // data object id
    addend: i64,
};

pub const DataObj = struct {
    rodata: bool,
    algn: u64,
    size: u64,
    has_init: bool,
    init: []u8 = &.{},
    relocs: std.ArrayList(Reloc) = .empty,
    name: []const u8 = "",
    /// Filled by the layout pass.
    addr: u64 = 0,
    file_offset: u64 = 0,
};
