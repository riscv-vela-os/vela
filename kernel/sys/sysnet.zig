//! Socket-related system calls.

const std = @import("std");

const fs = @import("../fs/fs.zig");
const net = @import("../net/net.zig");
const tty = @import("../tty.zig");
const Process = @import("../process/Process.zig");
const syscall = @import("syscall.zig");
const sysfile = @import("sysfile.zig");
const trap = @import("../trap.zig");
const vm = @import("../memory/vm.zig");

pub const Error = error{
    UnsupportedSocket,
    NoSocketAvailable,
    NotASocket,
    InvalidPollArguments,
};

pub const PollFd = extern struct {
    fd: i32,
    events: u16,
    revents: u16,
};

fn wrapSocket(s: *net.Socket) !u64 {
    const file = fs.File.alloc() catch |e| {
        net.close(s);
        return e;
    };
    s.owned = true;
    file.type = .socket;
    file.readable = true;
    file.writable = true;
    file.pipe = null;
    file.inode = null;
    file.socket = s;
    file.offset = 0;
    file.major = 0;

    const fd = sysfile.reserveFileDescriptor(file) catch |e| {
        file.close();
        return e;
    };
    return @intCast(fd);
}

pub fn socket() !u64 {
    const domain = syscall.argument.as(u64, 0);
    const sock_type = syscall.argument.as(u64, 1);
    const protocol = syscall.argument.as(u64, 2);

    if (domain != net.af_inet or sock_type != net.sock_stream or protocol != 0) {
        return Error.UnsupportedSocket;
    }

    const s = net.allocSocket() orelse return Error.NoSocketAvailable;
    return try wrapSocket(s);
}

pub fn bind() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);
    if (file.type != .socket) return Error.NotASocket;

    const port: u16 = syscall.argument.as(u16, 1);
    try net.bind(file.socket.?, port);
    return 0;
}

pub fn listen() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);
    if (file.type != .socket) return Error.NotASocket;

    const backlog: i32 = syscall.argument.as(i32, 1);
    try net.listen(file.socket.?, backlog);
    return 0;
}

pub fn accept() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);
    if (file.type != .socket) return Error.NotASocket;

    const child = try net.accept(file.socket.?);
    return try wrapSocket(child);
}

fn pollOne(fd: i32, events: u16) u16 {
    if (fd < 0) return 0;
    const proc = Process.current() catch return 0;
    const ufd: usize = @intCast(fd);
    if (ufd >= proc.opened_files.len) return 0;
    const file = proc.opened_files[ufd] orelse return 0;

    var ev: u16 = 0;
    switch (file.type) {
        .socket => {
            ev = net.pollReady(file.socket.?);
        },
        .tty => {
            ev = tty.pollReady(file.tty.?, file.tty_master, events);
        },
        .pipe => {
            ev = file.pipe.?.pollReady(file.writable, events);
        },
        .inode, .device => {
            if ((events & net.pollin) != 0 and file.readable) ev |= net.pollin;
        },
        .none => {},
    }
    return ev & (events | net.pollerr | net.pollhup);
}

/// poll(struct pollfd *fds, int nfds, int timeout_ticks)
/// timeout < 0 waits forever; 0 returns immediately.  Readiness is sampled at
/// every 10 ms timer tick, which is plenty for the SSH server and avoids a
/// second wakeup mechanism.
pub fn poll() !u64 {
    const fds_addr = syscall.argument.as(u64, 0);
    const nfds: i32 = syscall.argument.as(i32, 1);
    const timeout: i32 = syscall.argument.as(i32, 2);

    if (nfds < 0 or nfds > 16) return Error.InvalidPollArguments;
    const count: usize = @intCast(nfds);
    if (count == 0) {
        if (timeout > 0) try sleepTicks(@intCast(timeout));
        return 0;
    }

    const proc = try Process.current();
    var fds: [16]PollFd = undefined;
    try vm.kvm.copyFromUser(proc.page_table.?, @ptrCast(&fds), fds_addr, count * @sizeOf(PollFd));

    var elapsed: i32 = 0;
    while (true) {
        var ready: usize = 0;
        for (fds[0..count]) |*pfd| {
            pfd.revents = pollOne(pfd.fd, pfd.events);
            if (pfd.revents != 0) ready += 1;
        }

        if (ready > 0 or timeout == 0 or (timeout > 0 and elapsed >= timeout)) {
            try vm.uvm.copyFromKernel(proc.page_table.?, fds_addr, @ptrCast(&fds), count * @sizeOf(PollFd));
            return @intCast(ready);
        }

        if (proc.isKilled()) return error.ProcIsKilled;
        try sleepTicks(1);
        elapsed += 1;
    }
}

fn sleepTicks(ticks: u32) !void {
    trap.ticks_lock.acquire();
    defer trap.ticks_lock.release();

    const start = trap.ticks;
    while (trap.ticks -% start < ticks) {
        if ((try Process.current()).isKilled()) return error.ProcIsKilled;
        Process.sleep(@intFromPtr(&trap.ticks), &trap.ticks_lock);
    }
}

/// connect(fd, ipv4_host_order, port) -> active TCP open.
pub fn connect() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);
    if (file.type != .socket) return Error.NotASocket;
    const ip: u32 = syscall.argument.as(u32, 1);
    const port: u16 = syscall.argument.as(u16, 2);
    const addr = [4]u8{
        @truncate(ip >> 24),
        @truncate(ip >> 16),
        @truncate(ip >> 8),
        @truncate(ip),
    };
    try net.connect(file.socket.?, addr, port);
    return 0;
}

/// shutdown(fd, how): only SHUT_WR (1) is needed by the SSH server to
/// propagate channel EOF to a forwarded TCP connection without losing the
/// return data path.
pub fn shutdown() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);
    if (file.type != .socket) return Error.NotASocket;
    const how: u32 = syscall.argument.as(u32, 1);
    if (how != 1) return Error.UnsupportedSocket;
    net.shutdownWrite(file.socket.?);
    return 0;
}
