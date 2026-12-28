//! Shared command-line front-end for velac (host and Vela builds).
const std = @import("std");
const util = @import("util.zig");
const diag_mod = @import("diag.zig");
const compile = @import("compile.zig");

const Allocator = util.Allocator;
const Diag = diag_mod.Diag;

pub const version_text = "velac 0.1.0 (VelaLang for Vela OS)";

pub const Platform = struct {
    ctx: *anyopaque,
    writeOutFn: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    writeErrFn: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    /// Read a whole file (up to max_len bytes); null on error/too large.
    readFileFn: *const fn (ctx: *anyopaque, alloc: Allocator, path: [*:0]const u8, max_len: usize) ?[]u8,
    /// Write a whole file; returns false on error.
    writeFileFn: *const fn (ctx: *anyopaque, path: [*:0]const u8, data: []const u8) bool,
};

const usage_text =
    \\Usage: velac [OPTIONS] <file.vl>
    \\
    \\VelaLang compiler for Vela OS (RISC-V RV64IM, static ELF output).
    \\
    \\Options:
    \\  -o <file>     Output executable path (default: input without ".vl")
    \\  -h, --help    Show this help
    \\  --version     Show version
    \\
    \\The compiler embeds the VelaLang standard runtime.  See the vela-lang
    \\documentation for the language reference and standard library.
    \\
;

fn cstrLen(s: [*:0]const u8) usize {
    var n: usize = 0;
    while (s[n] != 0) n += 1;
    return n;
}
fn cstrSlice(s: [*:0]const u8) []const u8 {
    return s[0..cstrLen(s)];
}
fn argEq(a: [*:0]const u8, b: []const u8) bool {
    return std.mem.eql(u8, cstrSlice(a), b);
}

const ErrCtx = struct {
    plat: *const Platform,
    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const self: *ErrCtx = @ptrCast(@alignCast(ctx));
        self.plat.writeErrFn(self.plat.ctx, bytes);
    }
};

pub fn run(alloc: Allocator, argc: usize, argv: [*][*:0]u8, plat: Platform) u8 {
    var out_path: ?[*:0]const u8 = null;
    var in_path: ?[*:0]const u8 = null;
    var i: usize = 1;
    while (i < argc) : (i += 1) {
        const arg: [*:0]const u8 = argv[i];
        if (argEq(arg, "-h") or argEq(arg, "--help")) {
            plat.writeOutFn(plat.ctx, usage_text);
            return 0;
        }
        if (argEq(arg, "--version")) {
            plat.writeOutFn(plat.ctx, version_text);
            plat.writeOutFn(plat.ctx, "\n");
            return 0;
        }
        if (argEq(arg, "-o")) {
            i += 1;
            if (i >= argc) {
                plat.writeErrFn(plat.ctx, "velac: error: -o requires an argument\n");
                return 1;
            }
            out_path = argv[i];
            continue;
        }
        if (cstrLen(arg) > 0 and arg[0] == '-') {
            plat.writeErrFn(plat.ctx, "velac: error: unknown option (try --help)\n");
            return 1;
        }
        if (in_path != null) {
            plat.writeErrFn(plat.ctx, "velac: error: multiple input files are not supported\n");
            return 1;
        }
        in_path = arg;
    }
    const input = in_path orelse {
        plat.writeErrFn(plat.ctx, "velac: error: no input file (try --help)\n");
        return 1;
    };

    // Default output path: strip a trailing ".vl", else append ".out".
    var default_out_buf: [512]u8 = undefined;
    var chosen_out: [*:0]const u8 = undefined;
    if (out_path) |op| {
        chosen_out = op;
    } else {
        const in_s = cstrSlice(input);
        if (in_s.len >= 3 and std.mem.eql(u8, in_s[in_s.len - 3 ..], ".vl") and in_s.len - 3 < default_out_buf.len) {
            @memcpy(default_out_buf[0 .. in_s.len - 3], in_s[0 .. in_s.len - 3]);
            default_out_buf[in_s.len - 3] = 0;
            chosen_out = @ptrCast(&default_out_buf);
        } else if (in_s.len + 4 < default_out_buf.len) {
            @memcpy(default_out_buf[0..in_s.len], in_s);
            @memcpy(default_out_buf[in_s.len .. in_s.len + 4], ".out");
            default_out_buf[in_s.len + 4] = 0;
            chosen_out = @ptrCast(&default_out_buf);
        } else {
            plat.writeErrFn(plat.ctx, "velac: error: cannot derive output path; use -o <file>\n");
            return 1;
        }
    }

    if (std.mem.eql(u8, cstrSlice(input), cstrSlice(chosen_out))) {
        plat.writeErrFn(plat.ctx, "velac: error: output path must differ from input path\n");
        return 1;
    }

    const src = plat.readFileFn(plat.ctx, alloc, input, 1024 * 1024) orelse {
        plat.writeErrFn(plat.ctx, "velac: error: cannot read input file (or file exceeds 1 MiB)\n");
        return 1;
    };

    // Diagnostics write to stderr through the platform callback.
    var ectx = ErrCtx{ .plat = &plat };
    var diag = Diag{
        .alloc = alloc,
        .writer = .{ .ctx = @ptrCast(&ectx), .writeFn = ErrCtx.write },
        .source_name = cstrSlice(input),
    };
    const elf = compile.compileToElf(alloc, &diag, src) catch |e| {
        if (e == error.OutOfMemory) {
            plat.writeErrFn(plat.ctx, "velac: error: out of memory\n");
        } else if (diag.error_count == 0) {
            diag.errorNoPos("compilation failed");
        }
        return 1;
    };
    if (!plat.writeFileFn(plat.ctx, chosen_out, elf)) {
        diag.errorNoPos("cannot write output file");
        return 1;
    }
    return 0;
}
