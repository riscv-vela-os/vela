//! Vela OS metrics backend for vela-top.
//!
//! Data sources are the kernel's read-only meminfo/procinfo/fsinfo syscalls.
//! The kernel exposes no per-core CPU counters, load average or network/disk
//! byte counters, so CPU usage is derived from deltas of the per-process CPU
//! tick counters and per-core gauges show the system-wide average; network
//! and disk panels stay empty instead of inventing values.

const std = @import("std");
const sys = @import("vela_sys.zig");
const model = @import("model.zig");

const MAX_PROCS = 64;

const PrevProc = struct {
    pid: i32 = 0,
    ticks: u64 = 0,
};

var prev_uptime: u64 = 0;
var prev_valid: bool = false;
var prev_procs: [MAX_PROCS]PrevProc = @splat(.{});
var prev_count: usize = 0;
var proc_buf: [MAX_PROCS]sys.ProcInfo = undefined;

pub fn reset() void {
    prev_uptime = 0;
    prev_valid = false;
    prev_count = 0;
}

fn stateChar(s: i32) u8 {
    return switch (s) {
        2 => 'S', // sleeping
        3, 4 => 'R', // runnable / running
        5 => 'Z', // zombie
        1 => '?',
        else => '?',
    };
}

fn procCmp(_: void, a: model.ProcInfo, b: model.ProcInfo) bool {
    if (a.cpu_pct != b.cpu_pct) return a.cpu_pct > b.cpu_pct;
    return a.pid < b.pid;
}

pub fn collect(allocator: std.mem.Allocator, snap: *model.Snapshot) !void {
    snap.clear();
    snap.hostname.set("vela");
    // No wall clock in the Vela kernel; keep date/clock empty so the header
    // falls back to the version badge instead of displaying fake time.
    snap.load.running = 0;
    snap.load.total = 0;

    var mi: sys.MemInfo = std.mem.zeroes(sys.MemInfo);
    if (sys.meminfo(&mi)) {
        snap.mem.total_kb = mi.total_pages * 4;
        snap.mem.free_kb = mi.free_pages * 4;
        snap.mem.available_kb = mi.free_pages * 4;
        snap.uptime_s = @as(f64, @floatFromInt(mi.uptime_ticks)) / 100.0;
        snap.load.total = mi.nproc;
    }

    var fi: sys.FsInfo = std.mem.zeroes(sys.FsInfo);
    if (sys.fsinfo(&fi) and fi.total_blocks > 0) {
        const bs = if (fi.block_size > 0) fi.block_size else 1024;
        const total = fi.total_blocks * bs;
        const free = @min(fi.free_blocks * bs, total);
        var fs_info: model.FsInfo = .{
            .total_bytes = total,
            .free_bytes = free,
            .avail_bytes = free,
            .used_bytes = total - free,
            .read_only = false,
        };
        fs_info.mount.set("/");
        fs_info.fs_type.set(if ((fi.flags & 1) != 0) "vela-sd" else "vela-ram");
        try snap.filesystems.append(allocator, fs_info);
    }

    // Process table.  meminfo.nproc was sampled just above; a second meminfo
    // call here only refreshes the uptime tick baseline.
    const now_ticks: u64 = if (sys.meminfo(&mi)) mi.uptime_ticks else 0;
    _ = sys.procinfo(&proc_buf);
    const n: usize = if (mi.nproc <= MAX_PROCS) @intCast(mi.nproc) else MAX_PROCS;
    var dt: u64 = 0;
    if (prev_valid and now_ticks > prev_uptime) dt = now_ticks - prev_uptime;

    var new_prev: [MAX_PROCS]PrevProc = @splat(.{});
    var new_count: usize = 0;
    var busy_ticks: u64 = 0;
    var running: u32 = 0;
    for (proc_buf[0..n]) |p| {
        const ch = stateChar(p.state);
        var delta_ticks: u64 = 0;
        for (prev_procs[0..prev_count]) |pp| {
            if (pp.pid == p.pid) {
                if (p.cpu_ticks >= pp.ticks) delta_ticks = p.cpu_ticks - pp.ticks;
                break;
            }
        }
        var cpu_pct: f32 = 0;
        if (dt > 0 and delta_ticks > 0) {
            const pct = @as(f64, @floatFromInt(delta_ticks)) * 100.0 / @as(f64, @floatFromInt(dt));
            cpu_pct = @floatCast(@min(pct, 6400.0));
            busy_ticks +|= delta_ticks;
        }
        if (ch == 'R') running += 1;
        var name_len: usize = 0;
        while (name_len < p.name.len and p.name[name_len] != 0) name_len += 1;
        var info: model.ProcInfo = .{
            .pid = p.pid,
            .state = ch,
            .rss_bytes = p.size,
            .cpu_pct = cpu_pct,
            .threads = 1,
        };
        info.name.set(p.name[0..name_len]);
        try snap.procs.append(allocator, info);
        if (new_count < MAX_PROCS) {
            new_prev[new_count] = .{ .pid = p.pid, .ticks = p.cpu_ticks };
            new_count += 1;
        }
    }
    snap.proc_running = running;
    snap.load.running = running;
    snap.load.total = @intCast(if (n > 0) n else mi.nproc);
    // Vela does not expose load averages or per-core CPU counters; fields
    // stay zero and cores show the system-wide average from tick deltas.

    // Save the baseline for the next interval even if this sample is skipped.
    prev_procs = new_prev;
    prev_count = new_count;
    prev_uptime = now_ticks;
    const had_prev = prev_valid;
    prev_valid = true;

    // Insertion sort: std.mem.sort's block sort allocates a 512-element
    // scratch cache on the stack, which is far too large for Vela's 3-page
    // user stack when the element type is a full ProcInfo.
    var si: usize = 1;
    while (si < snap.procs.items.len) : (si += 1) {
        const cur = snap.procs.items[si];
        var sj: usize = si;
        while (sj > 0 and procCmp({}, cur, snap.procs.items[sj - 1])) : (sj -= 1) {
            snap.procs.items[sj] = snap.procs.items[sj - 1];
        }
        snap.procs.items[sj] = cur;
    }

    // CPU utilization estimate from process tick deltas.
    var usage: model.CpuUsage = .{};
    if (had_prev and dt > 0) {
        const ncpu: u64 = if (mi.ncpu > 0) mi.ncpu else 1;
        const capacity: f64 = @as(f64, @floatFromInt(dt)) * @as(f64, @floatFromInt(ncpu));
        var pct = @as(f64, @floatFromInt(busy_ticks)) * 100.0 / capacity;
        if (std.math.isNan(pct) or pct < 0) pct = 0;
        if (pct > 100) pct = 100;
        const total: f32 = @floatCast(pct);
        usage = .{
            .total = total,
            .user = total,
            .idle = 100.0 - total,
            .valid = true,
        };
    }
    snap.cpu_total = usage;
    const ncpu: usize = if (mi.ncpu > 0) mi.ncpu else 1;
    var ci: usize = 0;
    while (ci < ncpu) : (ci += 1) {
        try snap.cpu_cores.append(allocator, .{
            .id = @intCast(ci),
            .usage = usage,
        });
    }
}
