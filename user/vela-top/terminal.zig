//! Vela PTY terminal backend for vela-top.

const std = @import("std");
const sys = @import("vela_sys.zig");

const ENTER_ALT = "\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H";
const LEAVE_SEQ = "\x1b[?25h\x1b[0m\x1b[?1049l";
const ENTER_RAW_SEQ = "\x1b[?25l\x1b[2J\x1b[H";

var g_orig_termios: sys.Termios = undefined;
var g_raw_active: bool = false;
var g_alt_active: bool = false;

pub const Size = struct {
    rows: usize,
    cols: usize,
};

pub const PollResult = enum { none, readable, hangup };

pub fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = msg;
    _ = first_trace_addr;
    leave();
    _ = sys.writeAll(2, "vela-top: fatal error\n");
    sys.exit(99);
}

pub fn isTty(fd: i32) bool {
    return sys.isTty(fd);
}

pub fn writeAll(fd: i32, bytes: []const u8) bool {
    return sys.writeAll(fd, bytes);
}

pub fn getSize(fd: i32) Size {
    var ws: sys.WinSize = std.mem.zeroes(sys.WinSize);
    if (sys.ioctl(fd, sys.TIOCGWINSZ, @intFromPtr(&ws)) == 0 and ws.row > 0 and ws.col > 0) {
        return .{ .rows = ws.row, .cols = ws.col };
    }
    return .{ .rows = 24, .cols = 80 };
}

pub fn resolveSize() Size {
    if (isTty(1)) return getSize(1);
    if (isTty(0)) return getSize(0);
    return .{ .rows = 24, .cols = 80 };
}

pub fn enterRaw() !void {
    if (!sys.tcget(0, &g_orig_termios)) return error.NotATerminal;
    var raw = g_orig_termios;
    raw.lflag &= ~(sys.ICANON | sys.ECHO | sys.ISIG);
    if (!sys.tcset(0, &raw)) return error.IoError;
    g_raw_active = true;
    if (!sys.writeAll(1, ENTER_RAW_SEQ)) {
        leave();
        return error.IoError;
    }
}

pub fn enterAltScreen() void {
    if (sys.writeAll(1, ENTER_ALT)) g_alt_active = true;
}

pub fn leave() void {
    if (g_alt_active) {
        _ = sys.writeAll(1, LEAVE_SEQ);
        g_alt_active = false;
    } else if (g_raw_active) {
        _ = sys.writeAll(1, LEAVE_SEQ);
    }
    if (g_raw_active) {
        _ = sys.tcset(0, &g_orig_termios);
        g_raw_active = false;
    }
}

pub fn pollInput(timeout_ms: i32) PollResult {
    var fds = [_]sys.PollFd{.{ .fd = 0, .events = sys.POLLIN, .revents = 0 }};
    const ticks: i32 = if (timeout_ms < 0) -1 else @max(0, @divTrunc(timeout_ms + 9, 10));
    const r = sys.poll(&fds, ticks);
    if (r < 0) return .hangup;
    if (r == 0) return .none;
    if ((fds[0].revents & sys.POLLIN) != 0) return .readable;
    if ((fds[0].revents & (sys.POLLERR | sys.POLLHUP)) != 0) return .hangup;
    return .none;
}

pub fn readStdin(buf: []u8) usize {
    if (buf.len == 0) return 0;
    const n = sys.read(0, buf);
    if (n <= 0) return 0;
    return @intCast(n);
}
