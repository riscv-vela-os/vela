//! Compilation pipeline driver (frontend -> IR -> optimization -> registers -> code -> ELF).
const std = @import("std");
const util = @import("util.zig");
const diag_mod = @import("diag.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const C = @import("compiler.zig");
const gen = @import("compiler_gen.zig");
const codegen = @import("codegen.zig");
const elf = @import("elf.zig");

const Allocator = util.Allocator;
const Error = util.Error;
const Diag = diag_mod.Diag;

pub const runtime_src = @embedFile("runtime.vl");

pub const FrontOutput = struct {
    compiler: *C.Compiler,
    out: C.CompileOutput,
};

pub fn frontend(alloc: Allocator, diag: *Diag, rt_src: []const u8, user_src: []const u8) Error!FrontOutput {
    const comp = alloc.create(C.Compiler) catch return error.OutOfMemory;
    comp.* = try C.create(alloc, diag);
    if (rt_src.len > 0) {
        const rtoks = try lexer.tokenize(alloc, diag, rt_src);
        const rprog = try parser.parse(alloc, diag, rt_src, rtoks);
        try comp.registerProgram(rprog, true);
    }
    const toks = try lexer.tokenize(alloc, diag, user_src);
    const prog = try parser.parse(alloc, diag, user_src, toks);
    try comp.registerProgram(prog, false);
    try comp.finalizeGlobals();
    const out = try gen.generateAll(comp);
    return .{ .compiler = comp, .out = out };
}

pub fn compileToElf(alloc: Allocator, diag: *Diag, user_src: []const u8) Error![]u8 {
    const fo = try frontend(alloc, diag, runtime_src, user_src);
    const em = try codegen.emitProgram(alloc, diag, &fo.out);
    return elf.build(alloc, &em);
}
