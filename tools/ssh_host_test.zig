//! Native host test harness for user/sshlib.zig.
//!
//! Listens on 127.0.0.1:2222 and runs the same SSH protocol implementation as
//! the Vela sshd, using libc-backed descriptors, files and TCP sockets.  It is
//! a development aid for exercising SSH transport/KEX/rekey/SFTP/forwarding
//! against OpenSSH without booting QEMU.

const std = @import("std");
const sshlib = @import("sshlib");

const c = struct {
    extern "c" fn fork() c_int;
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn dup2(old: c_int, new: c_int) c_int;
    extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
    extern "c" fn kill(pid: c_int, sig: c_int) c_int;
    extern "c" fn signal(sig: c_int, handler: usize) usize;
    extern "c" fn getrandom(buf: [*]u8, len: usize, flags: c_uint) isize;
    extern "c" fn __errno_location() *c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn poll(fds: *anyopaque, nfds: c_ulong, timeout: c_int) c_int;

    extern "c" fn host_file_open(path: [*:0]const u8, flags: c_int) c_int;
    extern "c" fn host_file_read(fd: c_int, buf: *anyopaque, len: usize) c_int;
    extern "c" fn host_file_write(fd: c_int, buf: *const anyopaque, len: usize) c_int;
    extern "c" fn host_file_seek(fd: c_int, off: c_ulonglong, whence: c_int) c_longlong;
    extern "c" fn host_file_fstat(fd: c_int, size: *c_ulonglong, ino: *c_uint, isdir: *c_int, isreg: *c_int, nlink: *c_uint) c_int;
    extern "c" fn host_file_stat(path: [*:0]const u8, size: *c_ulonglong, ino: *c_uint, isdir: *c_int, isreg: *c_int, nlink: *c_uint) c_int;
    extern "c" fn host_file_unlink(path: [*:0]const u8) c_int;
    extern "c" fn host_file_mkdir(path: [*:0]const u8) c_int;
    extern "c" fn host_file_rmdir(path: [*:0]const u8) c_int;
    extern "c" fn host_file_rename(a: [*:0]const u8, b: [*:0]const u8) c_int;
    extern "c" fn host_tcp_connect(a: u8, b: u8, cc: u8, d: u8, port: c_uint) c_int;
    extern "c" fn host_tcp_listen(port: c_uint) c_int;
    extern "c" fn host_tcp_accept(fd: c_int) c_int;
    extern "c" fn host_tcp_close(fd: c_int) void;
    extern "c" fn host_tcp_shutdown_write(fd: c_int) void;
    extern "c" fn host_set_nonblock(fd: c_int) c_int;

    extern "c" fn socket(domain: c_int, typ: c_int, protocol: c_int) c_int;
    extern "c" fn setsockopt(fd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: c_uint) c_int;
    extern "c" fn bind(fd: c_int, addr: *const anyopaque, len: c_uint) c_int;
    extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
    extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*c_uint) c_int;
};

const AF_INET: c_int = 2;
const SOCK_STREAM: c_int = 1;
const SOL_SOCKET: c_int = 1;
const SO_REUSEADDR: c_int = 2;
const SIGPIPE: c_int = 13;
const SIGKILL: c_int = 9;
const SIG_IGN: usize = 1;
const EINTR: c_int = 4;

const SockAddrIn = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8,
};

fn errno() c_int {
    return c.__errno_location().*;
}

const HostSys = struct {
    pub const Fd = c_int;
    pub const FileStat = sshlib.FileStat;
    pub const PollFd = sshlib.PollFd;

    pub const Shell = struct {
        pid: c_int,
        in_fd: c_int,
        out_fd: c_int,
        in_open: bool,
        reaped: bool = false,
        exit_status: u32 = 0,
    };

    pub fn readSome(fd: Fd, buf: []u8) !usize {
        while (true) {
            const r = c.read(fd, buf.ptr, buf.len);
            if (r < 0) {
                if (errno() == EINTR) continue;
                return error.ReadFailed;
            }
            return @intCast(r);
        }
    }

    pub fn writeAll(fd: Fd, data: []const u8) !void {
        var done: usize = 0;
        while (done < data.len) {
            const r = c.write(fd, data.ptr + done, data.len - done);
            if (r < 0) {
                if (errno() == EINTR) continue;
                return error.WriteFailed;
            }
            if (r == 0) return error.WriteFailed;
            done += @intCast(r);
        }
    }

    pub fn poll(fds: []PollFd, timeout_ms: i32) !void {
        if (fds.len == 0) return;
        while (true) {
            const r = c.poll(@ptrCast(fds.ptr), fds.len, timeout_ms);
            if (r < 0) {
                if (errno() == EINTR) continue;
                return error.PollFailed;
            }
            return;
        }
    }

    pub fn shellPollFd(sh: *Shell) Fd {
        return sh.out_fd;
    }

    pub fn shellInputPollFd(sh: *Shell) Fd {
        return sh.in_fd;
    }

    pub fn spawnShell(cmd: ?[]const u8, pty: bool, cols: u32, rows: u32) !Shell {
        _ = pty;
        _ = cols;
        _ = rows;
        var in_pipe: [2]c_int = undefined;
        var out_pipe: [2]c_int = undefined;
        if (c.pipe(&in_pipe) != 0) return error.PipeFailed;
        if (c.pipe(&out_pipe) != 0) return error.PipeFailed;

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;

        if (pid == 0) {
            _ = c.dup2(in_pipe[0], 0);
            _ = c.dup2(out_pipe[1], 1);
            _ = c.dup2(out_pipe[1], 2);
            var fd: c_int = 3;
            while (fd < 64) : (fd += 1) _ = c.close(fd);

            if (cmd) |command| {
                if (command.len >= 1024) c._exit(127);
                var cmd_buf: [1024]u8 = undefined;
                @memcpy(cmd_buf[0..command.len], command);
                cmd_buf[command.len] = 0;
                const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", @ptrCast(&cmd_buf) };
                _ = c.execv("/bin/sh", &argv);
            } else {
                const argv = [_:null]?[*:0]const u8{ "/bin/sh", null };
                _ = c.execv("/bin/sh", &argv);
            }
            c._exit(127);
        }

        _ = c.close(in_pipe[0]);
        _ = c.close(out_pipe[1]);
        _ = c.host_set_nonblock(in_pipe[1]);
        return .{
            .pid = pid,
            .in_fd = in_pipe[1],
            .out_fd = out_pipe[0],
            .in_open = true,
        };
    }

    pub fn shellRead(sh: *Shell, buf: []u8) !usize {
        while (true) {
            const r = c.read(sh.out_fd, buf.ptr, buf.len);
            if (r < 0) {
                if (errno() == EINTR) continue;
                return error.ReadFailed;
            }
            return @intCast(r);
        }
    }

    pub fn shellWrite(sh: *Shell, data: []const u8) !void {
        if (!sh.in_open) return error.Closed;
        try writeAll(sh.in_fd, data);
    }

    pub fn shellWriteSome(sh: *Shell, data: []const u8) !usize {
        if (!sh.in_open) return error.Closed;
        if (data.len == 0) return 0;
        while (true) {
            const r = c.write(sh.in_fd, data.ptr, data.len);
            if (r < 0) {
                if (errno() == EINTR) continue;
                if (errno() == 11) return 0; // EAGAIN
                return error.WriteFailed;
            }
            return @intCast(r);
        }
    }

    pub fn shellEof(sh: *Shell) void {
        shellCloseWrite(sh);
    }

    pub fn shellCloseWrite(sh: *Shell) void {
        if (sh.in_open) {
            _ = c.close(sh.in_fd);
            sh.in_open = false;
        }
    }

    pub fn shellSetWinsize(sh: *Shell, cols: u32, rows: u32) void {
        _ = sh;
        _ = cols;
        _ = rows;
    }

    pub fn shellKill(sh: *Shell) void {
        _ = c.kill(sh.pid, SIGKILL);
    }

    pub fn shellWaitStatus(sh: *Shell) u32 {
        if (sh.reaped) return sh.exit_status;
        var status: c_int = 0;
        _ = c.waitpid(sh.pid, &status, 0);
        sh.reaped = true;
        const code: i32 = @intCast(status);
        if (code < 0) {
            sh.exit_status = 130;
        } else {
            sh.exit_status = @intCast((code >> 8) & 0xff);
        }
        return sh.exit_status;
    }

    pub fn shellClose(sh: *Shell) void {
        shellCloseWrite(sh);
        if (sh.out_fd >= 0) {
            _ = c.close(sh.out_fd);
            sh.out_fd = -1;
        }
        if (!sh.reaped) _ = shellWaitStatus(sh);
    }

    pub fn randomSeed() [32]u8 {
        var seed: [32]u8 = undefined;
        var got: usize = 0;
        while (got < seed.len) {
            const r = c.getrandom(seed[got..].ptr, seed.len - got, 0);
            if (r <= 0) break;
            got += @intCast(r);
        }
        if (got < seed.len) {
            var t: u64 = @intFromPtr(&seed) ^ 0x9e3779b97f4a7c15;
            var i = got;
            while (i < seed.len) : (i += 1) {
                t = t *% 6364136223846793005 +% 1442695040888963407;
                seed[i] = @truncate(t >> 32);
            }
        }
        return seed;
    }

    pub fn log(comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
        _ = c.write(2, msg.ptr, msg.len);
    }

    fn withPath(path: []const u8, buf: *[128]u8) ![*:0]const u8 {
        if (path.len == 0 or path.len >= buf.len) return error.BadPath;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        return @ptrCast(buf);
    }

    pub fn fileOpen(path: []const u8, flags: u32) !Fd {
        var buf: [128]u8 = undefined;
        const p = try withPath(path, &buf);
        const fd = c.host_file_open(p, @intCast(flags));
        if (fd < 0) return error.OpenFailed;
        return fd;
    }

    pub fn fileRead(fd: Fd, buf: []u8) !usize {
        const r = c.host_file_read(fd, buf.ptr, buf.len);
        if (r < 0) return error.ReadFailed;
        return @intCast(r);
    }

    pub fn fileWrite(fd: Fd, data: []const u8) !void {
        var done: usize = 0;
        while (done < data.len) {
            const r = c.host_file_write(fd, data.ptr + done, data.len - done);
            if (r < 0) return error.WriteFailed;
            if (r == 0) return error.WriteFailed;
            done += @intCast(r);
        }
    }

    pub fn fileSeek(fd: Fd, offset: u64) !void {
        if (c.host_file_seek(fd, @intCast(offset), 0) < 0) return error.SeekFailed;
    }

    pub fn fileClose(fd: Fd) void {
        _ = c.close(fd);
    }

    fn mapStat(size: c_ulonglong, ino: c_uint, isdir: c_int, isreg: c_int, nlink: c_uint) FileStat {
        return .{
            .is_dir = isdir != 0,
            .is_reg = isreg != 0,
            .size = @intCast(size),
            .ino = @intCast(ino),
            .nlink = @intCast(nlink),
        };
    }

    pub fn fileStat(path: []const u8) !FileStat {
        var buf: [128]u8 = undefined;
        const p = try withPath(path, &buf);
        var size: c_ulonglong = 0;
        var ino: c_uint = 0;
        var isdir: c_int = 0;
        var isreg: c_int = 0;
        var nlink: c_uint = 0;
        if (c.host_file_stat(p, &size, &ino, &isdir, &isreg, &nlink) != 0) return error.StatFailed;
        return mapStat(size, ino, isdir, isreg, nlink);
    }

    pub fn fileFstat(fd: Fd) !FileStat {
        var size: c_ulonglong = 0;
        var ino: c_uint = 0;
        var isdir: c_int = 0;
        var isreg: c_int = 0;
        var nlink: c_uint = 0;
        if (c.host_file_fstat(fd, &size, &ino, &isdir, &isreg, &nlink) != 0) return error.StatFailed;
        return mapStat(size, ino, isdir, isreg, nlink);
    }

    pub fn fileUnlink(path: []const u8) !void {
        var buf: [128]u8 = undefined;
        const p = try withPath(path, &buf);
        if (c.host_file_unlink(p) != 0) return error.UnlinkFailed;
    }

    pub fn fileMkdir(path: []const u8) !void {
        var buf: [128]u8 = undefined;
        const p = try withPath(path, &buf);
        if (c.host_file_mkdir(p) != 0) return error.MkdirFailed;
    }

    pub fn fileRmdir(path: []const u8) !void {
        var buf: [128]u8 = undefined;
        const p = try withPath(path, &buf);
        if (c.host_file_rmdir(p) != 0) return error.RmdirFailed;
    }

    pub fn fileRename(old_path: []const u8, new_path: []const u8) !void {
        var obuf: [128]u8 = undefined;
        var nbuf: [128]u8 = undefined;
        const o = try withPath(old_path, &obuf);
        const n = try withPath(new_path, &nbuf);
        if (c.host_file_rename(o, n) != 0) return error.RenameFailed;
    }

    pub fn tcpConnect(ip: [4]u8, port: u16) !Fd {
        const fd = c.host_tcp_connect(ip[0], ip[1], ip[2], ip[3], port);
        if (fd < 0) return error.ConnectFailed;
        return fd;
    }

    pub fn tcpListen(port: u16) !Fd {
        const fd = c.host_tcp_listen(port);
        if (fd < 0) return error.ListenFailed;
        return fd;
    }

    pub fn tcpAccept(listener: Fd) !Fd {
        const fd = c.host_tcp_accept(listener);
        if (fd < 0) return error.AcceptFailed;
        return fd;
    }

    pub fn tcpShutdownWrite(fd: Fd) void {
        c.host_tcp_shutdown_write(fd);
    }

    pub fn tcpClose(fd: Fd) void {
        c.host_tcp_close(fd);
    }
};

var server: sshlib.Server(HostSys) = undefined;

pub fn main() !void {
    const port: u16 = 2222;

    _ = c.signal(SIGPIPE, SIG_IGN);

    const srv = c.socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) return error.SocketFailed;
    var one: c_int = 1;
    _ = c.setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, @sizeOf(c_int));

    var addr = SockAddrIn{
        .family = @intCast(AF_INET),
        .port = std.mem.nativeToBig(u16, port),
        .addr = 0x0100007f, // 127.0.0.1 in network byte order
        .zero = @splat(0),
    };
    if (c.bind(srv, &addr, @sizeOf(SockAddrIn)) != 0) return error.BindFailed;
    if (c.listen(srv, 8) != 0) return error.ListenFailed;

    std.debug.print("ssh-host-test listening on 127.0.0.1:{d} (user root, password auth)\n", .{port});

    while (true) {
        const conn = c.accept(srv, null, null);
        if (conn < 0) {
            if (errno() == EINTR) continue;
            return error.AcceptFailed;
        }
        const pid = c.fork();
        if (pid < 0) {
            _ = c.close(conn);
            continue;
        }
        if (pid == 0) {
            _ = c.close(srv);
            server.run(conn, "milkv");
            _ = c.close(conn);
            c._exit(0);
        }
        _ = c.close(conn);
        var status: c_int = 0;
        _ = c.waitpid(pid, &status, 0);
    }
}
