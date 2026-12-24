//! Native host test harness for user/sshlib.zig.
//!
//! It listens on 127.0.0.1:<port> and runs the exact SSH protocol code used by
//! the xv6 sshd.  Shell commands are executed with /bin/sh on the host so the
//! transport, KEX, authentication and channel layers can be verified against
//! OpenSSH's `ssh` client without booting a VM.

const std = @import("std");
const sshlib = @import("sshlib");

const c = struct {
    extern "c" fn socket(domain: c_int, typ: c_int, protocol: c_int) c_int;
    extern "c" fn setsockopt(fd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: c_uint) c_int;
    extern "c" fn bind(fd: c_int, addr: *const anyopaque, len: c_uint) c_int;
    extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
    extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*c_uint) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn fork() c_int;
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn dup2(old: c_int, new: c_int) c_int;
    extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
    extern "c" fn kill(pid: c_int, sig: c_int) c_int;
    extern "c" fn signal(sig: c_int, handler: usize) usize;
    extern "c" fn poll(fds: [*]PollFd, nfds: c_ulong, timeout: c_int) c_int;
    extern "c" fn getrandom(buf: [*]u8, len: usize, flags: c_uint) isize;
    extern "c" fn __errno_location() *c_int;
};

const PollFd = extern struct {
    fd: c_int,
    events: i16,
    revents: i16,
};

const AF_INET: c_int = 2;
const SOCK_STREAM: c_int = 1;
const SOL_SOCKET: c_int = 1;
const SO_REUSEADDR: c_int = 2;
const POLLIN: i16 = 1;
const SIGPIPE: c_int = 13;
const SIGKILL: c_int = 9;
const SIG_IGN: usize = 1;

const SockAddrIn = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8,
};

fn errno() c_int {
    return c.__errno_location().*;
}

fn pollFds(sock: c_int, out_fd: c_int, timeout_ms: c_int) !u64 {
    var fds: [2]PollFd = undefined;
    fds[0] = .{ .fd = sock, .events = POLLIN, .revents = 0 };
    var n: c_ulong = 1;
    if (out_fd >= 0) {
        fds[1] = .{ .fd = out_fd, .events = POLLIN, .revents = 0 };
        n = 2;
    }
    while (true) {
        const r = c.poll(&fds, n, timeout_ms);
        if (r < 0) {
            if (errno() == 4) continue; // EINTR
            return error.PollFailed;
        }
        var mask: u64 = 0;
        if (fds[0].revents != 0) mask |= 1;
        if (n == 2 and fds[1].revents != 0) mask |= 2;
        if (mask == 0) return 0;
        return mask;
    }
}

const HostSys = struct {
    pub const Fd = c_int;

    pub const Shell = struct {
        pid: c_int,
        in_fd: c_int,
        out_fd: c_int,
        in_open: bool,
    };

    pub fn readSome(fd: Fd, buf: []u8) !usize {
        while (true) {
            const r = c.read(fd, buf.ptr, buf.len);
            if (r < 0) {
                if (errno() == 4) continue;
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
                if (errno() == 4) continue;
                return error.WriteFailed;
            }
            if (r == 0) return error.WriteFailed;
            done += @intCast(r);
        }
    }

    pub fn poll2(sock: Fd, sh: ?*Shell, timeout_ms: i32) !u8 {
        const out_fd: c_int = if (sh) |s| s.out_fd else -1;
        const mask = try pollFds(sock, out_fd, timeout_ms);
        return @intCast(mask);
    }

    pub fn spawnShell(cmd: ?[]const u8) !Shell {
        var in_pipe: [2]c_int = undefined;
        var out_pipe: [2]c_int = undefined;
        if (c.pipe(&in_pipe) != 0) return error.PipeFailed;
        if (c.pipe(&out_pipe) != 0) return error.PipeFailed;

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;

        if (pid == 0) {
            // Child: stdin from in_pipe[0], stdout/stderr to out_pipe[1].
            _ = c.dup2(in_pipe[0], 0);
            _ = c.dup2(out_pipe[1], 1);
            _ = c.dup2(out_pipe[1], 2);
            var fd: c_int = 3;
            while (fd < 64) : (fd += 1) _ = c.close(fd);

            if (cmd) |command| {
                var cmd_buf: [1024]u8 = undefined;
                const n = @min(command.len, cmd_buf.len - 1);
                @memcpy(cmd_buf[0..n], command[0..n]);
                cmd_buf[n] = 0;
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
                if (errno() == 4) continue;
                return error.ReadFailed;
            }
            return @intCast(r);
        }
    }

    pub fn shellWrite(sh: *Shell, data: []const u8) !void {
        if (!sh.in_open) return error.Closed;
        try writeAll(sh.in_fd, data);
    }

    pub fn shellCloseWrite(sh: *Shell) void {
        if (sh.in_open) {
            _ = c.close(sh.in_fd);
            sh.in_open = false;
        }
    }

    pub fn shellKill(sh: *Shell) void {
        _ = c.kill(sh.pid, SIGKILL);
    }

    pub fn shellClose(sh: *Shell) void {
        shellCloseWrite(sh);
        if (sh.out_fd >= 0) {
            _ = c.close(sh.out_fd);
            sh.out_fd = -1;
        }
        var status: c_int = 0;
        _ = c.waitpid(sh.pid, &status, 0);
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
            // Extremely unlikely fallback: mix address and a constant.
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

    std.debug.print("ssh-host-test listening on 127.0.0.1:{d} (user root, password milkv)\n", .{port});

    while (true) {
        const conn = c.accept(srv, null, null);
        if (conn < 0) {
            if (errno() == 4) continue;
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
