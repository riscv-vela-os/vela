//! vela SSH server user program.
//!
//! Speaks SSH-2 over the kernel's TCP stack, authenticates `root` with the
//! password `milkv` (the official Milk-V default; see sshd_password), and
//! provides:
//!   * session channels (interactive shell / exec / pty via a kernel PTY)
//!   * SFTP subsystem and legacy SCP (via the built-in `scp` command)
//!   * direct-tcpip / tcpip-forward remote port forwarding
//!   * client- and server-initiated rekeying
//!
//! The protocol implementation lives in sshlib.zig and is shared with the
//! native host test harness.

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
const SYS_fstat = 8;
const SYS_dup = 10;
const SYS_getpid = 11;
const SYS_sleep = 13;
const SYS_uptime = 14;
const SYS_open = 15;
const SYS_write = 16;
const SYS_unlink = 18;
const SYS_mkdir = 20;
const SYS_close = 21;
const SYS_socket = 22;
const SYS_bind = 23;
const SYS_listen = 24;
const SYS_accept = 25;
const SYS_poll = 26;
const SYS_pty = 30;
const SYS_ioctl = 31;
const SYS_connect = 32;
const SYS_rename = 33;
const SYS_lseek = 34;
const SYS_shutdown = 35;

const O_RDONLY = 0x000;
const O_WRONLY = 0x001;
const O_RDWR = 0x002;
const O_CREATE = 0x200;
const O_TRUNC = 0x400;

const TIOCSWINSZ: u32 = 0x5414;
const FIONBIO: u32 = 0x5421;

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
fn sysOpen(path: [*:0]const u8, omode: usize) isize {
    return syscall3(SYS_open, @intFromPtr(path), omode, 0);
}
fn sysFstat(fd: i32, st: *Xv6Stat) isize {
    return syscall3(SYS_fstat, @intCast(fd), @intFromPtr(st), 0);
}
fn sysUnlink(path: [*:0]const u8) isize {
    return syscall3(SYS_unlink, @intFromPtr(path), 0, 0);
}
fn sysMkdir(path: [*:0]const u8) isize {
    return syscall3(SYS_mkdir, @intFromPtr(path), 0, 0);
}
fn sysRename(old: [*:0]const u8, new: [*:0]const u8) isize {
    return syscall3(SYS_rename, @intFromPtr(old), @intFromPtr(new), 0);
}
fn sysPty(fds: *[2]i32) isize {
    return syscall3(SYS_pty, @intFromPtr(fds), 0, 0);
}
fn sysIoctl(fd: i32, request: u32, arg: usize) isize {
    return syscall3(SYS_ioctl, @intCast(fd), request, arg);
}
fn sysConnect(fd: i32, ip: u32, port: u16) isize {
    return syscall3(SYS_connect, @intCast(fd), ip, port);
}
fn sysLseek(fd: i32, offset: i64, whence: usize) isize {
    return syscall3(SYS_lseek, @intCast(fd), @bitCast(offset), whence);
}

/// poll(struct pollfd *fds, int nfds, int timeout_ticks)
fn sysPoll(fds: [*]sshlib.PollFd, nfds: usize, timeout_ticks: i32) isize {
    const timeout_bits: usize = @bitCast(@as(isize, timeout_ticks));
    return syscall3(SYS_poll, @intFromPtr(fds), nfds, timeout_bits);
}

const Xv6Stat = extern struct {
    dev: u32,
    inum: u32,
    typ: u16,
    nlink: u16,
    size: u64,
};

const WinSize = extern struct {
    row: u16,
    col: u16,
    xpixel: u16,
    ypixel: u16,
};

// ---------------------------------------------------------------------------
// Minimal panic handler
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

var seed_counter: u64 = 0x123456789abcdef0;

const Xv6Sys = struct {
    pub const Fd = i32;
    pub const FileStat = sshlib.FileStat;
    pub const PollFd = sshlib.PollFd;

    pub const Shell = struct {
        pid: i32,
        in_fd: i32,
        out_fd: i32,
        in_open: bool,
        is_pty: bool,
        reaped: bool = false,
        exit_status: u32 = 0,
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

    pub fn poll(fds: []PollFd, timeout_ms: i32) !void {
        if (fds.len == 0) return;
        const ticks: i32 = if (timeout_ms < 0) -1 else @max(0, @divTrunc(timeout_ms + 9, 10));
        const r = sysPoll(fds.ptr, fds.len, ticks);
        if (r < 0) return error.PollFailed;
    }

    pub fn shellPollFd(sh: *Shell) Fd {
        return sh.out_fd;
    }

    pub fn shellInputPollFd(sh: *Shell) Fd {
        return sh.in_fd;
    }

    pub fn spawnShell(cmd: ?[]const u8, pty: bool, cols: u32, rows: u32) !Shell {
        if (pty) {
            var ptyfds: [2]i32 = .{ -1, -1 };
            if (sysPty(&ptyfds) < 0) return error.PtyFailed;
            const master = ptyfds[0];
            const slave = ptyfds[1];
            const pid = sysFork();
            if (pid < 0) {
                sysClose(master);
                sysClose(slave);
                return error.ForkFailed;
            }
            if (pid == 0) {
                sysClose(master);
                // Wire slave to fd 0/1/2, then close every other descriptor.
                sysClose(0);
                if (sysDup(slave) != 0) sysExit(1);
                sysClose(1);
                if (sysDup(slave) != 1) sysExit(1);
                sysClose(2);
                if (sysDup(slave) != 2) sysExit(1);
                sysClose(slave);
                var fd: i32 = 3;
                while (fd < 16) : (fd += 1) sysClose(fd);
                execShell(cmd);
            }
            sysClose(slave);
            var ws = WinSize{
                .row = @intCast(std.math.clamp(rows, 1, 200)),
                .col = @intCast(std.math.clamp(cols, 1, 500)),
                .xpixel = 0,
                .ypixel = 0,
            };
            _ = sysIoctl(master, TIOCSWINSZ, @intFromPtr(&ws));
            var one: i32 = 1;
            _ = sysIoctl(master, FIONBIO, @intFromPtr(&one));
            return .{
                .pid = @intCast(pid),
                .in_fd = master,
                .out_fd = master,
                .in_open = true,
                .is_pty = true,
            };
        }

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
            sysClose(in_pipe[1]);
            sysClose(out_pipe[0]);
            sysClose(0);
            if (sysDup(in_pipe[0]) != 0) sysExit(1);
            sysClose(in_pipe[0]);
            sysClose(1);
            if (sysDup(out_pipe[1]) != 1) sysExit(1);
            sysClose(2);
            if (sysDup(1) != 2) sysExit(1);
            sysClose(out_pipe[1]);
            var fd: i32 = 3;
            while (fd < 16) : (fd += 1) sysClose(fd);
            execShell(cmd);
        }
        sysClose(in_pipe[0]);
        sysClose(out_pipe[1]);
        var one: i32 = 1;
        _ = sysIoctl(in_pipe[1], FIONBIO, @intFromPtr(&one));
        return .{
            .pid = @intCast(pid),
            .in_fd = in_pipe[1],
            .out_fd = out_pipe[0],
            .in_open = true,
            .is_pty = false,
        };
    }

    fn execShell(cmd: ?[]const u8) noreturn {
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

    pub fn shellRead(sh: *Shell, buf: []u8) !usize {
        const r = sysRead(sh.out_fd, buf.ptr, buf.len);
        if (r < 0) return error.ReadFailed;
        return @intCast(r);
    }

    pub fn shellWrite(sh: *Shell, data: []const u8) !void {
        if (!sh.in_open) return error.Closed;
        var done: usize = 0;
        while (done < data.len) {
            const r = sysWrite(sh.in_fd, data.ptr + done, data.len - done);
            if (r <= 0) return error.WriteFailed;
            done += @intCast(r);
        }
    }

    pub fn shellWriteSome(sh: *Shell, data: []const u8) !usize {
        if (!sh.in_open) return error.Closed;
        if (data.len == 0) return 0;
        const r = sysWrite(sh.in_fd, data.ptr, data.len);
        if (r < 0) return error.WriteFailed;
        return @intCast(r);
    }

    pub fn shellEof(sh: *Shell) void {
        if (sh.is_pty) {
            const eof = [_]u8{0x04};
            _ = sysWrite(sh.in_fd, &eof, 1);
        } else if (sh.in_open) {
            sysClose(sh.in_fd);
            sh.in_open = false;
        }
    }

    pub fn shellCloseWrite(sh: *Shell) void {
        if (!sh.is_pty and sh.in_open) {
            sysClose(sh.in_fd);
            sh.in_open = false;
        }
    }

    pub fn shellSetWinsize(sh: *Shell, cols: u32, rows: u32) void {
        if (!sh.is_pty) return;
        var ws = WinSize{
            .row = @intCast(std.math.clamp(rows, 1, 200)),
            .col = @intCast(std.math.clamp(cols, 1, 500)),
            .xpixel = 0,
            .ypixel = 0,
        };
        _ = sysIoctl(sh.in_fd, TIOCSWINSZ, @intFromPtr(&ws));
    }

    pub fn shellKill(sh: *Shell) void {
        sysKill(sh.pid);
    }

    pub fn shellWaitStatus(sh: *Shell) u32 {
        if (sh.reaped) return sh.exit_status;
        var st: i32 = 0;
        while (true) {
            const w = sysWait(@intFromPtr(&st));
            if (w <= 0) break;
            if (w == sh.pid) break;
        }
        sh.reaped = true;
        if (st == -1) {
            sh.exit_status = 130;
        } else if (st < 0) {
            sh.exit_status = 128;
        } else {
            sh.exit_status = @intCast(st & 0xff);
        }
        return sh.exit_status;
    }

    pub fn shellClose(sh: *Shell) void {
        if (sh.in_fd >= 0) {
            sysClose(sh.in_fd);
            if (sh.out_fd == sh.in_fd) sh.out_fd = -1;
            sh.in_fd = -1;
        }
        if (sh.out_fd >= 0) {
            sysClose(sh.out_fd);
            sh.out_fd = -1;
        }
        sh.in_open = false;
        if (!sh.reaped) {
            _ = shellWaitStatus(sh);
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
        h.update("vela sshd seed");
        var out: [32]u8 = undefined;
        h.final(&out);
        return out;
    }

    pub fn log(comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
        _ = sysWrite(2, msg.ptr, msg.len);
    }

    // --- file backend for SFTP/SCP ---------------------------------------

    fn copyPath(path: []const u8, out: *[128]u8) ![*:0]const u8 {
        if (path.len == 0 or path.len >= out.len) return error.BadPath;
        @memcpy(out[0..path.len], path);
        out[path.len] = 0;
        return @ptrCast(out);
    }

    pub fn fileOpen(path: []const u8, flags: u32) !Fd {
        var pbuf: [128]u8 = undefined;
        const p = try copyPath(path, &pbuf);
        var omode: usize = 0;
        const rd = (flags & sshlib.file_open_read) != 0;
        const wr = (flags & sshlib.file_open_write) != 0;
        if (rd and wr) omode |= O_RDWR else if (wr) omode |= O_WRONLY else omode |= O_RDONLY;
        if (flags & sshlib.file_open_create != 0) omode |= O_CREATE;
        if (flags & sshlib.file_open_trunc != 0) omode |= O_TRUNC;
        const fd = sysOpen(p, omode);
        if (fd < 0) return error.OpenFailed;
        return @intCast(fd);
    }

    pub fn fileRead(fd: Fd, buf: []u8) !usize {
        const r = sysRead(fd, buf.ptr, buf.len);
        if (r < 0) return error.ReadFailed;
        return @intCast(r);
    }

    pub fn fileWrite(fd: Fd, data: []const u8) !void {
        var done: usize = 0;
        while (done < data.len) {
            const r = sysWrite(fd, data.ptr + done, data.len - done);
            if (r <= 0) return error.WriteFailed;
            done += @intCast(r);
        }
    }

    pub fn fileSeek(fd: Fd, offset: u64) !void {
        if (offset > std.math.maxInt(u32)) return error.BadOffset;
        const r = sysLseek(fd, @intCast(offset), 0);
        if (r < 0) return error.SeekFailed;
    }

    pub fn fileClose(fd: Fd) void {
        sysClose(fd);
    }

    fn mapStat(st: Xv6Stat) FileStat {
        return .{
            .is_dir = st.typ == 1,
            .is_reg = st.typ == 2,
            .size = st.size,
            .ino = st.inum,
            .nlink = st.nlink,
        };
    }

    pub fn fileStat(path: []const u8) !FileStat {
        var pbuf: [128]u8 = undefined;
        const p = try copyPath(path, &pbuf);
        const fd = sysOpen(p, O_RDONLY);
        if (fd < 0) return error.StatFailed;
        defer sysClose(@intCast(fd));
        var st: Xv6Stat = undefined;
        if (sysFstat(@intCast(fd), &st) < 0) return error.StatFailed;
        return mapStat(st);
    }

    pub fn fileFstat(fd: Fd) !FileStat {
        var st: Xv6Stat = undefined;
        if (sysFstat(fd, &st) < 0) return error.StatFailed;
        return mapStat(st);
    }

    pub fn fileUnlink(path: []const u8) !void {
        var pbuf: [128]u8 = undefined;
        const p = try copyPath(path, &pbuf);
        if (sysUnlink(p) < 0) return error.UnlinkFailed;
    }

    pub fn fileMkdir(path: []const u8) !void {
        var pbuf: [128]u8 = undefined;
        const p = try copyPath(path, &pbuf);
        if (sysMkdir(p) < 0) return error.MkdirFailed;
    }

    pub fn fileRmdir(path: []const u8) !void {
        var pbuf: [128]u8 = undefined;
        const p = try copyPath(path, &pbuf);
        if (sysUnlink(p) < 0) return error.RmdirFailed;
    }

    pub fn fileRename(old_path: []const u8, new_path: []const u8) !void {
        var obuf: [128]u8 = undefined;
        var nbuf: [128]u8 = undefined;
        const o = try copyPath(old_path, &obuf);
        const n = try copyPath(new_path, &nbuf);
        if (sysRename(o, n) < 0) return error.RenameFailed;
    }

    // --- TCP forwarding backend -----------------------------------------

    pub fn tcpConnect(ip: [4]u8, port: u16) !Fd {
        const fd = sysSocket(2, 1, 0);
        if (fd < 0) return error.SocketFailed;
        const ipval: u32 = (@as(u32, ip[0]) << 24) |
            (@as(u32, ip[1]) << 16) |
            (@as(u32, ip[2]) << 8) |
            @as(u32, ip[3]);
        if (sysConnect(@intCast(fd), ipval, port) < 0) {
            sysClose(@intCast(fd));
            return error.ConnectFailed;
        }
        return @intCast(fd);
    }

    pub fn tcpListen(port: u16) !Fd {
        const fd = sysSocket(2, 1, 0);
        if (fd < 0) return error.SocketFailed;
        if (sysBind(@intCast(fd), port) < 0 or sysListen(@intCast(fd), 4) < 0) {
            sysClose(@intCast(fd));
            return error.ListenFailed;
        }
        return @intCast(fd);
    }

    pub fn tcpAccept(listener: Fd) !Fd {
        const r = sysAccept(listener);
        if (r < 0) return error.AcceptFailed;
        return @intCast(r);
    }

    pub fn tcpShutdownWrite(fd: Fd) void {
        _ = syscall3(SYS_shutdown, @intCast(fd), 1, 0);
    }

    pub fn tcpClose(fd: Fd) void {
        sysClose(fd);
    }
};

var server: sshlib.Server(Xv6Sys) = undefined;

/// Number of persistent connection-worker processes.  A bounded prefork pool
/// gives concurrent SSH connections without risking unbounded process/memory
/// growth from idle or malicious clients.  Each worker owns one server state
/// (separate address space after fork) and handles one connection at a time.
const worker_count: usize = 6;
const listen_backlog: i32 = 8;

fn serveConnection(conn: i32) void {
    server.run(conn, sshd_password);
    sysClose(conn);
    while (true) {
        const r = sysWait(0);
        if (r <= 0) break;
    }
}

fn workerLoop(listener: i32) noreturn {
    while (true) {
        const conn = sysAccept(listener);
        if (conn < 0) {
            sysSleep(1);
            continue;
        }
        serveConnection(@intCast(conn));
    }
}

fn spawnWorker(listener: i32) bool {
    const pid = sysFork();
    if (pid < 0) return false;
    if (pid == 0) workerLoop(listener);
    return true;
}

/// Supervisor: owns the listening socket and keeps exactly `worker_count`
/// worker processes alive.  If a worker crashes/exits, it is reaped here and
/// replaced immediately so a malformed session cannot take down the daemon.
/// Workers share the listener (one kernel socket with refcounted File) and
/// race safely in the kernel accept queue; each accepted connection gets its
/// own worker and independent Server state.
fn supervisorLoop(listener: i32) noreturn {
    var started: usize = 0;
    while (started < worker_count) {
        if (spawnWorker(listener)) {
            started += 1;
        } else {
            Xv6Sys.log("sshd: fork worker failed; retrying", .{});
            sysSleep(10);
        }
    }
    Xv6Sys.log("sshd: listening on port 22 (user root, password auth)", .{});

    while (true) {
        const r = sysWait(0);
        if (r > 0) {
            Xv6Sys.log("sshd: worker {d} exited; restarting", .{r});
        } else {
            sysSleep(1);
        }
        while (!spawnWorker(listener)) {
            Xv6Sys.log("sshd: fork replacement worker failed; retrying", .{});
            sysSleep(10);
        }
    }
}

pub export fn main(argc: usize, argv: [*][*:0]u8) callconv(.c) noreturn {
    _ = argc;
    _ = argv;

    const listener = sysSocket(2, 1, 0);
    if (listener < 0) {
        Xv6Sys.log("sshd: socket() failed", .{});
        sysExit(1);
    }
    if (sysBind(@intCast(listener), 22) < 0) {
        Xv6Sys.log("sshd: bind(22) failed", .{});
        sysExit(1);
    }
    if (sysListen(@intCast(listener), listen_backlog) < 0) {
        Xv6Sys.log("sshd: listen() failed", .{});
        sysExit(1);
    }
    supervisorLoop(@intCast(listener));
}
