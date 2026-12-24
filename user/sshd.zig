//! xv6-zig SSH server user program.
//!
//! Speaks SSH-2 over the kernel's TCP stack, authenticates `root` with the
//! password `milkv` (the official Milk-V default; see sshd_password), and attaches channel data to a shell
//! process.  The protocol implementation lives in sshlib.zig and is shared
//! with the native host test harness.

const std = @import("std");
const sshlib = @import("sshlib.zig");

pub const sshd_password = "milkv";
pub const sshd_user = "root";

// ---------------------------------------------------------------------------
// Raw xv6 system calls
// ---------------------------------------------------------------------------

const SYS_fork = 1;
const SYS_exit = 2;
const SYS_wait = 3;
const SYS_pipe = 4;
const SYS_read = 5;
const SYS_kill = 6;
const SYS_exec = 7;
const SYS_dup = 10;
const SYS_getpid = 11;
const SYS_sleep = 13;
const SYS_uptime = 14;
const SYS_open = 15;
const SYS_write = 16;
const SYS_close = 21;
const SYS_socket = 22;
const SYS_bind = 23;
const SYS_listen = 24;
const SYS_accept = 25;
const SYS_poll = 26;

fn syscall3(n: usize, a0: usize, a1: usize, a2: usize) isize {
    const ret: usize = asm volatile ("ecall"
        : [ret] "={a0}" (-> usize),
        : [num] "{a7}" (n),
          [a0] "{a0}" (a0),
          [a1] "{a1}" (a1),
          [a2] "{a2}" (a2),
        : .{ .memory = true });
    return @bitCast(ret);
}

fn sysFork() isize {
    return syscall3(SYS_fork, 0, 0, 0);
}
fn sysExit(status: usize) noreturn {
    _ = syscall3(SYS_exit, status, 0, 0);
    while (true) {}
}
fn sysWait(addr: usize) isize {
    return syscall3(SYS_wait, addr, 0, 0);
}
fn sysPipe(fds: *[2]i32) isize {
    return syscall3(SYS_pipe, @intFromPtr(fds), 0, 0);
}
fn sysRead(fd: i32, buf: [*]u8, len: usize) isize {
    return syscall3(SYS_read, @intCast(fd), @intFromPtr(buf), len);
}
fn sysWrite(fd: i32, buf: [*]const u8, len: usize) isize {
    return syscall3(SYS_write, @intCast(fd), @intFromPtr(buf), len);
}
fn sysClose(fd: i32) void {
    _ = syscall3(SYS_close, @intCast(fd), 0, 0);
}
fn sysKill(pid: i32) void {
    _ = syscall3(SYS_kill, @intCast(pid), 0, 0);
}
fn sysExec(path: [*:0]const u8, argv: [*]const ?[*:0]const u8) isize {
    return syscall3(SYS_exec, @intFromPtr(path), @intFromPtr(argv), 0);
}
fn sysDup(fd: i32) isize {
    return syscall3(SYS_dup, @intCast(fd), 0, 0);
}
fn sysGetPid() i32 {
    return @intCast(syscall3(SYS_getpid, 0, 0, 0));
}
fn sysSleep(ticks: i32) void {
    _ = syscall3(SYS_sleep, @intCast(ticks), 0, 0);
}
fn sysUptime() u32 {
    return @intCast(syscall3(SYS_uptime, 0, 0, 0));
}
fn sysSocket(domain: usize, sock_type: usize, proto: usize) isize {
    return syscall3(SYS_socket, domain, sock_type, proto);
}
fn sysBind(fd: i32, port: u16) isize {
    return syscall3(SYS_bind, @intCast(fd), port, 0);
}
fn sysListen(fd: i32, backlog: i32) isize {
    return syscall3(SYS_listen, @intCast(fd), @intCast(backlog), 0);
}
fn sysAccept(fd: i32) isize {
    return syscall3(SYS_accept, @intCast(fd), 0, 0);
}

const PollFd = extern struct {
    fd: i32,
    events: u16,
    revents: u16,
};

fn sysPoll(fds: *[2]PollFd, nfds: i32, timeout_ticks: i32) isize {
    // Sign-extend through usize: -1 means "wait forever" to the kernel.
    const nfds_bits: usize = @bitCast(@as(isize, nfds));
    const timeout_bits: usize = @bitCast(@as(isize, timeout_ticks));
    return syscall3(SYS_poll, @intFromPtr(fds), nfds_bits, timeout_bits);
}

// ---------------------------------------------------------------------------
// Minimal panic handler (keeps std.debug/OS dependencies out of the binary)
// ---------------------------------------------------------------------------

pub const panic = std.debug.FullPanic(xv6Panic);

fn xv6Panic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = msg;
    _ = first_trace_addr;
    const text = "sshd: panic\n";
    _ = sysWrite(2, text.ptr, text.len);
    sysExit(99);
}

// ---------------------------------------------------------------------------
// Sys implementation for sshlib.Server
// ---------------------------------------------------------------------------

const POLLIN: u16 = 0x0001;

var seed_counter: u64 = 0x123456789abcdef0;

const Xv6Sys = struct {
    pub const Fd = i32;

    pub const Shell = struct {
        pid: i32,
        stdin_fd: i32,
        stdout_fd: i32,
        stdin_open: bool,
    };

    pub fn readSome(fd: Fd, buf: []u8) !usize {
        const r = sysRead(fd, buf.ptr, buf.len);
        if (r < 0) return error.ReadFailed;
        return @intCast(r);
    }

    pub fn writeAll(fd: Fd, data: []const u8) !void {
        var done: usize = 0;
        while (done < data.len) {
            const r = sysWrite(fd, data.ptr + done, data.len - done);
            if (r <= 0) return error.WriteFailed;
            done += @intCast(r);
        }
    }

    pub fn poll2(sock: Fd, sh: ?*Shell, timeout_ms: i32) !u8 {
        var fds: [2]PollFd = undefined;
        fds[0] = .{ .fd = sock, .events = POLLIN, .revents = 0 };
        var n: i32 = 1;
        if (sh) |s| {
            fds[1] = .{ .fd = s.stdout_fd, .events = POLLIN, .revents = 0 };
            n = 2;
        }
        // Kernel poll timeout is in 10 ms ticks.
        const ticks: i32 = if (timeout_ms < 0) -1 else @max(1, @divTrunc(timeout_ms + 9, 10));
        const r = sysPoll(&fds, n, ticks);
        if (r < 0) return error.PollFailed;

        var mask: u8 = 0;
        if (r > 0) {
            if (fds[0].revents != 0) mask |= 1;
            if (n == 2 and fds[1].revents != 0) mask |= 2;
        }
        return mask;
    }

    pub fn spawnShell(cmd: ?[]const u8) !Shell {
        var in_pipe: [2]i32 = .{ -1, -1 };
        var out_pipe: [2]i32 = .{ -1, -1 };
        if (sysPipe(&in_pipe) < 0) return error.PipeFailed;
        if (sysPipe(&out_pipe) < 0) {
            sysClose(in_pipe[0]);
            sysClose(in_pipe[1]);
            return error.PipeFailed;
        }

        const pid = sysFork();
        if (pid < 0) {
            sysClose(in_pipe[0]);
            sysClose(in_pipe[1]);
            sysClose(out_pipe[0]);
            sysClose(out_pipe[1]);
            return error.ForkFailed;
        }

        if (pid == 0) {
            // Child: wire up stdin/stdout/stderr.
            sysClose(in_pipe[1]);
            sysClose(out_pipe[0]);

            sysClose(0);
            const d0 = sysDup(in_pipe[0]);
            if (d0 != 0) sysExit(1);
            sysClose(in_pipe[0]);

            sysClose(1);
            const d1 = sysDup(out_pipe[1]);
            if (d1 != 1) sysExit(1);
            sysClose(2);
            const d2 = sysDup(1);
            if (d2 != 2) sysExit(1);
            sysClose(out_pipe[1]);

            // Do not leak the listener socket or any other descriptors.
            var fd: i32 = 3;
            while (fd < 16) : (fd += 1) sysClose(fd);

            if (cmd) |command| {
                var cmd_buf: [1024]u8 = undefined;
                const n = @min(command.len, cmd_buf.len - 1);
                @memcpy(cmd_buf[0..n], command[0..n]);
                cmd_buf[n] = 0;
                const cmd_ptr: [*:0]const u8 = @ptrCast(&cmd_buf);
                const argv = [_:null]?[*:0]const u8{ "sh", "-c", cmd_ptr, null };
                _ = sysExec("sh", &argv);
            } else {
                const argv = [_:null]?[*:0]const u8{ "sh", null };
                _ = sysExec("sh", &argv);
            }
            sysExit(127);
        }

        // Parent.
        sysClose(in_pipe[0]);
        sysClose(out_pipe[1]);
        return .{
            .pid = @intCast(pid),
            .stdin_fd = in_pipe[1],
            .stdout_fd = out_pipe[0],
            .stdin_open = true,
        };
    }

    pub fn shellRead(sh: *Shell, buf: []u8) !usize {
        const r = sysRead(sh.stdout_fd, buf.ptr, buf.len);
        if (r < 0) return error.ReadFailed;
        return @intCast(r);
    }

    pub fn shellWrite(sh: *Shell, data: []const u8) !void {
        if (!sh.stdin_open) return error.Closed;
        var done: usize = 0;
        while (done < data.len) {
            const r = sysWrite(sh.stdin_fd, data.ptr + done, data.len - done);
            if (r <= 0) return error.WriteFailed;
            done += @intCast(r);
        }
    }

    pub fn shellCloseWrite(sh: *Shell) void {
        if (sh.stdin_open) {
            sysClose(sh.stdin_fd);
            sh.stdin_open = false;
        }
    }

    pub fn shellKill(sh: *Shell) void {
        sysKill(sh.pid);
    }

    pub fn shellClose(sh: *Shell) void {
        shellCloseWrite(sh);
        if (sh.stdout_fd >= 0) {
            sysClose(sh.stdout_fd);
            sh.stdout_fd = -1;
        }
    }

    pub fn randomSeed() [32]u8 {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        seed_counter +%= 1;
        const ctr = seed_counter;
        const up = sysUptime();
        const pid = sysGetPid();
        const frame = @frameAddress();
        h.update(std.mem.asBytes(&ctr));
        h.update(std.mem.asBytes(&up));
        h.update(std.mem.asBytes(&pid));
        h.update(std.mem.asBytes(&frame));
        const salt = "xv6-zig sshd seed";
        h.update(salt);
        var out: [32]u8 = undefined;
        h.final(&out);
        return out;
    }

    pub fn log(comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
        _ = sysWrite(2, msg.ptr, msg.len);
    }
};

var server: sshlib.Server(Xv6Sys) = undefined;

fn serveConnection(conn: i32) void {
    server.run(conn, sshd_password);
    sysClose(conn);
    // Reap the shell child (or return immediately if none was started).
    while (true) {
        const r = sysWait(0);
        if (r <= 0) break;
    }
}

pub export fn main(argc: usize, argv: [*][*:0]u8) callconv(.c) noreturn {
    _ = argc;
    _ = argv;

    const listener = sysSocket(2, 1, 0); // AF_INET, SOCK_STREAM
    if (listener < 0) {
        Xv6Sys.log("sshd: socket() failed", .{});
        sysExit(1);
    }
    if (sysBind(@intCast(listener), 22) < 0) {
        Xv6Sys.log("sshd: bind(22) failed", .{});
        sysExit(1);
    }
    if (sysListen(@intCast(listener), 4) < 0) {
        Xv6Sys.log("sshd: listen() failed", .{});
        sysExit(1);
    }
    Xv6Sys.log("sshd: listening on port 22 (user root, password milkv)", .{});

    while (true) {
        const conn = sysAccept(@intCast(listener));
        if (conn < 0) {
            sysSleep(1);
            continue;
        }
        serveConnection(@intCast(conn));
    }
}
