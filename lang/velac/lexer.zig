//! Lexer for VelaLang.
const std = @import("std");
const util = @import("util.zig");
const diag_mod = @import("diag.zig");

const Allocator = util.Allocator;
const Error = util.Error;
const Diag = diag_mod.Diag;

pub const Kind = enum {
    eof,
    ident,
    int_lit,
    str_lit,
    char_lit,
    kw_struct,
    kw_const,
    kw_if,
    kw_else,
    kw_while,
    kw_for,
    kw_return,
    kw_break,
    kw_continue,
    kw_true,
    kw_false,
    kw_null,
    kw_sizeof,
    kw_void,
    kw_bool,
    kw_i8,
    kw_i16,
    kw_i32,
    kw_i64,
    kw_u8,
    kw_u16,
    kw_u32,
    kw_u64,
    kw_isize,
    kw_usize,
    kw_int,
    kw_uint,
    kw_char,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    semi,
    comma,
    dot,
    arrow,
    plus,
    minus,
    star,
    slash,
    percent,
    amp,
    pipe,
    caret,
    tilde,
    bang,
    eq,
    eqeq,
    ne,
    lt,
    le,
    gt,
    ge,
    andand,
    oror,
    shl,
    shr,
    plus_eq,
    minus_eq,
    star_eq,
    slash_eq,
    percent_eq,
    amp_eq,
    pipe_eq,
    caret_eq,
    shl_eq,
    shr_eq,
    plus_plus,
    minus_minus,
    question,
    colon,
};

pub const Token = struct {
    kind: Kind,
    start: u32,
    end: u32,
    line: u32,
    col: u32,
    int_val: u64 = 0,
    str_val: []const u8 = "",
};

const keywords = [_]struct { name: []const u8, kind: Kind }{
    .{ .name = "struct", .kind = .kw_struct },
    .{ .name = "const", .kind = .kw_const },
    .{ .name = "if", .kind = .kw_if },
    .{ .name = "else", .kind = .kw_else },
    .{ .name = "while", .kind = .kw_while },
    .{ .name = "for", .kind = .kw_for },
    .{ .name = "return", .kind = .kw_return },
    .{ .name = "break", .kind = .kw_break },
    .{ .name = "continue", .kind = .kw_continue },
    .{ .name = "true", .kind = .kw_true },
    .{ .name = "false", .kind = .kw_false },
    .{ .name = "null", .kind = .kw_null },
    .{ .name = "sizeof", .kind = .kw_sizeof },
    .{ .name = "void", .kind = .kw_void },
    .{ .name = "bool", .kind = .kw_bool },
    .{ .name = "i8", .kind = .kw_i8 },
    .{ .name = "i16", .kind = .kw_i16 },
    .{ .name = "i32", .kind = .kw_i32 },
    .{ .name = "i64", .kind = .kw_i64 },
    .{ .name = "u8", .kind = .kw_u8 },
    .{ .name = "u16", .kind = .kw_u16 },
    .{ .name = "u32", .kind = .kw_u32 },
    .{ .name = "u64", .kind = .kw_u64 },
    .{ .name = "isize", .kind = .kw_isize },
    .{ .name = "usize", .kind = .kw_usize },
    .{ .name = "int", .kind = .kw_int },
    .{ .name = "uint", .kind = .kw_uint },
    .{ .name = "char", .kind = .kw_char },
};

fn keywordKind(text: []const u8) ?Kind {
    for (keywords) |kw| {
        if (std.mem.eql(u8, kw.name, text)) return kw.kind;
    }
    return null;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}
fn hexVal(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

pub const Lexer = struct {
    alloc: Allocator,
    diag: *Diag,
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    col: u32 = 1,
    toks: std.ArrayList(Token) = .empty,

    fn fail(self: *Lexer, line: u32, col: u32, msg: []const u8) Error {
        self.diag.errorAt(line, col, msg);
        return error.CompileFailed;
    }

    fn peek(self: *Lexer) u8 {
        if (self.pos >= self.src.len) return 0;
        return self.src[self.pos];
    }
    fn peekAt(self: *Lexer, off: usize) u8 {
        if (self.pos + off >= self.src.len) return 0;
        return self.src[self.pos + off];
    }
    fn advance(self: *Lexer) u8 {
        const c = self.src[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return c;
    }

    fn skipTrivia(self: *Lexer) Error!void {
        while (self.pos < self.src.len) {
            const c = self.peek();
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                _ = self.advance();
            } else if (c == '/' and self.peekAt(1) == '/') {
                while (self.pos < self.src.len and self.peek() != '\n') _ = self.advance();
            } else if (c == '/' and self.peekAt(1) == '*') {
                const sl = self.line;
                const sc = self.col;
                _ = self.advance();
                _ = self.advance();
                var closed = false;
                while (self.pos < self.src.len) {
                    if (self.peek() == '*' and self.peekAt(1) == '/') {
                        _ = self.advance();
                        _ = self.advance();
                        closed = true;
                        break;
                    }
                    _ = self.advance();
                }
                if (!closed) return self.fail(sl, sc, "unterminated block comment");
            } else break;
        }
    }

    fn lexEscape(self: *Lexer, line: u32, col: u32, out: *std.ArrayList(u8)) Error!void {
        if (self.pos >= self.src.len) return self.fail(line, col, "unterminated escape sequence");
        const e = self.advance();
        const byte: u8 = switch (e) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '0' => 0,
            '\\' => '\\',
            '\'' => '\'',
            '"' => '"',
            'x' => blk: {
                if (self.pos + 2 > self.src.len) return self.fail(line, col, "incomplete \\x escape");
                const h1 = hexVal(self.advance()) orelse return self.fail(line, col, "invalid \\x escape");
                const h2 = hexVal(self.advance()) orelse return self.fail(line, col, "invalid \\x escape");
                break :blk (h1 << 4) | h2;
            },
            else => return self.fail(line, col, "unknown escape sequence"),
        };
        out.append(self.alloc, byte) catch return error.OutOfMemory;
    }

    fn lexString(self: *Lexer) Error!Token {
        const line = self.line;
        const col = self.col;
        const start = self.pos;
        _ = self.advance(); // opening quote
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (self.pos >= self.src.len) return self.fail(line, col, "unterminated string literal");
            const c = self.peek();
            if (c == '"') {
                _ = self.advance();
                break;
            }
            if (c == '\n') return self.fail(line, col, "newline in string literal");
            if (c == '\\') {
                _ = self.advance();
                try self.lexEscape(line, col, &out);
            } else {
                _ = self.advance();
                out.append(self.alloc, c) catch return error.OutOfMemory;
            }
        }
        return .{
            .kind = .str_lit,
            .start = @intCast(start),
            .end = @intCast(self.pos),
            .line = line,
            .col = col,
            .str_val = out.items,
        };
    }

    fn lexChar(self: *Lexer) Error!Token {
        const line = self.line;
        const col = self.col;
        const start = self.pos;
        _ = self.advance(); // opening quote
        if (self.pos >= self.src.len) return self.fail(line, col, "unterminated character literal");
        var buf: std.ArrayList(u8) = .empty;
        if (self.peek() == '\\') {
            _ = self.advance();
            try self.lexEscape(line, col, &buf);
        } else {
            if (self.peek() == '\'' or self.peek() == '\n') return self.fail(line, col, "invalid character literal");
            buf.append(self.alloc, self.advance()) catch return error.OutOfMemory;
        }
        if (self.peek() != '\'') return self.fail(line, col, "character literal must contain one byte");
        _ = self.advance();
        return .{
            .kind = .char_lit,
            .start = @intCast(start),
            .end = @intCast(self.pos),
            .line = line,
            .col = col,
            .int_val = buf.items[0],
        };
    }

    fn lexNumber(self: *Lexer) Error!Token {
        const line = self.line;
        const col = self.col;
        const start = self.pos;
        var base: u64 = 10;
        if (self.peek() == '0' and (self.peekAt(1) == 'x' or self.peekAt(1) == 'X')) {
            base = 16;
            _ = self.advance();
            _ = self.advance();
        } else if (self.peek() == '0' and (self.peekAt(1) == 'b' or self.peekAt(1) == 'B')) {
            base = 2;
            _ = self.advance();
            _ = self.advance();
        }
        var value: u64 = 0;
        var digits: usize = 0;
        while (self.pos < self.src.len) {
            const c = self.peek();
            if (c == '_') {
                _ = self.advance();
                continue;
            }
            const d_opt: ?u64 = switch (base) {
                16 => if (hexVal(c)) |h| @as(u64, h) else null,
                10 => if (isDigit(c)) @as(u64, c - '0') else null,
                2 => if (c == '0' or c == '1') @as(u64, c - '0') else null,
                else => null,
            };
            const d = d_opt orelse break;
            if (value > (std.math.maxInt(u64) - d) / base) return self.fail(line, col, "integer literal overflow");
            value = value * base + d;
            digits += 1;
            _ = self.advance();
        }
        if (digits == 0) return self.fail(line, col, "invalid integer literal");
        if (self.pos < self.src.len and (isAlpha(self.peek()) or isDigit(self.peek()))) {
            return self.fail(line, col, "invalid suffix on integer literal");
        }
        return .{
            .kind = .int_lit,
            .start = @intCast(start),
            .end = @intCast(self.pos),
            .line = line,
            .col = col,
            .int_val = value,
        };
    }

    fn lexIdent(self: *Lexer) Token {
        const line = self.line;
        const col = self.col;
        const start = self.pos;
        while (self.pos < self.src.len and (isAlpha(self.peek()) or isDigit(self.peek()))) _ = self.advance();
        const end = self.pos;
        const text = self.src[start..end];
        const kind = keywordKind(text) orelse .ident;
        return .{
            .kind = kind,
            .start = @intCast(start),
            .end = @intCast(end),
            .line = line,
            .col = col,
        };
    }

    fn push(self: *Lexer, tok: Token) Error!void {
        self.toks.append(self.alloc, tok) catch return error.OutOfMemory;
    }

    fn lexOne(self: *Lexer) Error!void {
        const line = self.line;
        const col = self.col;
        const start = self.pos;
        const c = self.peek();
        if (isAlpha(c)) {
            try self.push(self.lexIdent());
            return;
        }
        if (isDigit(c)) {
            try self.push(try self.lexNumber());
            return;
        }
        switch (c) {
            '"' => {
                try self.push(try self.lexString());
                return;
            },
            '\'' => {
                try self.push(try self.lexChar());
                return;
            },
            else => {},
        }
        _ = self.advance();
        var kind: Kind = undefined;
        switch (c) {
            '(' => kind = .lparen,
            ')' => kind = .rparen,
            '{' => kind = .lbrace,
            '}' => kind = .rbrace,
            '[' => kind = .lbracket,
            ']' => kind = .rbracket,
            ';' => kind = .semi,
            ',' => kind = .comma,
            '?' => kind = .question,
            ':' => kind = .colon,
            '~' => kind = .tilde,
            '.' => kind = .dot,
            '+' => {
                if (self.peek() == '+') {
                    _ = self.advance();
                    kind = .plus_plus;
                } else if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .plus_eq;
                } else kind = .plus;
            },
            '-' => {
                if (self.peek() == '-') {
                    _ = self.advance();
                    kind = .minus_minus;
                } else if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .minus_eq;
                } else if (self.peek() == '>') {
                    _ = self.advance();
                    kind = .arrow;
                } else kind = .minus;
            },
            '*' => {
                if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .star_eq;
                } else kind = .star;
            },
            '/' => {
                if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .slash_eq;
                } else kind = .slash;
            },
            '%' => {
                if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .percent_eq;
                } else kind = .percent;
            },
            '&' => {
                if (self.peek() == '&') {
                    _ = self.advance();
                    kind = .andand;
                } else if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .amp_eq;
                } else kind = .amp;
            },
            '|' => {
                if (self.peek() == '|') {
                    _ = self.advance();
                    kind = .oror;
                } else if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .pipe_eq;
                } else kind = .pipe;
            },
            '^' => {
                if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .caret_eq;
                } else kind = .caret;
            },
            '!' => {
                if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .ne;
                } else kind = .bang;
            },
            '=' => {
                if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .eqeq;
                } else kind = .eq;
            },
            '<' => {
                if (self.peek() == '<') {
                    _ = self.advance();
                    if (self.peek() == '=') {
                        _ = self.advance();
                        kind = .shl_eq;
                    } else kind = .shl;
                } else if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .le;
                } else kind = .lt;
            },
            '>' => {
                if (self.peek() == '>') {
                    _ = self.advance();
                    if (self.peek() == '=') {
                        _ = self.advance();
                        kind = .shr_eq;
                    } else kind = .shr;
                } else if (self.peek() == '=') {
                    _ = self.advance();
                    kind = .ge;
                } else kind = .gt;
            },
            else => return self.fail(line, col, "unexpected character"),
        }
        try self.push(.{
            .kind = kind,
            .start = @intCast(start),
            .end = @intCast(self.pos),
            .line = line,
            .col = col,
        });
    }

    pub fn run(self: *Lexer) Error![]Token {
        while (true) {
            try self.skipTrivia();
            if (self.pos >= self.src.len) break;
            try self.lexOne();
            if (self.toks.items.len > 1_000_000) return self.fail(self.line, self.col, "too many tokens");
        }
        try self.push(.{ .kind = .eof, .start = @intCast(self.pos), .end = @intCast(self.pos), .line = self.line, .col = self.col });
        return self.toks.items;
    }
};

pub fn tokenize(alloc: Allocator, diag: *Diag, src: []const u8) Error![]Token {
    var lx = Lexer{ .alloc = alloc, .diag = diag, .src = src };
    return lx.run();
}
