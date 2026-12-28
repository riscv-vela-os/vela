//! Abstract syntax tree for VelaLang.
const std = @import("std");

pub const PrimKind = enum {
    void_,
    bool_,
    i8,
    i16,
    i32,
    i64,
    u8,
    u16,
    u32,
    u64,
    isize,
    usize,
};

pub const BaseType = union(enum) {
    primitive: PrimKind,
    named: []const u8,
};

pub const TypeSyntax = struct {
    base: BaseType,
    ptrs: u32 = 0,
    line: u32,
    col: u32,
};

pub const UnOp = enum { neg, plus, bitnot, lognot, addr, deref, pre_inc, pre_dec };
pub const PostOp = enum { inc, dec };

pub const BinOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    shl,
    shr,
    bit_and,
    bit_or,
    bit_xor,
    eq,
    ne,
    lt,
    gt,
    le,
    ge,
    log_and,
    log_or,
};

pub const AssignOp = enum { assign, add, sub, mul, div, mod, shl, shr, and_, or_, xor_ };

pub const Expr = struct {
    kind: ExprKind,
    line: u32,
    col: u32,
};

pub const ExprKind = union(enum) {
    int_lit: u64,
    bool_lit: bool,
    str_lit: []const u8,
    null_lit: void,
    ident: []const u8,
    unary: struct { op: UnOp, operand: *Expr },
    postfix: struct { op: PostOp, operand: *Expr },
    binary: struct { op: BinOp, lhs: *Expr, rhs: *Expr },
    assign: struct { op: AssignOp, lhs: *Expr, rhs: *Expr },
    ternary: struct { cond: *Expr, then_expr: *Expr, else_expr: *Expr },
    call: struct { name: []const u8, args: []*Expr },
    index: struct { base: *Expr, idx: *Expr },
    member: struct { base: *Expr, name: []const u8, arrow: bool },
    cast: struct { ty: TypeSyntax, operand: *Expr },
    sizeof_type: TypeSyntax,
    sizeof_expr: *Expr,
};

pub const Init = union(enum) {
    expr: *Expr,
    list: []*Init,
};

pub const VarDecl = struct {
    name: []const u8,
    dims: []*Expr,
    init: ?*Init,
    line: u32,
    col: u32,
};

pub const DeclStmt = struct {
    ty: TypeSyntax,
    vars: []VarDecl,
    line: u32,
    col: u32,
};

pub const ForInit = union(enum) {
    decl: DeclStmt,
    expr: *Expr,
};

pub const Stmt = struct {
    kind: StmtKind,
    line: u32,
    col: u32,
};

pub const StmtKind = union(enum) {
    block: []*Stmt,
    decl: DeclStmt,
    const_decl: struct { name: []const u8, expr: *Expr },
    expr: *Expr,
    if_: struct { cond: *Expr, then_br: *Stmt, else_br: ?*Stmt },
    while_: struct { cond: *Expr, body: *Stmt },
    for_: struct { init: ?ForInit, cond: ?*Expr, post: ?*Expr, body: *Stmt },
    return_: ?*Expr,
    break_: void,
    continue_: void,
    empty: void,
};

pub const StructDecl = struct {
    name: []const u8,
    fields: []FieldDecl,
    line: u32,
    col: u32,
};

pub const FieldDecl = struct {
    name: []const u8,
    ty: TypeSyntax,
    dims: []*Expr,
    line: u32,
    col: u32,
};

pub const ConstDecl = struct {
    name: []const u8,
    expr: *Expr,
    line: u32,
    col: u32,
};

pub const GlobalDecl = struct {
    ty: TypeSyntax,
    vars: []VarDecl,
    line: u32,
    col: u32,
};

pub const Param = struct {
    name: []const u8,
    ty: TypeSyntax,
    line: u32,
    col: u32,
};

pub const FuncDecl = struct {
    name: []const u8,
    ret: TypeSyntax,
    params: []Param,
    body: ?[]*Stmt,
    line: u32,
    col: u32,
};

pub const Program = struct {
    structs: []StructDecl,
    consts: []ConstDecl,
    globals: []GlobalDecl,
    funcs: []FuncDecl,
};
