//! Vela PTY terminal backend for vela-ed: raw mode via ioctl, alternate
//! screen, window size queries, and poll-based input waiting.

const std = @import("std");
const sys = @import("vela_sys.zig");

const ENTER_SEQUENCE = "\x1b[?1049h\x1b[?7l\x1b[?2004h\x1b[?25l\x1b[2J\x1b[H";
const LEAVE_SEQUENCE = "\x1b[?2004l\x1b[?7h\x1b[?25h\x1b[0m\x1b[?1049l";

var g_orig_termios: sys.Termios = undefined;
var g_term_active: bool = false;

pub const Size = struct {
    rows: usize,
    cols: usize,
};

pub fn panicHandler(msg: []const u8, first_trace_addr: ?usize) noreturn {
    _ = msg;
    _ = first_trace_addr;
    leave();
    _ = sys.writeAll(2, "vela-ed: fatal error\n");
    sys.exit(99);
}

pub fn isTty() bool {
    return sys.isTty(0) and sys.isTty(1);
}

pub fn writeAll(bytes: []const u8) !void {
    if (!sys.writeAll(1, bytes)) return error.IoError;
}

pub fn enter() !void {
    if (!sys.tcget(0, &g_orig_termios)) return error.NotATerminal;
    var raw = g_orig_termios;
    raw.lflag &= ~(sys.ICANON | sys.ECHO | sys.ISIG);
    if (!sys.tcset(0, &raw)) return error.IoError;
    g_term_active = true;
    if (!sys.writeAll(1, ENTER_SEQUENCE)) {
        leave();
        return error.IoError;
    }
}

pub fn leave() void {
    if (g_term_active) {
        _ = sys.writeAll(1, LEAVE_SEQUENCE);
        _ = sys.tcset(0, &g_orig_termios);
        g_term_active = false;
    }
}

pub fn getSize() Size {
    var ws: sys.WinSize = std.mem.zeroes(sys.WinSize);
    var ok = false;
    if (sys.ioctl(1, sys.TIOCGWINSZ, @intFromPtr(&ws)) == 0 and ws.row > 0 and ws.col > 0) {
        ok = true;
    } else if (sys.ioctl(0, sys.TIOCGWINSZ, @intFromPtr(&ws)) == 0 and ws.row > 0 and ws.col > 0) {
        ok = true;
    }
    if (!ok) return .{ .rows = 24, .cols = 80 };
    return .{ .rows = ws.row, .cols = ws.col };
}

pub fn readInput(buf: []u8, timeout_ms: i32) !usize {
    if (buf.len == 0) return 0;
    var fds = [_]sys.PollFd{.{ .fd = 0, .events = sys.POLLIN, .revents = 0 }};
    const ticks: i32 = if (timeout_ms < 0) -1 else @max(0, @divTrunc(timeout_ms + 9, 10));
    const r = sys.poll(&fds, ticks);
    if (r < 0) return error.PollFailed;
    if (r == 0) return 0;
    if ((fds[0].revents & sys.POLLIN) == 0) {
        if ((fds[0].revents & (sys.POLLERR | sys.POLLHUP)) != 0)
            return error.EndOfStream;
        return 0;
    }
    const n = sys.read(0, buf);
    if (n < 0) return error.ReadFailed;
    if (n == 0) return error.EndOfStream;
    return @intCast(n);
}
