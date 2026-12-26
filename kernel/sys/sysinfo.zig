//! System information syscalls used by top, ps, free and df.

const std = @import("std");

const disk = @import("../driver/disk.zig");
const fs = @import("../fs/fs.zig");
const kmem = @import("../memory/kmem.zig");
const param = @import("../param.zig");
const Process = @import("../process/Process.zig");
const Cpu = @import("../process/Cpu.zig");
const syscall = @import("syscall.zig");
const trap = @import("../trap.zig");
const vm = @import("../memory/vm.zig");

/// Layout must match struct meminfo in user/user.h.
pub const MemInfo = extern struct {
    total_pages: u64,
    free_pages: u64,
    uptime_ticks: u64,
    ncpu: u32,
    nproc: u32,
    pad: u32,
};

const Error = error{
    InvalidUserBuffer,
};

fn copyToUser(addr: u64, bytes: []const u8) !void {
    const proc = Process.current() catch return Error.InvalidUserBuffer;
    if (proc.page_table == null) return Error.InvalidUserBuffer;
    try vm.uvm.copyFromKernel(proc.page_table.?, addr, bytes.ptr, bytes.len);
}

pub fn meminfo() !u64 {
    const addr = syscall.argument.as(u64, 0);
    const mem = kmem.stats();

    trap.ticks_lock.acquire();
    const ticks = trap.ticks;
    trap.ticks_lock.release();

    var info = MemInfo{
        .total_pages = mem.total_pages,
        .free_pages = mem.free_pages,
        .uptime_ticks = ticks,
        .ncpu = @max(Cpu.onlineCount(), 1),
        .nproc = 0,
        .pad = 0,
    };

    var scratch: [param.n_proc]Process.ProcInfo = undefined;
    info.nproc = @intCast(Process.collectInfo(&scratch));

    try copyToUser(addr, std.mem.asBytes(&info));
    return 0;
}

pub fn procinfo() !u64 {
    const addr = syscall.argument.as(u64, 0);
    const max: i32 = syscall.argument.as(i32, 1);
    if (max < 0) return Error.InvalidUserBuffer;
    const cap: usize = @min(@as(usize, @intCast(max)), param.n_proc);

    var table: [param.n_proc]Process.ProcInfo = undefined;
    const total = Process.collectInfo(&table);
    const n = @min(total, cap);
    if (n > 0) {
        const bytes = std.mem.sliceAsBytes(table[0..n]);
        try copyToUser(addr, bytes);
    }
    return @intCast(total);
}

pub fn fsinfo() !u64 {
    const addr = syscall.argument.as(u64, 0);
    var info = fs.info();
    if (disk.isPersistent()) info.flags |= 1;
    try copyToUser(addr, std.mem.asBytes(&info));
    return 0;
}
