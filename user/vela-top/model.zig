//! Backend-agnostic metrics data model.
//!
//! A future Vela OS backend only needs to fill a `Snapshot`; nothing below
//! this layer knows about Linux or /proc. Variable-length collections are
//! unmanaged `std.ArrayList`s owned by the snapshot and reused across frames;
//! all names live in fixed inline buffers so sampling is allocation-light.

const std = @import("std");

pub const MAX_CORES: usize = 128;

/// Small inline string with a `len` byte. Max capacity is 255.
pub fn FixedStr(comptime cap: usize) type {
    comptime {
        if (cap == 0 or cap > 255) @compileError("FixedStr capacity must be 1..255");
    }
    return struct {
        buf: [cap]u8 = @splat(0),
        len: u8 = 0,

        const Self = @This();

        pub fn init(s: []const u8) Self {
            var out: Self = .{};
            out.set(s);
            return out;
        }

        pub fn set(self: *Self, s: []const u8) void {
            const n = @min(s.len, cap);
            @memcpy(self.buf[0..n], s[0..n]);
            self.len = @intCast(n);
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
        }

        pub fn eql(self: *const Self, s: []const u8) bool {
            return std.mem.eql(u8, self.slice(), s);
        }
    };
}

/// Raw CPU tick counters as found in `/proc/stat` (jiffies).
pub const CpuTimes = struct {
    user: u64 = 0,
    nice: u64 = 0,
    system: u64 = 0,
    idle: u64 = 0,
    iowait: u64 = 0,
    irq: u64 = 0,
    softirq: u64 = 0,
    steal: u64 = 0,

    pub fn total(self: CpuTimes) u64 {
        return self.user +| self.nice +| self.system +| self.idle +|
            self.iowait +| self.irq +| self.softirq +| self.steal;
    }

    pub fn idleAll(self: CpuTimes) u64 {
        return self.idle +| self.iowait;
    }
};

pub const CpuCoreTimes = struct {
    id: u32 = 0,
    times: CpuTimes = .{},
};

/// Derived CPU percentages (0..100). `valid` is false on the first sample or
/// when no ticks elapsed, in which case all values are zero.
pub const CpuUsage = struct {
    total: f32 = 0,
    user: f32 = 0,
    nice: f32 = 0,
    system: f32 = 0,
    idle: f32 = 0,
    iowait: f32 = 0,
    irq: f32 = 0,
    softirq: f32 = 0,
    steal: f32 = 0,
    valid: bool = false,
};

pub const CpuCore = struct {
    id: u32 = 0,
    usage: CpuUsage = .{},
};

pub const MemInfo = struct {
    total_kb: u64 = 0,
    free_kb: u64 = 0,
    /// `null` when /proc/meminfo has no MemAvailable field (old kernels).
    available_kb: ?u64 = null,
    buffers_kb: u64 = 0,
    cached_kb: u64 = 0,
    sreclaimable_kb: u64 = 0,
    shmem_kb: u64 = 0,
    swap_total_kb: u64 = 0,
    swap_free_kb: u64 = 0,

    /// Available memory, synthesizing free+buffers+cached when the kernel
    /// does not report MemAvailable.
    pub fn available(self: MemInfo) u64 {
        if (self.available_kb) |a| return @min(a, self.total_kb);
        return @min(self.free_kb +| self.buffers_kb +| self.cached_kb, self.total_kb);
    }

    pub fn usedKb(self: MemInfo) u64 {
        return self.total_kb -| self.available();
    }

    pub fn usedPct(self: MemInfo) f32 {
        if (self.total_kb == 0) return 0;
        const pct = @as(f64, @floatFromInt(self.usedKb())) * 100.0 / @as(f64, @floatFromInt(self.total_kb));
        return clampPctF(pct);
    }

    /// Reclaimable page cache shown as "cache" in the UI.
    pub fn cacheKb(self: MemInfo) u64 {
        const raw = self.cached_kb +| self.sreclaimable_kb;
        return raw -| self.shmem_kb;
    }

    pub fn swapUsedKb(self: MemInfo) u64 {
        return self.swap_total_kb -| self.swap_free_kb;
    }

    pub fn swapPct(self: MemInfo) f32 {
        if (self.swap_total_kb == 0) return 0;
        const pct = @as(f64, @floatFromInt(self.swapUsedKb())) * 100.0 / @as(f64, @floatFromInt(self.swap_total_kb));
        return clampPctF(pct);
    }
};

pub fn kbToBytes(kb: u64) u64 {
    return kb *| 1024;
}

pub const LoadAvg = struct {
    one: f32 = 0,
    five: f32 = 0,
    fifteen: f32 = 0,
    running: u32 = 0,
    total: u32 = 0,
};

pub const FsInfo = struct {
    mount: FixedStr(160) = .{},
    fs_type: FixedStr(24) = .{},
    total_bytes: u64 = 0,
    free_bytes: u64 = 0,
    avail_bytes: u64 = 0,
    used_bytes: u64 = 0,
    read_only: bool = false,

    pub fn usedPct(self: *const FsInfo) f32 {
        if (self.total_bytes == 0) return 0;
        const pct = @as(f64, @floatFromInt(self.used_bytes)) * 100.0 / @as(f64, @floatFromInt(self.total_bytes));
        return clampPctF(pct);
    }
};

pub const DiskInfo = struct {
    name: FixedStr(32) = .{},
    read_bps: f64 = 0,
    write_bps: f64 = 0,
    iops: f32 = 0,
    util_pct: f32 = 0,

    pub fn totalBps(self: *const DiskInfo) f64 {
        return self.read_bps + self.write_bps;
    }
};

pub const NetInfo = struct {
    name: FixedStr(32) = .{},
    rx_bps: f64 = 0,
    tx_bps: f64 = 0,
    rx_total: u64 = 0,
    tx_total: u64 = 0,
};

pub const ProcInfo = struct {
    pid: i32 = 0,
    name: FixedStr(64) = .{},
    state: u8 = '?',
    rss_bytes: u64 = 0,
    cpu_pct: f32 = 0,
    threads: u32 = 0,
};

pub const Snapshot = struct {
    hostname: FixedStr(64) = .{},
    date: FixedStr(10) = .{},
    clock: FixedStr(8) = .{},

    cpu_total: CpuUsage = .{},
    cpu_cores: std.ArrayList(CpuCore) = .empty,
    mem: MemInfo = .{},
    load: LoadAvg = .{},
    uptime_s: f64 = 0,

    filesystems: std.ArrayList(FsInfo) = .empty,
    disks: std.ArrayList(DiskInfo) = .empty,
    nets: std.ArrayList(NetInfo) = .empty,
    procs: std.ArrayList(ProcInfo) = .empty,
    proc_running: usize = 0,

    /// Reset every field but keep list capacity for the next sample.
    pub fn clear(self: *Snapshot) void {
        self.hostname.clear();
        self.date.clear();
        self.clock.clear();
        self.cpu_total = .{};
        self.cpu_cores.clearRetainingCapacity();
        self.mem = .{};
        self.load = .{};
        self.uptime_s = 0;
        self.filesystems.clearRetainingCapacity();
        self.disks.clearRetainingCapacity();
        self.nets.clearRetainingCapacity();
        self.procs.clearRetainingCapacity();
        self.proc_running = 0;
    }

    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        self.cpu_cores.deinit(allocator);
        self.filesystems.deinit(allocator);
        self.disks.deinit(allocator);
        self.nets.deinit(allocator);
        self.procs.deinit(allocator);
        self.* = .{};
    }
};

fn clampPctF(v: f64) f32 {
    if (std.math.isNan(v) or std.math.isInf(v) or v <= 0) return 0;
    if (v >= 100) return 100;
    return @floatCast(v);
}

test "MemInfo used/cache/swap math" {
    const mem = MemInfo{
        .total_kb = 8_000_000,
        .free_kb = 500_000,
        .available_kb = 2_000_000,
        .buffers_kb = 100_000,
        .cached_kb = 1_500_000,
        .sreclaimable_kb = 100_000,
        .shmem_kb = 200_000,
        .swap_total_kb = 2_000_000,
        .swap_free_kb = 1_500_000,
    };
    try std.testing.expectEqual(@as(u64, 2_000_000), mem.available());
    try std.testing.expectEqual(@as(u64, 6_000_000), mem.usedKb());
    try std.testing.expectEqual(@as(f32, 75.0), mem.usedPct());
    try std.testing.expectEqual(@as(u64, 1_400_000), mem.cacheKb());
    try std.testing.expectEqual(@as(u64, 500_000), mem.swapUsedKb());
    try std.testing.expectEqual(@as(f32, 25.0), mem.swapPct());

    // Missing MemAvailable falls back to free + buffers + cached.
    const legacy = MemInfo{ .total_kb = 1000, .free_kb = 100, .buffers_kb = 50, .cached_kb = 350 };
    try std.testing.expectEqual(@as(u64, 500), legacy.available());
    try std.testing.expectEqual(@as(u64, 500), legacy.usedKb());
    try std.testing.expectEqual(@as(f32, 50.0), legacy.usedPct());

    // Never underflows or reports >100%.
    const weird = MemInfo{ .total_kb = 100, .available_kb = 500, .swap_total_kb = 10, .swap_free_kb = 50 };
    try std.testing.expectEqual(@as(u64, 100), weird.available());
    try std.testing.expectEqual(@as(u64, 0), weird.usedKb());
    try std.testing.expectEqual(@as(u64, 0), weird.swapUsedKb());
    const empty = MemInfo{};
    try std.testing.expectEqual(@as(f32, 0), empty.usedPct());
    try std.testing.expectEqual(@as(f32, 0), empty.swapPct());
}

test "FixedStr truncates and compares" {
    var s = FixedStr(8){};
    s.set("hello");
    try std.testing.expectEqualStrings("hello", s.slice());
    try std.testing.expect(s.eql("hello"));
    s.set("0123456789");
    try std.testing.expectEqualStrings("01234567", s.slice());
    s.clear();
    try std.testing.expectEqual(@as(usize, 0), s.slice().len);
    try std.testing.expectEqual(@as(u64, 1024), kbToBytes(1));
    try std.testing.expectEqual(std.math.maxInt(u64), kbToBytes(std.math.maxInt(u64)));
}
