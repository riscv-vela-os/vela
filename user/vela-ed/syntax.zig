//! Lightweight line-level syntax highlighting for Zig and C-family files.
//!
//! This is intentionally small and allocation-free: the renderer only needs to
//! colour the visible part of a file, and the editor remains fully usable
//! without a parser.  Comments/strings that span multiple lines are highlighted
//! per line rather than with cross-line state.

const std = @import("std");

pub const Lang = enum { none, zig, c };

pub const TokenKind = enum(u8) {
    normal,
    keyword,
    type_name,
    string,
    comment,
    number,
    preprocessor,
    constant,
};

pub const Token = struct {
    start: usize,
    end: usize,
    kind: TokenKind,
};

pub fn langForFilename(name: ?[]const u8) Lang {
    const n = name orelse return .none;
    const dot = std.mem.findScalarLast(u8, n, '.') orelse return .none;
    const ext = n[dot + 1 ..];
    if (std.ascii.eqlIgnoreCase(ext, "zig")) return .zig;
    if (std.ascii.eqlIgnoreCase(ext, "c") or std.ascii.eqlIgnoreCase(ext, "h")) return .c;
    return .none;
}

const zig_keywords = [_][]const u8{
    "align",  "allowzero",   "and",            "anyframe", "anytype",     "asm",
    "async",  "await",       "break",          "callconv", "catch",       "comptime",
    "const",  "continue",    "defer",          "else",     "enum",        "errdefer",
    "error",  "export",      "extern",         "fn",       "for",         "if",
    "inline", "linksection", "noalias",        "noinline", "nosuspend",   "opaque",
    "or",     "orelse",      "packed",         "pub",      "resume",      "return",
    "struct", "suspend",     "switch",         "test",     "threadlocal", "try",
    "union",  "unreachable", "usingnamespace", "var",      "volatile",    "while",
};

const zig_types = [_][]const u8{
    "anyerror", "bool",     "c_char",         "c_int",        "c_long", "c_short", "c_uint",
    "c_ulong",  "c_ushort", "comptime_float", "comptime_int", "f16",    "f32",     "f64",
    "f80",      "f128",     "i8",             "i16",          "i32",    "i64",     "i128",
    "isize",    "noreturn", "type",           "u8",           "u16",    "u32",     "u64",
    "u128",     "usize",    "void",
};

const zig_constants = [_][]const u8{ "true", "false", "null", "undefined" };

const c_keywords = [_][]const u8{
    "auto",     "break",     "case",           "const",         "continue", "default",  "do",
    "else",     "enum",      "extern",         "for",           "goto",     "if",       "inline",
    "register", "restrict",  "return",         "sizeof",        "static",   "struct",   "switch",
    "typedef",  "union",     "volatile",       "while",         "_Alignas", "_Alignof", "_Atomic",
    "_Generic", "_Noreturn", "_Static_assert", "_Thread_local", "true",     "false",
};

const c_types = [_][]const u8{
    "bool",      "char",      "double", "float",   "int",     "long",    "short",
    "signed",    "unsigned",  "void",   "size_t",  "ssize_t", "uint8_t", "uint16_t",
    "uint32_t",  "uint64_t",  "int8_t", "int16_t", "int32_t", "int64_t", "intptr_t",
    "uintptr_t", "ptrdiff_t", "FILE",
};

const c_constants = [_][]const u8{ "NULL", "EOF", "stdin", "stdout", "stderr" };

fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, word)) return true;
    }
    return false;
}

fn pushToken(out: []Token, n: *usize, start: usize, end: usize, kind: TokenKind) void {
    if (end <= start) return;
    if (n.* >= out.len) return;
    if (n.* > 0) {
        const prev = &out[n.* - 1];
        if (prev.kind == kind and prev.end == start) {
            prev.end = end;
            return;
        }
    }
    out[n.*] = .{ .start = start, .end = end, .kind = kind };
    n.* += 1;
}

fn isIdentStart(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '_' or b >= 0x80;
}

fn isIdentCont(b: u8) bool {
    return isIdentStart(b) or (b >= '0' and b <= '9');
}

fn tokenizeC(line: []const u8, out: []Token) []Token {
    var n: usize = 0;
    var pos: usize = 0;
    // Preprocessor directive: '#' is the first non-blank character.
    const first = std.mem.trimStart(u8, line, " \t");
    const first_idx = line.len - first.len;
    if (first_idx < line.len and line[first_idx] == '#') {
        pushToken(out, &n, first_idx, line.len, .preprocessor);
        return out[0..n];
    }
    while (pos < line.len) {
        const b = line[pos];
        if (b == ' ' or b == '\t' or b == '\r') {
            pos += 1;
            continue;
        }
        if (b == '/' and pos + 1 < line.len and line[pos + 1] == '/') {
            pushToken(out, &n, pos, line.len, .comment);
            break;
        }
        if (b == '/' and pos + 1 < line.len and line[pos + 1] == '*') {
            const close = std.mem.findPos(u8, line, pos + 2, "*/");
            const end = if (close) |idx| idx + 2 else line.len;
            pushToken(out, &n, pos, end, .comment);
            pos = end;
            continue;
        }
        if (b == '"' or b == '\'') {
            const end = scanQuoted(line, pos, b);
            pushToken(out, &n, pos, end, .string);
            pos = end;
            continue;
        }
        if ((b >= '0' and b <= '9') or (b == '.' and pos + 1 < line.len and line[pos + 1] >= '0' and line[pos + 1] <= '9')) {
            const end = scanNumber(line, pos);
            pushToken(out, &n, pos, end, .number);
            pos = end;
            continue;
        }
        if (isIdentStart(b)) {
            const start = pos;
            pos += 1;
            while (pos < line.len and isIdentCont(line[pos])) pos += 1;
            const word = line[start..pos];
            const kind: TokenKind = if (inList(&c_types, word))
                .type_name
            else if (inList(&c_keywords, word))
                .keyword
            else if (inList(&c_constants, word))
                .constant
            else
                .normal;
            if (kind != .normal) pushToken(out, &n, start, pos, kind);
            continue;
        }
        pos += 1;
    }
    return out[0..n];
}

pub fn tokenizeLine(line: []const u8, lang: Lang, out: []Token) []Token {
    if (lang == .none or line.len == 0) return out[0..0];
    if (lang == .c) return tokenizeC(line, out);

    var n: usize = 0;
    var pos: usize = 0;
    while (pos < line.len) {
        const b = line[pos];
        if (b == ' ' or b == '\t' or b == '\r') {
            pos += 1;
            continue;
        }
        if (b == '/' and pos + 1 < line.len and line[pos + 1] == '/') {
            pushToken(out, &n, pos, line.len, .comment);
            break;
        }
        if (b == '\\' and pos + 1 < line.len and line[pos + 1] == '\\') {
            pushToken(out, &n, pos, line.len, .string);
            break;
        }
        if (b == '"' or b == '\'') {
            const end = scanQuoted(line, pos, b);
            pushToken(out, &n, pos, end, .string);
            pos = end;
            continue;
        }
        if (b >= '0' and b <= '9') {
            const end = scanNumber(line, pos);
            pushToken(out, &n, pos, end, .number);
            pos = end;
            continue;
        }
        if (b == '@' and pos + 1 < line.len and isIdentStart(line[pos + 1])) {
            const start = pos;
            pos += 2;
            while (pos < line.len and isIdentCont(line[pos])) pos += 1;
            pushToken(out, &n, start, pos, .constant);
            continue;
        }
        if (isIdentStart(b)) {
            const start = pos;
            pos += 1;
            while (pos < line.len and isIdentCont(line[pos])) pos += 1;
            const word = line[start..pos];
            const kind: TokenKind = if (inList(&zig_types, word))
                .type_name
            else if (inList(&zig_keywords, word))
                .keyword
            else if (inList(&zig_constants, word))
                .constant
            else
                .normal;
            if (kind != .normal) pushToken(out, &n, start, pos, kind);
            continue;
        }
        pos += 1;
    }
    return out[0..n];
}

fn scanQuoted(line: []const u8, start: usize, quote: u8) usize {
    var i = start + 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\') {
            i += 1;
            continue;
        }
        if (line[i] == quote) return i + 1;
    }
    return line.len;
}

fn scanNumber(line: []const u8, start: usize) usize {
    var i = start;
    if (line[i] == '0' and i + 1 < line.len) {
        const n = line[i + 1];
        if (n == 'x' or n == 'X' or n == 'b' or n == 'B' or n == 'o' or n == 'O') {
            i += 2;
            while (i < line.len and (isIdentCont(line[i]) or line[i] == '.')) : (i += 1) {}
            return i;
        }
    }
    while (i < line.len and ((line[i] >= '0' and line[i] <= '9') or line[i] == '_')) : (i += 1) {}
    if (i < line.len and line[i] == '.' and !(i + 1 < line.len and line[i + 1] == '.')) {
        i += 1;
        while (i < line.len and ((line[i] >= '0' and line[i] <= '9') or line[i] == '_')) : (i += 1) {}
    }
    if (i < line.len and (line[i] == 'e' or line[i] == 'E' or line[i] == 'p' or line[i] == 'P')) {
        const save = i;
        i += 1;
        if (i < line.len and (line[i] == '+' or line[i] == '-')) i += 1;
        var digits: usize = 0;
        while (i < line.len and ((line[i] >= '0' and line[i] <= '9') or line[i] == '_')) : (i += 1) digits += 1;
        if (digits == 0) i = save;
    }
    // Type suffixes such as u32, i64, f64, UL, etc.
    while (i < line.len and isIdentCont(line[i])) : (i += 1) {}
    return i;
}

fn tokenText(line: []const u8, t: Token) []const u8 {
    return line[t.start..t.end];
}

test "lang detection by extension" {
    try std.testing.expectEqual(Lang.zig, langForFilename("src/main.zig"));
    try std.testing.expectEqual(Lang.zig, langForFilename("MAIN.ZIG"));
    try std.testing.expectEqual(Lang.c, langForFilename("foo.c"));
    try std.testing.expectEqual(Lang.c, langForFilename("foo.h"));
    try std.testing.expectEqual(Lang.none, langForFilename("README.md"));
    try std.testing.expectEqual(Lang.none, langForFilename("Makefile"));
    try std.testing.expectEqual(Lang.none, langForFilename(null));
}

test "zig tokenizer highlights comments, strings, numbers and keywords" {
    const src = "pub fn add(x: u32) u32 { // sum";
    var toks: [64]Token = undefined;
    const ts = tokenizeLine(src, .zig, &toks);
    var saw_pub = false;
    var saw_fn = false;
    var saw_u32: usize = 0;
    var saw_comment = false;
    for (ts) |t| {
        const text = tokenText(src, t);
        if (std.mem.eql(u8, text, "pub")) {
            try std.testing.expectEqual(TokenKind.keyword, t.kind);
            saw_pub = true;
        } else if (std.mem.eql(u8, text, "fn")) {
            try std.testing.expectEqual(TokenKind.keyword, t.kind);
            saw_fn = true;
        } else if (std.mem.eql(u8, text, "u32")) {
            try std.testing.expectEqual(TokenKind.type_name, t.kind);
            saw_u32 += 1;
        } else if (std.mem.eql(u8, text, "// sum")) {
            try std.testing.expectEqual(TokenKind.comment, t.kind);
            saw_comment = true;
        } else if (std.mem.eql(u8, text, "add")) {
            try std.testing.expectEqual(TokenKind.normal, t.kind);
        }
    }
    try std.testing.expect(saw_pub and saw_fn);
    try std.testing.expectEqual(@as(usize, 2), saw_u32);
    try std.testing.expect(saw_comment);

    const s2 = "const s = \"hello \\\"world\\\"\"; var n: usize = 0x1F + 42;";
    const ts2 = tokenizeLine(s2, .zig, &toks);
    var saw_string = false;
    var numbers: usize = 0;
    for (ts2) |t| {
        const text = tokenText(s2, t);
        if (std.mem.eql(u8, text, "\"hello \\\"world\\\"\"")) {
            try std.testing.expectEqual(TokenKind.string, t.kind);
            saw_string = true;
        }
        if (t.kind == .number) numbers += 1;
    }
    try std.testing.expect(saw_string);
    try std.testing.expectEqual(@as(usize, 2), numbers);
}

test "c tokenizer highlights preprocessor, keywords, types and strings" {
    var toks: [64]Token = undefined;
    const inc = "#include <stdio.h>";
    const t1 = tokenizeLine(inc, .c, &toks);
    try std.testing.expectEqual(@as(usize, 1), t1.len);
    try std.testing.expectEqual(TokenKind.preprocessor, t1[0].kind);
    try std.testing.expectEqualStrings(inc, inc[t1[0].start..t1[0].end]);

    const src = "static int main(void) { return 0; /* done */ }";
    const ts = tokenizeLine(src, .c, &toks);
    var saw_static = false;
    var saw_int = false;
    var saw_void = false;
    var saw_comment = false;
    var saw_zero = false;
    for (ts) |t| {
        const text = src[t.start..t.end];
        if (std.mem.eql(u8, text, "static")) {
            try std.testing.expectEqual(TokenKind.keyword, t.kind);
            saw_static = true;
        } else if (std.mem.eql(u8, text, "int")) {
            try std.testing.expectEqual(TokenKind.type_name, t.kind);
            saw_int = true;
        } else if (std.mem.eql(u8, text, "void")) {
            try std.testing.expectEqual(TokenKind.type_name, t.kind);
            saw_void = true;
        } else if (std.mem.eql(u8, text, "/* done */")) {
            try std.testing.expectEqual(TokenKind.comment, t.kind);
            saw_comment = true;
        } else if (std.mem.eql(u8, text, "0")) {
            try std.testing.expectEqual(TokenKind.number, t.kind);
            saw_zero = true;
        }
    }
    try std.testing.expect(saw_static and saw_int and saw_void and saw_comment and saw_zero);
}

test "tokenizer output truncates safely for tiny buffers" {
    var one: [1]Token = undefined;
    const ts = tokenizeLine("const a = 1; const b = 2;", .zig, &one);
    try std.testing.expectEqual(@as(usize, 1), ts.len);
    try std.testing.expectEqual(TokenKind.keyword, ts[0].kind);
    const none = tokenizeLine("anything", .none, &one);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}
