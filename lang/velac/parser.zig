//! Recursive-descent parser for VelaLang.
const std = @import("std");
const util = @import("util.zig");
const diag_mod = @import("diag.zig");
const lex = @import("lexer.zig");
const ast = @import("ast.zig");

const Allocator = util.Allocator;
const Error = util.Error;
const Diag = diag_mod.Diag;
const Kind = lex.Kind;
const Token = lex.Token;

const max_depth: u32 = 96;

pub const Parser = struct {
    alloc: Allocator,
    diag: *Diag,
    src: []const u8,
    toks: []const Token,
    pos: usize = 0,
    depth: u32 = 0,
    struct_names: std.StringHashMap(void),

    fn tok(self: *Parser) Token {
        return self.toks[self.pos];
    }
    fn peekKind(self: *Parser) Kind {
        return self.toks[self.pos].kind;
    }
    fn peekAt(self: *Parser, off: usize) Kind {
        const i = self.pos + off;
        if (i >= self.toks.len) return .eof;
        return self.toks[i].kind;
    }
    fn advance(self: *Parser) Token {
        const t = self.toks[self.pos];
        if (self.pos + 1 < self.toks.len) self.pos += 1;
        return t;
    }
    fn text(self: *Parser, t: Token) []const u8 {
        return self.src[t.start..t.end];
    }
    fn at(self: *Parser, k: Kind) bool {
        return self.peekKind() == k;
    }
    fn fail(self: *Parser, line: u32, col: u32, msg: []const u8) Error {
        self.diag.errorAt(line, col, msg);
        return error.CompileFailed;
    }
    fn failAtTok(self: *Parser, t: Token, msg: []const u8) Error {
        return self.fail(t.line, t.col, msg);
    }
    fn expect(self: *Parser, k: Kind, msg: []const u8) Error!Token {
        if (self.peekKind() != k) return self.failAtTok(self.tok(), msg);
        return self.advance();
    }
    fn enter(self: *Parser) Error!void {
        if (self.depth >= max_depth) return self.failAtTok(self.tok(), "nesting too deep");
        self.depth += 1;
    }
    fn leave(self: *Parser) void {
        if (self.depth > 0) self.depth -= 1;
    }

    fn newExpr(self: *Parser, kind: ast.ExprKind, t: Token) Error!*ast.Expr {
        const e = self.alloc.create(ast.Expr) catch return error.OutOfMemory;
        e.* = .{ .kind = kind, .line = t.line, .col = t.col };
        return e;
    }
    fn newStmt(self: *Parser, kind: ast.StmtKind, t: Token) Error!*ast.Stmt {
        const s = self.alloc.create(ast.Stmt) catch return error.OutOfMemory;
        s.* = .{ .kind = kind, .line = t.line, .col = t.col };
        return s;
    }

    fn isTypeStart(self: *Parser, k: Kind) bool {
        _ = self;
        return switch (k) {
            .kw_void, .kw_bool, .kw_i8, .kw_i16, .kw_i32, .kw_i64, .kw_u8, .kw_u16, .kw_u32, .kw_u64, .kw_isize, .kw_usize, .kw_int, .kw_uint, .kw_char => true,
            else => false,
        };
    }

    fn primitiveFromToken(self: *Parser, k: Kind) ?ast.PrimKind {
        _ = self;
        return switch (k) {
            .kw_void => .void_,
            .kw_bool => .bool_,
            .kw_i8 => .i8,
            .kw_i16 => .i16,
            .kw_i32 => .i32,
            .kw_i64, .kw_int => .i64,
            .kw_u8, .kw_char => .u8,
            .kw_u16 => .u16,
            .kw_u32 => .u32,
            .kw_u64, .kw_uint => .u64,
            .kw_isize => .isize,
            .kw_usize => .usize,
            else => null,
        };
    }

    fn typeStartsAt(self: *Parser, off: usize) bool {
        const k = self.peekAt(off);
        if (self.isTypeStart(k)) return true;
        if (k == .ident and self.pos + off < self.toks.len) {
            const t = self.toks[self.pos + off];
            return self.struct_names.contains(self.text(t));
        }
        return false;
    }

    fn parseTypeSyntax(self: *Parser) Error!ast.TypeSyntax {
        const t = self.tok();
        var base: ast.BaseType = undefined;
        if (self.primitiveFromToken(t.kind)) |p| {
            base = .{ .primitive = p };
            _ = self.advance();
        } else if (t.kind == .ident and self.struct_names.contains(self.text(t))) {
            base = .{ .named = self.text(t) };
            _ = self.advance();
        } else {
            return self.failAtTok(t, "expected type");
        }
        var ptrs: u32 = 0;
        while (self.at(.star)) {
            _ = self.advance();
            ptrs += 1;
            if (ptrs > 16) return self.failAtTok(t, "too many pointer levels");
        }
        return .{ .base = base, .ptrs = ptrs, .line = t.line, .col = t.col };
    }

    fn parseDims(self: *Parser) Error![]*ast.Expr {
        var list: std.ArrayList(*ast.Expr) = .empty;
        while (self.at(.lbracket)) {
            _ = self.advance();
            const e = try self.parseExpr();
            _ = try self.expect(.rbracket, "expected ']' after array size");
            list.append(self.alloc, e) catch return error.OutOfMemory;
        }
        return list.items;
    }

    fn parseInit(self: *Parser) Error!*ast.Init {
        const t = self.tok();
        const init = self.alloc.create(ast.Init) catch return error.OutOfMemory;
        if (self.at(.lbrace)) {
            _ = self.advance();
            var list: std.ArrayList(*ast.Init) = .empty;
            if (!self.at(.rbrace)) {
                while (true) {
                    const item = try self.parseInit();
                    list.append(self.alloc, item) catch return error.OutOfMemory;
                    if (self.at(.comma)) {
                        _ = self.advance();
                        if (self.at(.rbrace)) break;
                        continue;
                    }
                    break;
                }
            }
            _ = try self.expect(.rbrace, "expected '}' in initializer list");
            init.* = .{ .list = list.items };
        } else {
            const e = try self.parseExpr();
            init.* = .{ .expr = e };
        }
        _ = t;
        return init;
    }

    fn parseVarDeclarators(self: *Parser) Error![]ast.VarDecl {
        var list: std.ArrayList(ast.VarDecl) = .empty;
        while (true) {
            const name_tok = try self.expect(.ident, "expected variable name");
            const dims = try self.parseDims();
            var init: ?*ast.Init = null;
            if (self.at(.eq)) {
                _ = self.advance();
                init = try self.parseInit();
            }
            list.append(self.alloc, .{
                .name = self.text(name_tok),
                .dims = dims,
                .init = init,
                .line = name_tok.line,
                .col = name_tok.col,
            }) catch return error.OutOfMemory;
            if (self.at(.comma)) {
                _ = self.advance();
                continue;
            }
            break;
        }
        return list.items;
    }

    fn parseDeclStmt(self: *Parser) Error!ast.DeclStmt {
        const ty = try self.parseTypeSyntax();
        const vars = try self.parseVarDeclarators();
        _ = try self.expect(.semi, "expected ';' after declaration");
        return .{ .ty = ty, .vars = vars, .line = ty.line, .col = ty.col };
    }

    fn parseConstDecl(self: *Parser) Error!ast.ConstDecl {
        _ = self.advance(); // const
        const name_tok = try self.expect(.ident, "expected constant name");
        _ = try self.expect(.eq, "expected '=' after constant name");
        const e = try self.parseExpr();
        _ = try self.expect(.semi, "expected ';' after constant declaration");
        return .{ .name = self.text(name_tok), .expr = e, .line = name_tok.line, .col = name_tok.col };
    }

    fn parseStructDecl(self: *Parser) Error!ast.StructDecl {
        const kw = self.advance(); // struct
        const name_tok = try self.expect(.ident, "expected struct name");
        const name = self.text(name_tok);
        if (self.struct_names.contains(name)) return self.failAtTok(name_tok, "duplicate struct name");
        self.struct_names.put(name, {}) catch return error.OutOfMemory;
        _ = try self.expect(.lbrace, "expected '{' after struct name");
        var fields: std.ArrayList(ast.FieldDecl) = .empty;
        while (!self.at(.rbrace)) {
            if (self.at(.eof)) return self.failAtTok(self.tok(), "unterminated struct definition");
            const fty = try self.parseTypeSyntax();
            while (true) {
                const fname = try self.expect(.ident, "expected field name");
                const dims = try self.parseDims();
                fields.append(self.alloc, .{
                    .name = self.text(fname),
                    .ty = fty,
                    .dims = dims,
                    .line = fname.line,
                    .col = fname.col,
                }) catch return error.OutOfMemory;
                if (self.at(.comma)) {
                    _ = self.advance();
                    continue;
                }
                break;
            }
            _ = try self.expect(.semi, "expected ';' after struct field");
        }
        _ = try self.expect(.rbrace, "expected '}' after struct fields");
        if (self.at(.semi)) _ = self.advance();
        return .{ .name = name, .fields = fields.items, .line = kw.line, .col = kw.col };
    }

    fn parseBlockBody(self: *Parser) Error![]*ast.Stmt {
        _ = try self.expect(.lbrace, "expected '{'");
        var stmts: std.ArrayList(*ast.Stmt) = .empty;
        while (!self.at(.rbrace)) {
            if (self.at(.eof)) return self.failAtTok(self.tok(), "unterminated block (missing '}')");
            const st = try self.parseStatement();
            stmts.append(self.alloc, st) catch return error.OutOfMemory;
        }
        _ = try self.expect(.rbrace, "expected '}'");
        return stmts.items;
    }

    fn parseStatement(self: *Parser) Error!*ast.Stmt {
        try self.enter();
        defer self.leave();
        const t = self.tok();
        switch (t.kind) {
            .lbrace => {
                _ = self.advance();
                var stmts: std.ArrayList(*ast.Stmt) = .empty;
                while (!self.at(.rbrace)) {
                    if (self.at(.eof)) return self.failAtTok(self.tok(), "unterminated block (missing '}')");
                    const st = try self.parseStatement();
                    stmts.append(self.alloc, st) catch return error.OutOfMemory;
                }
                _ = try self.expect(.rbrace, "expected '}'");
                return self.newStmt(.{ .block = stmts.items }, t);
            },
            .semi => {
                _ = self.advance();
                return self.newStmt(.empty, t);
            },
            .kw_if => {
                _ = self.advance();
                _ = try self.expect(.lparen, "expected '(' after if");
                const cond = try self.parseExpr();
                _ = try self.expect(.rparen, "expected ')' after if condition");
                const then_br = try self.parseStatement();
                var else_br: ?*ast.Stmt = null;
                if (self.at(.kw_else)) {
                    _ = self.advance();
                    else_br = try self.parseStatement();
                }
                return self.newStmt(.{ .if_ = .{ .cond = cond, .then_br = then_br, .else_br = else_br } }, t);
            },
            .kw_while => {
                _ = self.advance();
                _ = try self.expect(.lparen, "expected '(' after while");
                const cond = try self.parseExpr();
                _ = try self.expect(.rparen, "expected ')' after while condition");
                const body = try self.parseStatement();
                return self.newStmt(.{ .while_ = .{ .cond = cond, .body = body } }, t);
            },
            .kw_for => {
                _ = self.advance();
                _ = try self.expect(.lparen, "expected '(' after for");
                var init: ?ast.ForInit = null;
                if (self.at(.semi)) {
                    _ = self.advance();
                } else if (self.isTypeStart(self.peekKind())) {
                    const d = try self.parseDeclStmt();
                    init = .{ .decl = d };
                } else {
                    const e = try self.parseExpr();
                    _ = try self.expect(.semi, "expected ';' in for header");
                    init = .{ .expr = e };
                }
                var cond: ?*ast.Expr = null;
                if (!self.at(.semi)) cond = try self.parseExpr();
                _ = try self.expect(.semi, "expected ';' in for header");
                var post: ?*ast.Expr = null;
                if (!self.at(.rparen)) post = try self.parseExpr();
                _ = try self.expect(.rparen, "expected ')' in for header");
                const body = try self.parseStatement();
                return self.newStmt(.{ .for_ = .{ .init = init, .cond = cond, .post = post, .body = body } }, t);
            },
            .kw_return => {
                _ = self.advance();
                var e: ?*ast.Expr = null;
                if (!self.at(.semi)) e = try self.parseExpr();
                _ = try self.expect(.semi, "expected ';' after return");
                return self.newStmt(.{ .return_ = e }, t);
            },
            .kw_break => {
                _ = self.advance();
                _ = try self.expect(.semi, "expected ';' after break");
                return self.newStmt(.break_, t);
            },
            .kw_continue => {
                _ = self.advance();
                _ = try self.expect(.semi, "expected ';' after continue");
                return self.newStmt(.continue_, t);
            },
            .kw_const => {
                const cd = try self.parseConstDecl();
                return self.newStmt(.{ .const_decl = .{ .name = cd.name, .expr = cd.expr } }, t);
            },
            else => {
                if (self.isTypeStart(t.kind) or self.typeStartsAt(0)) {
                    const d = try self.parseDeclStmt();
                    return self.newStmt(.{ .decl = d }, t);
                }
                const e = try self.parseExpr();
                _ = try self.expect(.semi, "expected ';' after expression");
                return self.newStmt(.{ .expr = e }, t);
            },
        }
    }

    fn binInfo(k: Kind) ?struct { op: ast.BinOp, prec: u8 } {
        return switch (k) {
            .oror => .{ .op = .log_or, .prec = 1 },
            .andand => .{ .op = .log_and, .prec = 2 },
            .pipe => .{ .op = .bit_or, .prec = 3 },
            .caret => .{ .op = .bit_xor, .prec = 4 },
            .amp => .{ .op = .bit_and, .prec = 5 },
            .eqeq => .{ .op = .eq, .prec = 6 },
            .ne => .{ .op = .ne, .prec = 6 },
            .lt => .{ .op = .lt, .prec = 7 },
            .le => .{ .op = .le, .prec = 7 },
            .gt => .{ .op = .gt, .prec = 7 },
            .ge => .{ .op = .ge, .prec = 7 },
            .shl => .{ .op = .shl, .prec = 8 },
            .shr => .{ .op = .shr, .prec = 8 },
            .plus => .{ .op = .add, .prec = 9 },
            .minus => .{ .op = .sub, .prec = 9 },
            .star => .{ .op = .mul, .prec = 10 },
            .slash => .{ .op = .div, .prec = 10 },
            .percent => .{ .op = .mod, .prec = 10 },
            else => null,
        };
    }

    fn parseExpr(self: *Parser) Error!*ast.Expr {
        return self.parseAssign();
    }

    fn parseAssign(self: *Parser) Error!*ast.Expr {
        try self.enter();
        defer self.leave();
        const lhs = try self.parseTernary();
        const op: ?ast.AssignOp = switch (self.peekKind()) {
            .eq => .assign,
            .plus_eq => .add,
            .minus_eq => .sub,
            .star_eq => .mul,
            .slash_eq => .div,
            .percent_eq => .mod,
            .shl_eq => .shl,
            .shr_eq => .shr,
            .amp_eq => .and_,
            .pipe_eq => .or_,
            .caret_eq => .xor_,
            else => null,
        };
        if (op) |aop| {
            const t = self.advance();
            const rhs = try self.parseAssign();
            return self.newExpr(.{ .assign = .{ .op = aop, .lhs = lhs, .rhs = rhs } }, t);
        }
        return lhs;
    }

    fn parseTernary(self: *Parser) Error!*ast.Expr {
        try self.enter();
        defer self.leave();
        const cond = try self.parseBinary(1);
        if (self.at(.question)) {
            const t = self.advance();
            const then_e = try self.parseAssign();
            _ = try self.expect(.colon, "expected ':' in ternary expression");
            const else_e = try self.parseTernary();
            return self.newExpr(.{ .ternary = .{ .cond = cond, .then_expr = then_e, .else_expr = else_e } }, t);
        }
        return cond;
    }

    fn parseBinary(self: *Parser, min_prec: u8) Error!*ast.Expr {
        var lhs = try self.parseUnary();
        var chain: u32 = 0;
        while (binInfo(self.peekKind())) |info| {
            if (info.prec < min_prec) break;
            chain += 1;
            if (chain > 64) return self.failAtTok(self.tok(), "expression too complex (limit 64 operators at one precedence level)");
            const t = self.advance();
            const rhs = try self.parseBinary(info.prec + 1);
            lhs = try self.newExpr(.{ .binary = .{ .op = info.op, .lhs = lhs, .rhs = rhs } }, t);
        }
        return lhs;
    }

    fn parseUnary(self: *Parser) Error!*ast.Expr {
        try self.enter();
        defer self.leave();
        const t = self.tok();
        const op: ?ast.UnOp = switch (t.kind) {
            .plus => .plus,
            .minus => .neg,
            .bang => .lognot,
            .tilde => .bitnot,
            .amp => .addr,
            .star => .deref,
            .plus_plus => .pre_inc,
            .minus_minus => .pre_dec,
            else => null,
        };
        if (op) |uop| {
            _ = self.advance();
            const operand = try self.parseUnary();
            return self.newExpr(.{ .unary = .{ .op = uop, .operand = operand } }, t);
        }
        if (t.kind == .kw_sizeof) {
            _ = self.advance();
            if (self.at(.lparen) and self.pos + 1 < self.toks.len) {
                const k1 = self.peekAt(1);
                const is_ty = self.isTypeStart(k1) or (k1 == .ident and self.struct_names.contains(self.text(self.toks[self.pos + 1])));
                if (is_ty) {
                    _ = self.advance();
                    const ty = try self.parseTypeSyntax();
                    _ = try self.expect(.rparen, "expected ')' after sizeof type");
                    return self.newExpr(.{ .sizeof_type = ty }, t);
                }
            }
            if (self.at(.lparen) and self.peekAt(1) == .rparen) {
                return self.failAtTok(self.tok(), "sizeof requires a type or expression");
            }
            const operand = try self.parseUnary();
            return self.newExpr(.{ .sizeof_expr = operand }, t);
        }
        if (t.kind == .lparen and self.pos + 1 < self.toks.len) {
            const k1 = self.peekAt(1);
            const is_ty = self.isTypeStart(k1) or (k1 == .ident and self.struct_names.contains(self.text(self.toks[self.pos + 1])));
            if (is_ty) {
                _ = self.advance();
                const ty = try self.parseTypeSyntax();
                _ = try self.expect(.rparen, "expected ')' after cast type");
                const operand = try self.parseUnary();
                return self.newExpr(.{ .cast = .{ .ty = ty, .operand = operand } }, t);
            }
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *Parser) Error!*ast.Expr {
        var base = try self.parsePrimary();
        while (true) {
            const t = self.tok();
            switch (t.kind) {
                .lbracket => {
                    _ = self.advance();
                    const idx = try self.parseExpr();
                    _ = try self.expect(.rbracket, "expected ']' after index");
                    base = try self.newExpr(.{ .index = .{ .base = base, .idx = idx } }, t);
                },
                .dot, .arrow => {
                    _ = self.advance();
                    const name_tok = try self.expect(.ident, "expected member name");
                    base = try self.newExpr(.{ .member = .{ .base = base, .name = self.text(name_tok), .arrow = t.kind == .arrow } }, t);
                },
                .plus_plus => {
                    _ = self.advance();
                    base = try self.newExpr(.{ .postfix = .{ .op = .inc, .operand = base } }, t);
                },
                .minus_minus => {
                    _ = self.advance();
                    base = try self.newExpr(.{ .postfix = .{ .op = .dec, .operand = base } }, t);
                },
                else => break,
            }
        }
        return base;
    }

    fn parsePrimary(self: *Parser) Error!*ast.Expr {
        const t = self.tok();
        switch (t.kind) {
            .int_lit, .char_lit => {
                _ = self.advance();
                return self.newExpr(.{ .int_lit = t.int_val }, t);
            },
            .kw_true => {
                _ = self.advance();
                return self.newExpr(.{ .bool_lit = true }, t);
            },
            .kw_false => {
                _ = self.advance();
                return self.newExpr(.{ .bool_lit = false }, t);
            },
            .kw_null => {
                _ = self.advance();
                return self.newExpr(.null_lit, t);
            },
            .str_lit => {
                _ = self.advance();
                if (self.at(.str_lit)) {
                    var buf: std.ArrayList(u8) = .empty;
                    buf.appendSlice(self.alloc, t.str_val) catch return error.OutOfMemory;
                    while (self.at(.str_lit)) {
                        const more = self.advance();
                        buf.appendSlice(self.alloc, more.str_val) catch return error.OutOfMemory;
                    }
                    return self.newExpr(.{ .str_lit = buf.items }, t);
                }
                return self.newExpr(.{ .str_lit = t.str_val }, t);
            },
            .ident => {
                _ = self.advance();
                if (self.at(.lparen)) {
                    _ = self.advance();
                    var args: std.ArrayList(*ast.Expr) = .empty;
                    if (!self.at(.rparen)) {
                        while (true) {
                            const a = try self.parseExpr();
                            args.append(self.alloc, a) catch return error.OutOfMemory;
                            if (self.at(.comma)) {
                                _ = self.advance();
                                continue;
                            }
                            break;
                        }
                    }
                    _ = try self.expect(.rparen, "expected ')' after call arguments");
                    return self.newExpr(.{ .call = .{ .name = self.text(t), .args = args.items } }, t);
                }
                return self.newExpr(.{ .ident = self.text(t) }, t);
            },
            .lparen => {
                _ = self.advance();
                const e = try self.parseExpr();
                _ = try self.expect(.rparen, "expected ')'");
                return e;
            },
            else => return self.failAtTok(t, "expected expression"),
        }
    }

    fn parseFunctionRest(self: *Parser, ret: ast.TypeSyntax, name_tok: Token) Error!ast.FuncDecl {
        _ = try self.expect(.lparen, "expected '(' in function declaration");
        var params: std.ArrayList(ast.Param) = .empty;
        if (!self.at(.rparen)) {
            while (true) {
                const pty = try self.parseTypeSyntax();
                const pname = try self.expect(.ident, "expected parameter name");
                if (self.at(.lbracket)) return self.failAtTok(self.tok(), "array parameters are not supported; use a pointer");
                params.append(self.alloc, .{
                    .name = self.text(pname),
                    .ty = pty,
                    .line = pname.line,
                    .col = pname.col,
                }) catch return error.OutOfMemory;
                if (self.at(.comma)) {
                    _ = self.advance();
                    continue;
                }
                break;
            }
        }
        _ = try self.expect(.rparen, "expected ')' after parameters");
        var body: ?[]*ast.Stmt = null;
        if (self.at(.semi)) {
            _ = self.advance();
        } else if (self.at(.lbrace)) {
            body = try self.parseBlockBody();
        } else {
            return self.failAtTok(self.tok(), "expected ';' or function body");
        }
        return .{
            .name = self.text(name_tok),
            .ret = ret,
            .params = params.items,
            .body = body,
            .line = name_tok.line,
            .col = name_tok.col,
        };
    }

    fn parseTopLevel(self: *Parser) Error!ast.Program {
        var structs: std.ArrayList(ast.StructDecl) = .empty;
        var consts: std.ArrayList(ast.ConstDecl) = .empty;
        var globals: std.ArrayList(ast.GlobalDecl) = .empty;
        var funcs: std.ArrayList(ast.FuncDecl) = .empty;
        while (!self.at(.eof)) {
            const t = self.tok();
            switch (t.kind) {
                .kw_struct => {
                    const sd = try self.parseStructDecl();
                    structs.append(self.alloc, sd) catch return error.OutOfMemory;
                },
                .kw_const => {
                    const cd = try self.parseConstDecl();
                    consts.append(self.alloc, cd) catch return error.OutOfMemory;
                },
                else => {
                    if (!(self.isTypeStart(t.kind) or (t.kind == .ident and self.struct_names.contains(self.text(t))))) {
                        return self.failAtTok(t, "expected top-level declaration");
                    }
                    const ty = try self.parseTypeSyntax();
                    const name_tok = try self.expect(.ident, "expected identifier after type");
                    if (self.at(.lparen)) {
                        const fd = try self.parseFunctionRest(ty, name_tok);
                        funcs.append(self.alloc, fd) catch return error.OutOfMemory;
                    } else {
                        var vars: std.ArrayList(ast.VarDecl) = .empty;
                        var first = ast.VarDecl{
                            .name = self.text(name_tok),
                            .dims = try self.parseDims(),
                            .init = null,
                            .line = name_tok.line,
                            .col = name_tok.col,
                        };
                        if (self.at(.eq)) {
                            _ = self.advance();
                            first.init = try self.parseInit();
                        }
                        vars.append(self.alloc, first) catch return error.OutOfMemory;
                        while (self.at(.comma)) {
                            _ = self.advance();
                            const nt = try self.expect(.ident, "expected variable name");
                            var vd = ast.VarDecl{
                                .name = self.text(nt),
                                .dims = try self.parseDims(),
                                .init = null,
                                .line = nt.line,
                                .col = nt.col,
                            };
                            if (self.at(.eq)) {
                                _ = self.advance();
                                vd.init = try self.parseInit();
                            }
                            vars.append(self.alloc, vd) catch return error.OutOfMemory;
                        }
                        _ = try self.expect(.semi, "expected ';' after global declaration");
                        globals.append(self.alloc, .{ .ty = ty, .vars = vars.items, .line = ty.line, .col = ty.col }) catch return error.OutOfMemory;
                    }
                },
            }
        }
        return .{
            .structs = structs.items,
            .consts = consts.items,
            .globals = globals.items,
            .funcs = funcs.items,
        };
    }
};

pub fn parse(alloc: Allocator, diag: *Diag, src: []const u8, toks: []const Token) Error!ast.Program {
    var p = Parser{
        .alloc = alloc,
        .diag = diag,
        .src = src,
        .toks = toks,
        .struct_names = std.StringHashMap(void).init(alloc),
    };
    return p.parseTopLevel();
}
