//! Vela OS entry point for the velac compiler (freestanding, no libc).
const std = @import("std");
const cli = @import("cli.zig");
const sys = @import("vela_sys.zig");
const vela_alloc = @import("vela_alloc.zig");

extern fn velac_call_on_stack(new_sp_top: usize, func: *const fn (usize, [*][*:0]u8) callconv(.c) noreturn, argc: usize, argv: [*][*:0]u8) noreturn;

const heap_stack_size: usize = 1024 * 1024;

fn writeAll(fd: i32, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const r = sys.write(fd, bytes[off..]);
        if (r <= 0) return;
        off += @intCast(r);
    }
}

const VelaCtx = struct {};

fn writeOut(ctx: *anyopaque, bytes: []const u8) void {
    _ = ctx;
    writeAll(1, bytes);
}
fn writeErr(ctx: *anyopaque, bytes: []const u8) void {
    _ = ctx;
    writeAll(2, bytes);
}

fn readFile(ctx: *anyopaque, alloc: std.mem.Allocator, path: [*:0]const u8, max_len: usize) ?[]u8 {
    _ = ctx;
    const fd = sys.openZ(path, sys.O_RDONLY);
    if (fd < 0) return null;
    defer sys.close(fd);
    var list: std.ArrayList(u8) = .empty;
    var buf: [2048]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &buf);
        if (n < 0) return null;
        if (n == 0) break;
        if (list.items.len + @as(usize, @intCast(n)) > max_len) return null;
        list.appendSlice(alloc, buf[0..@intCast(n)]) catch return null;
    }
    return list.items;
}

fn writeFile(ctx: *anyopaque, path: [*:0]const u8, data: []const u8) bool {
    _ = ctx;
    const flags: u32 = sys.O_WRONLY | sys.O_CREATE | sys.O_TRUNC;
    const fd = sys.openZ(path, flags);
    if (fd < 0) return false;
    var ok = true;
    var off: usize = 0;
    while (off < data.len) {
        const r = sys.write(fd, data[off..]);
        if (r <= 0) {
            ok = false;
            break;
        }
        off += @intCast(r);
    }
    sys.close(fd);
    if (!ok) _ = sys.unlinkZ(path);
    return ok;
}

export fn velac_compiler_main(argc: usize, argv: [*][*:0]u8) callconv(.c) noreturn {
    var arena = std.heap.ArenaAllocator.init(vela_alloc.allocator());
    var ctx: VelaCtx = .{};
    const plat = cli.Platform{
        .ctx = @ptrCast(&ctx),
        .writeOutFn = writeOut,
        .writeErrFn = writeErr,
        .readFileFn = readFile,
        .writeFileFn = writeFile,
    };
    const code = cli.run(arena.allocator(), argc, argv, plat);
    sys.exit(@intCast(code));
}

pub export fn main(argc: usize, argv: [*][*:0]u8) callconv(.c) noreturn {
    const base = sys.sbrk(@intCast(heap_stack_size));
    if (base == 0) {
        writeAll(2, "velac: error: cannot allocate compiler stack\n");
        sys.exit(71);
    }
    const top = (base + heap_stack_size) & ~@as(usize, 15);
    velac_call_on_stack(top, &velac_compiler_main, argc, argv);
}
