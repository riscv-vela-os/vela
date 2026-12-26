//! Minimal kernel pseudo-terminal (PTY) support for the SSH daemon.
//!
//! One master/slave pair gives interactive programs a real terminal:
//!   * sshd writes remote keystrokes to the master; the line discipline
//!     (canonical mode) or raw mode makes them available on the slave.
//!   * the slave writes output; sshd reads it from the master and forwards it.
//!   * ioctl() exposes Linux-compatible TCGETS/TCSETS (canonical, echo, ISIG),
//!     TIOCGWINSZ/TIOCSWINSZ and TIOCSPGRP/TIOCGPGRP.
//!
//! The console device stays separate on purpose (it is driven by UART
//! interrupts and remains a line-oriented fallback); PTYs are what make the
//! default shell's line editor and full-screen tools work over SSH.

const std = @import("std");

const assert = @import("diag.zig").assert;
const param = @import("param.zig");
const Process = @import("process/Process.zig");
const SpinLock = @import("lock/SpinLock.zig");

const log = std.log.scoped(.tty);

pub const max_ttys = 4;
const in_capacity: u32 = 4096;
const out_capacity: u32 = 4096;
const canon_capacity: u32 = 1024;

// Linux asm-generic termios/ioctl ABI subset (matches riscv64 Linux).
pub const tcgets: u32 = 0x5401;
pub const tcsets: u32 = 0x5402;
pub const tcsetsw: u32 = 0x5403;
pub const tcsetsf: u32 = 0x5404;
pub const tiocgpgrp: u32 = 0x540f;
pub const tiocspgrp: u32 = 0x5410;
pub const tiocgwinsz: u32 = 0x5413;
pub const tiocswinsz: u32 = 0x5414;

pub const pollin: u16 = 0x0001;
pub const pollout: u16 = 0x0004;
pub const pollerr: u16 = 0x0008;
pub const pollhup: u16 = 0x0010;

pub const icanon: u32 = 0x0002;
pub const echo_flag: u32 = 0x0008;
pub const isig_flag: u32 = 0x0001;

pub const WinSize = extern struct {
    row: u16,
    col: u16,
    xpixel: u16,
    ypixel: u16,
};

/// Linux `struct termios` (asm-generic): four tcflag_t words, c_line, c_cc[19].
pub const Termios = extern struct {
    iflag: u32,
    oflag: u32,
    cflag: u32,
    lflag: u32,
    line: u8,
    cc: [19]u8,
};

pub const Tty = struct {
    used: bool = false,
    master_open: bool = false,
    slave_open: bool = false,

    // Slave-readable input ring (keystrokes / canonical completed lines).
    in_buf: [in_capacity]u8 = undefined,
    in_head: u32 = 0,
    in_len: u32 = 0,
    eof_pending: bool = false,

    // Master-readable output ring (slave writes).
    out_buf: [out_capacity]u8 = undefined,
    out_head: u32 = 0,
    out_len: u32 = 0,

    // Canonical line editing buffer.
    canonical: bool = true,
    echo: bool = true,
    isig: bool = true,
    line_buf: [canon_capacity]u8 = undefined,
    line_len: u32 = 0,

    // Foreground process for terminal-generated Ctrl-C.
    fg_pid: u32 = 0,

    rows: u16 = 24,
    cols: u16 = 80,
    // Dummy fields used purely as distinct sleep channels.
    in_space: u8 = 0,
    out_space: u8 = 0,
};

var lock: SpinLock = undefined;
var ttys: [max_ttys]Tty = @splat(.{});
var initialized = false;

pub const Error = error{
    NoTtyAvailable,
    NotConnected,
    ProcIsKilled,
};

pub fn init() void {
    lock.init("tty");
    initialized = true;
    log.info("PTY layer initialized ({d} max pairs)", .{max_ttys});
}

fn resetLocked(t: *Tty) void {
    t.* = .{
        .used = true,
        .master_open = true,
        .slave_open = true,
        .canonical = true,
        .echo = true,
        .isig = true,
    };
    t.in_space = 0;
    t.out_space = 0;
}

/// Allocate a new PTY pair.  Returns the slot; the caller wraps it in two
/// File objects (master and slave) with ptyOpen/closeEndpoint.
pub fn create() !*Tty {
    if (!initialized) return Error.NoTtyAvailable;
    lock.acquire();
    defer lock.release();
    for (&ttys) |*t| {
        if (!t.used) {
            resetLocked(t);
            return t;
        }
    }
    return Error.NoTtyAvailable;
}

fn wakeInputWaiters(t: *Tty) void {
    Process.wakeUp(@intFromPtr(&t.in_len));
    Process.wakeUp(@intFromPtr(&t.eof_pending));
}

fn wakeOutputWaiters(t: *Tty) void {
    Process.wakeUp(@intFromPtr(&t.out_len));
}

fn wakeReadersAfterClose(t: *Tty) void {
    Process.wakeUp(@intFromPtr(&t.in_len));
    Process.wakeUp(@intFromPtr(&t.out_len));
    Process.wakeUp(@intFromPtr(&t.in_space));
    Process.wakeUp(@intFromPtr(&t.out_space));
}

/// Called when a File object referencing this endpoint is closed.
pub fn closeEndpoint(t: *Tty, master: bool) void {
    lock.acquire();
    defer lock.release();
    if (master) {
        t.master_open = false;
    } else {
        t.slave_open = false;
    }
    Process.wakeUp(@intFromPtr(&t.in_len));
    Process.wakeUp(@intFromPtr(&t.out_len));
    Process.wakeUp(@intFromPtr(&t.in_space));
    Process.wakeUp(@intFromPtr(&t.out_space));
    if (!t.master_open and !t.slave_open) {
        t.used = false;
    }
}

fn outPushLocked(t: *Tty, bytes: []const u8) void {
    // Echo/line-discipline output is best effort: never block the input path.
    var off: usize = 0;
    while (off < bytes.len and t.out_len < out_capacity) : (off += 1) {
        t.out_buf[(t.out_head + t.out_len) % out_capacity] = bytes[off];
        t.out_len += 1;
    }
    if (off > 0) Process.wakeUp(@intFromPtr(&t.out_len));
}

fn inPushByteLocked(t: *Tty, b: u8) !void {
    while (t.in_len >= in_capacity) {
        if (!t.slave_open) return Error.NotConnected;
        if (Process.currentOrNull()) |p| {
            if (p.isKilled()) return Error.ProcIsKilled;
        }
        Process.wakeUp(@intFromPtr(&t.in_space));
        Process.sleep(@intFromPtr(&t.in_space), &lock);
    }
    t.in_buf[(t.in_head + t.in_len) % in_capacity] = b;
    t.in_len += 1;
}

fn inPushLineLocked(t: *Tty, add_newline: bool) !void {
    var i: u32 = 0;
    while (i < t.line_len) : (i += 1) {
        try inPushByteLocked(t, t.line_buf[i]);
    }
    if (add_newline) try inPushByteLocked(t, '\n');
    t.line_len = 0;
    Process.wakeUp(@intFromPtr(&t.in_len));
}

fn handleMasterInputLocked(t: *Tty, b: u8) !void {
    // Terminal-generated INTR (Ctrl-C) kills the foreground process when
    // ISIG is enabled; the byte itself is not delivered to the application.
    if (t.isig and b == 0x03) {
        if (t.canonical) {
            t.line_len = 0;
        }
        t.in_len = 0;
        t.in_head = 0;
        t.eof_pending = false;
        Process.wakeUp(@intFromPtr(&t.in_space));
        if (t.echo) outPushLocked(t, "^C\r\n");
        if (t.fg_pid != 0) {
            Process.kill(t.fg_pid) catch {};
        }
        return;
    }

    if (!t.canonical) {
        try inPushByteLocked(t, b);
        Process.wakeUp(@intFromPtr(&t.in_len));
        return;
    }

    // Canonical line discipline.
    switch (b) {
        '\r', '\n' => {
            if (t.echo) outPushLocked(t, "\r\n");
            try inPushLineLocked(t, true);
        },
        0x7f, 0x08 => {
            if (t.line_len > 0) {
                t.line_len -= 1;
                if (t.echo) outPushLocked(t, "\x08 \x08");
            }
        },
        0x15 => { // Ctrl-U: erase whole line
            const n = t.line_len;
            t.line_len = 0;
            if (t.echo) {
                var i: u32 = 0;
                while (i < n) : (i += 1) outPushLocked(t, "\x08 \x08");
            }
        },
        0x04 => { // Ctrl-D: EOF only on an empty line
            if (t.line_len > 0) {
                try inPushLineLocked(t, false);
            } else {
                t.eof_pending = true;
                Process.wakeUp(@intFromPtr(&t.eof_pending));
                Process.wakeUp(@intFromPtr(&t.in_len));
            }
        },
        else => {
            if (t.line_len < canon_capacity) {
                t.line_buf[t.line_len] = b;
                t.line_len += 1;
                if (t.echo) outPushLocked(t, &.{b});
            }
        },
    }
}

/// Bytes of input-ring space required to process one master byte without
/// blocking.  Canonical newline/EOT flush the whole edit line into the ring;
/// other line-discipline bytes only alter the 1 KiB canonical buffer.
fn masterSpaceNeeded(t: *Tty, b: u8) u32 {
    if (t.isig and b == 0x03) return 0;
    if (!t.canonical) return 1;
    switch (b) {
        '\r', '\n' => return t.line_len + 1,
        0x04 => return if (t.line_len > 0) t.line_len else 0,
        else => return 0,
    }
}

/// Write bytes arriving from the SSH channel into the master side.  In
/// nonblocking mode returns the number of input bytes consumed (possibly 0)
/// instead of sleeping when the slave-readable ring has no room.
fn masterWrite(self: *Tty, is_user_src: bool, src_addr: u64, len: u32, nonblock: bool) !u32 {
    var done: u32 = 0;
    var tmp: [64]u8 = undefined;
    while (done < len) {
        const chunk: u32 = @min(len - done, @as(u32, tmp.len));
        try Process.eitherCopyIn(&tmp, is_user_src, src_addr + done, chunk);
        var i: u32 = 0;
        while (i < chunk) : (i += 1) {
            if (!self.slave_open) {
                if (done > 0) return done;
                return Error.NotConnected;
            }
            const b = tmp[i];
            if (nonblock) {
                const need = masterSpaceNeeded(self, b);
                if (@as(u32, self.in_len) + need > in_capacity) return done;
            }
            if (Process.currentOrNull()) |p| {
                if (p.isKilled()) return Error.ProcIsKilled;
            }
            handleMasterInputLocked(self, b) catch |err| {
                if (done > 0) return done;
                return err;
            };
            done += 1;
        }
    }
    return done;
}

/// Read from the master side (slave output).
fn masterRead(self: *Tty, is_user_dst: bool, dst_addr: u64, len: u32) !u32 {
    while (self.out_len == 0) {
        if (!self.slave_open) return 0;
        if (Process.currentOrNull()) |p| {
            if (p.isKilled()) return Error.ProcIsKilled;
        }
        Process.sleep(@intFromPtr(&self.out_len), &lock);
    }
    var done: u32 = 0;
    while (done < len and self.out_len > 0) {
        const off = self.out_head % out_capacity;
        const avail: u32 = @min(self.out_len, out_capacity - off);
        const n: u32 = @min(len - done, avail);
        try Process.eitherCopyOut(is_user_dst, dst_addr + done, self.out_buf[off .. off + n].ptr, n);
        self.out_head = (self.out_head + n) % out_capacity;
        self.out_len -= n;
        done += n;
    }
    Process.wakeUp(@intFromPtr(&self.out_space));
    return done;
}

/// Write from the slave side (application output); blocks if the master has
/// not drained the output ring yet, unless called in nonblocking mode.
fn slaveWrite(self: *Tty, is_user_src: bool, src_addr: u64, len: u32, nonblock: bool) !u32 {
    var done: u32 = 0;
    var tmp: [64]u8 = undefined;
    while (done < len) {
        if (!self.master_open) {
            if (done > 0) return done;
            return Error.NotConnected;
        }
        if (Process.currentOrNull()) |p| {
            if (p.isKilled()) return Error.ProcIsKilled;
        }
        if (self.out_len >= out_capacity) {
            if (nonblock) return done;
            Process.wakeUp(@intFromPtr(&self.out_space));
            Process.sleep(@intFromPtr(&self.out_space), &lock);
            continue;
        }
        const free = out_capacity - self.out_len;
        const chunk: u32 = @min(@min(len - done, @as(u32, tmp.len)), free);
        try Process.eitherCopyIn(&tmp, is_user_src, src_addr + done, chunk);
        for (0..chunk) |i| {
            self.out_buf[(self.out_head + self.out_len) % out_capacity] = tmp[i];
            self.out_len += 1;
        }
        done += chunk;
        Process.wakeUp(@intFromPtr(&self.out_len));
    }
    return done;
}

/// Read from the slave side (keystrokes / lines for the shell or tool).
fn slaveRead(self: *Tty, is_user_dst: bool, dst_addr: u64, len: u32) !u32 {
    while (true) {
        if (self.in_len > 0) break;
        if (self.eof_pending) {
            self.eof_pending = false;
            return 0;
        }
        if (!self.master_open) return 0;
        if (self.canonical and self.line_len > 0) {
            // Master vanished with a partial canonical line; deliver it.
            try inPushLineLocked(self, false);
            break;
        }
        if (Process.currentOrNull()) |p| {
            if (p.isKilled()) return Error.ProcIsKilled;
        }
        Process.sleep(@intFromPtr(&self.in_len), &lock);
    }

    var done: u32 = 0;
    while (done < len and self.in_len > 0) {
        const off = self.in_head % in_capacity;
        const avail: u32 = @min(self.in_len, in_capacity - off);
        var n: u32 = @min(len - done, avail);
        if (self.canonical) {
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                if (self.in_buf[(off + k) % in_capacity] == '\n') {
                    k += 1;
                    break;
                }
            }
            n = k;
        }
        try Process.eitherCopyOut(is_user_dst, dst_addr + done, self.in_buf[off .. off + n].ptr, n);
        self.in_head = (self.in_head + n) % in_capacity;
        self.in_len -= n;
        done += n;
        if (self.canonical) break; // one line per read, like the console
    }
    Process.wakeUp(@intFromPtr(&self.in_space));
    return done;
}

pub fn read(t: *Tty, master: bool, is_user_dst: bool, dst_addr: u64, len: u32) !u32 {
    lock.acquire();
    defer lock.release();
    if (len == 0) return 0;
    if (master) return masterRead(t, is_user_dst, dst_addr, len);
    return slaveRead(t, is_user_dst, dst_addr, len);
}

pub fn write(t: *Tty, master: bool, is_user_src: bool, src_addr: u64, len: u32, nonblock: bool) !u32 {
    lock.acquire();
    defer lock.release();
    if (len == 0) return 0;
    if (master) return masterWrite(t, is_user_src, src_addr, len, nonblock);
    return slaveWrite(t, is_user_src, src_addr, len, nonblock);
}

/// POLLIN/POLLOUT/POLLHUP readiness for poll(2).  `events` contains the
/// requested bits.
pub fn pollReady(t: *Tty, master: bool, events: u16) u16 {
    lock.acquire();
    defer lock.release();
    var ev: u16 = 0;

    if (master) {
        if ((events & pollin) != 0) {
            if (t.out_len > 0) ev |= pollin;
            if (!t.slave_open) ev |= pollin | pollhup;
        }
        if ((events & pollout) != 0 and t.in_len < in_capacity and t.slave_open) {
            ev |= pollout;
        }
        return ev;
    }
    if ((events & pollin) != 0) {
        if (t.in_len > 0 or t.eof_pending) ev |= pollin;
        if (!t.master_open) ev |= pollin | pollhup;
    }
    if ((events & pollout) != 0 and t.out_len < out_capacity and t.master_open) {
        ev |= pollout;
    }
    return ev;
}

fn copyOut(value: anytype, is_user_dst: bool, dst_addr: u64) !void {
    const bytes = std.mem.asBytes(value);
    try Process.eitherCopyOut(is_user_dst, dst_addr, bytes.ptr, bytes.len);
}

fn copyIn(value: anytype, is_user_src: bool, src_addr: u64) !void {
    const bytes = std.mem.asBytes(value);
    try Process.eitherCopyIn(bytes.ptr, is_user_src, src_addr, bytes.len);
}

/// ioctl for a PTY endpoint.  Returns true if handled; false lets the caller
/// report ENOTTY/unsupported.
pub fn ioctl(t: *Tty, master: bool, request: u32, arg: u64) !bool {
    _ = master;
    lock.acquire();
    defer lock.release();
    switch (request) {
        tiocgwinsz => {
            var ws = WinSize{ .row = t.rows, .col = t.cols, .xpixel = 0, .ypixel = 0 };
            try copyOut(&ws, true, arg);
            return true;
        },
        tiocswinsz => {
            var ws: WinSize = undefined;
            try copyIn(&ws, true, arg);
            t.rows = if (ws.row == 0) 24 else ws.row;
            t.cols = if (ws.col == 0) 80 else ws.col;
            return true;
        },
        tcgets => {
            var tio = Termios{
                .iflag = 0,
                .oflag = 1, // OPOST: output is already the terminal's job
                .cflag = 0x30, // CS8
                .lflag = (if (t.isig) isig_flag else 0) |
                    (if (t.canonical) icanon else 0) |
                    (if (t.echo) echo_flag else 0),
                .line = 0,
                .cc = @splat(0),
            };
            tio.cc[0] = 3; // VINTR (Ctrl-C)
            tio.cc[1] = 0x1c; // VQUIT
            tio.cc[2] = 0x7f; // VERASE
            tio.cc[3] = 0x15; // VKILL (Ctrl-U)
            tio.cc[4] = 4; // VEOF (Ctrl-D)
            tio.cc[5] = 0; // VTIME
            tio.cc[6] = 1; // VMIN
            try copyOut(&tio, true, arg);
            return true;
        },
        tcsets, tcsetsw, tcsetsf => {
            var tio: Termios = undefined;
            try copyIn(&tio, true, arg);
            t.isig = (tio.lflag & isig_flag) != 0;
            t.echo = (tio.lflag & echo_flag) != 0;
            const new_canon = (tio.lflag & icanon) != 0;
            if (request == tcsetsf) {
                t.in_len = 0;
                t.in_head = 0;
                t.eof_pending = false;
                Process.wakeUp(@intFromPtr(&t.in_space));
            }
            if (new_canon != t.canonical) {
                // Switching modes: deliver/drop a pending partial line safely.
                if (!new_canon and t.line_len > 0) {
                    inPushLineLocked(t, false) catch {};
                } else if (new_canon) {
                    t.line_len = 0;
                }
                t.canonical = new_canon;
            }
            return true;
        },
        tiocgpgrp => {
            var pid: u32 = t.fg_pid;
            try copyOut(&pid, true, arg);
            return true;
        },
        tiocspgrp => {
            var pid: u32 = 0;
            try copyIn(&pid, true, arg);
            t.fg_pid = if (pid <= 1) 0 else pid;
            return true;
        },
        else => return false,
    }
}
