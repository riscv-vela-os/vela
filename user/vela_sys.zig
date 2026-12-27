//! Minimal Vela OS syscall wrappers and ABI structs for native Zig tools
//! (vela-top / vela-ed).  Kept self-contained so these programs do not depend
//! on libc; shared between both tools.

const std = @import("std");

pub const SYS_fork = 1;
pub const SYS_exit = 2;
pub const SYS_wait = 3;
pub const SYS_pipe = 4;
pub const SYS_read = 5;
pub const SYS_kill = 6;
pub const SYS_exec = 7;
pub const SYS_fstat = 8;
pub const SYS_chdir = 9;
pub const SYS_dup = 10;
pub const SYS_getpid = 11;
pub const SYS_sbrk = 12;
pub const SYS_sleep = 13;
pub const SYS_uptime = 14;
pub const SYS_open = 15;
pub const SYS_write = 16;
pub const SYS_mknod = 17;
pub const SYS_unlink = 18;
pub const SYS_link = 19;
pub const SYS_mkdir = 20;
pub const SYS_close = 21;
pub const SYS_socket = 22;
pub const SYS_bind = 23;
pub const SYS_listen = 24;
pub const SYS_accept = 25;
pub const SYS_poll = 26;
pub const SYS_meminfo = 27;
pub const SYS_procinfo = 28;
pub const SYS_fsinfo = 29;
pub const SYS_pty = 30;
pub const SYS_ioctl = 31;
pub const SYS_connect = 32;
pub const SYS_rename = 33;
pub const SYS_lseek = 34;
pub const SYS_shutdown = 35;

pub const O_RDONLY: u32 = 0x000;
pub const O_WRONLY: u32 = 0x001;
pub const O_RDWR: u32 = 0x002;
pub const O_CREATE: u32 = 0x200;
pub const O_TRUNC: u32 = 0x400;

pub const T_DIR: u16 = 1;
pub const T_FILE: u16 = 2;
pub const T_DEVICE: u16 = 3;

pub const TCGETS: u32 = 0x5401;
pub const TCSETS: u32 = 0x5402;
pub const TCSETSW: u32 = 0x5403;
pub const TCSETSF: u32 = 0x5404;
pub const TIOCGPGRP: u32 = 0x540f;
pub const TIOCSPGRP: u32 = 0x5410;
pub const TIOCGWINSZ: u32 = 0x5413;
pub const TIOCSWINSZ: u32 = 0x5414;

pub const ICANON: u32 = 0x0002;
pub const ECHO: u32 = 0x0008;
pub const ISIG: u32 = 0x0001;
pub const FIONBIO: u32 = 0x5421;

pub const POLLIN: u16 = 0x0001;
pub const POLLOUT: u16 = 0x0004;
pub const POLLERR: u16 = 0x0008;
pub const POLLHUP: u16 = 0x0010;

pub const WinSize = extern struct {
    row: u16,
    col: u16,
    xpixel: u16,
    ypixel: u16,
};

/// Linux asm-generic struct termios layout (Vela PTYs match it).
pub const Termios = extern struct {
    iflag: u32,
    oflag: u32,
    cflag: u32,
    lflag: u32,
    line: u8,
    cc: [19]u8,
};

pub const PollFd = extern struct {
    fd: i32,
    events: u16,
    revents: u16,
};

pub const Stat = extern struct {
    dev: u32,
    inum: u32,
    typ: u16,
    nlink: u16,
    size: u64,
};

pub const MemInfo = extern struct {
    total_pages: u64,
    free_pages: u64,
    uptime_ticks: u64,
    ncpu: u32,
    nproc: u32,
    pad: u32,
};

pub const ProcInfo = extern struct {
    pid: i32,
    ppid: i32,
    state: i32,
    pad: i32,
    size: u64,
    cpu_ticks: u64,
    name: [16]u8,
};

pub const FsInfo = extern struct {
    total_blocks: u64,
    free_blocks: u64,
    block_size: u64,
    total_inodes: u32,
    free_inodes: u32,
    flags: u32,
};

inline fn syscall3(n: usize, a0: usize, a1: usize, a2: usize) isize {
    const ret: usize = asm volatile ("ecall"
        : [ret] "={a0}" (-> usize),
        : [num] "{a7}" (n),
          [a0] "{a0}" (a0),
          [a1] "{a1}" (a1),
          [a2] "{a2}" (a2),
        : .{ .memory = true });
    return @bitCast(ret);
}

fn syscall2(n: usize, a0: usize, a1: usize) isize {
    return syscall3(n, a0, a1, 0);
}

pub fn read(fd: i32, buf: []u8) isize {
    return syscall3(SYS_read, @intCast(fd), @intFromPtr(buf.ptr), buf.len);
}

pub fn write(fd: i32, data: []const u8) isize {
    return syscall3(SYS_write, @intCast(fd), @intFromPtr(data.ptr), data.len);
}

/// Write all bytes; retries on partial writes.  Negative result on error.
pub fn writeAll(fd: i32, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const r = write(fd, data[off..]);
        if (r <= 0) return false;
        off += @intCast(r);
    }
    return true;
}

pub fn openZ(path: [*:0]const u8, flags: u32) i32 {
    const r = syscall2(SYS_open, @intFromPtr(path), flags);
    if (r < 0) return -1;
    return @intCast(r);
}

pub fn close(fd: i32) void {
    _ = syscall2(SYS_close, @intCast(fd), 0);
}

pub fn fstat(fd: i32, st: *Stat) bool {
    return syscall2(SYS_fstat, @intCast(fd), @intFromPtr(st)) == 0;
}

pub fn unlinkZ(path: [*:0]const u8) bool {
    return syscall2(SYS_unlink, @intFromPtr(path), 0) == 0;
}

pub fn renameZ(old: [*:0]const u8, new: [*:0]const u8) bool {
    return syscall2(SYS_rename, @intFromPtr(old), @intFromPtr(new)) == 0;
}

pub fn lseek(fd: i32, offset: i64, whence: u32) isize {
    return syscall3(SYS_lseek, @intCast(fd), @bitCast(offset), whence);
}

pub fn ioctl(fd: i32, request: u32, arg: usize) i32 {
    const r = syscall3(SYS_ioctl, @intCast(fd), request, arg);
    return if (r < 0) -1 else 0;
}

pub fn getpid() i32 {
    return @intCast(syscall2(SYS_getpid, 0, 0));
}

pub fn sbrk(delta: isize) usize {
    const r = syscall2(SYS_sbrk, @bitCast(delta), 0);
    if (r < 0) return 0;
    return @intCast(r);
}

pub fn sleepTicks(ticks: i32) void {
    _ = syscall2(SYS_sleep, @intCast(ticks), 0);
}

pub fn uptimeTicks() u64 {
    return @intCast(syscall2(SYS_uptime, 0, 0));
}

/// Create an IPv4 TCP socket; returns fd or -1.
pub fn socket(domain: usize, sock_type: usize, proto: usize) i32 {
    const r = syscall3(SYS_socket, domain, sock_type, proto);
    if (r < 0) return -1;
    return @intCast(r);
}

pub fn bind(fd: i32, port: u16) bool {
    return syscall3(SYS_bind, @intCast(fd), port, 0) == 0;
}

pub fn listen(fd: i32, backlog: i32) bool {
    return syscall3(SYS_listen, @intCast(fd), @intCast(backlog), 0) == 0;
}

/// Blocking accept; returns new fd or -1.
pub fn accept(fd: i32) i32 {
    const r = syscall3(SYS_accept, @intCast(fd), 0, 0);
    if (r < 0) return -1;
    return @intCast(r);
}

/// Connect to an IPv4 address in host byte order; returns true on success.
pub fn connect(fd: i32, ip_host_order: u32, port: u16) bool {
    return syscall3(SYS_connect, @intCast(fd), ip_host_order, port) == 0;
}

pub fn shutdownWrite(fd: i32) bool {
    return syscall3(SYS_shutdown, @intCast(fd), 1, 0) == 0;
}

pub fn poll(fds: []PollFd, timeout_ticks: i32) i32 {
    const r = syscall3(SYS_poll, @intFromPtr(fds.ptr), fds.len, @bitCast(@as(isize, timeout_ticks)));
    if (r < 0) return -1;
    return @intCast(r);
}

pub fn meminfo(info: *MemInfo) bool {
    return syscall2(SYS_meminfo, @intFromPtr(info), 0) == 0;
}

pub fn procinfo(out: []ProcInfo) bool {
    return syscall3(SYS_procinfo, @intFromPtr(out.ptr), out.len, 0) >= 0;
}

pub fn fsinfo(info: *FsInfo) bool {
    return syscall2(SYS_fsinfo, @intFromPtr(info), 0) == 0;
}

pub fn exit(code: u8) noreturn {
    _ = syscall2(SYS_exit, code, 0);
    while (true) {}
}

/// True when fd refers to a Vela PTY (TCGETS succeeds).
pub fn isTty(fd: i32) bool {
    var t: Termios = undefined;
    return ioctl(fd, TCGETS, @intFromPtr(&t)) == 0;
}

pub fn tcget(fd: i32, t: *Termios) bool {
    return ioctl(fd, TCGETS, @intFromPtr(t)) == 0;
}

pub fn tcset(fd: i32, t: *const Termios) bool {
    return ioctl(fd, TCSETS, @intFromPtr(t)) == 0;
}
