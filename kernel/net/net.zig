//! Minimal TCP/IP stack for vela.
//!
//! Scope: Ethernet, ARP, IPv4, ICMP echo, and a server-side TCP subset that is
//! sufficient for an SSH server (listen / accept / blocking read / blocking
//! write / close).  There is deliberately no UDP, no IP fragmentation and no
//! out-of-order reassembly: segments arriving out of order are dropped and
//! retransmitted by the peer through duplicate ACKs, which is perfectly
//! adequate on a USB LAN or QEMU's slirp link.
//!
//! Locking: a single spinlock (`lock`) protects the ARP cache, the socket
//! table and all TCP state.  It is held across packet processing in the timer
//! interrupt as well as in socket system calls.  Blocking operations release
//! it through `Process.sleep`.

const std = @import("std");
const builtin = std.builtin;

const assert = @import("../diag.zig").assert;
const dhcp = @import("dhcp.zig");
const kmem = @import("../memory/kmem.zig");
const nic = @import("../driver/nic.zig");
const platform = @import("../platform.zig");
const Process = @import("../process/Process.zig");
const SpinLock = @import("../lock/SpinLock.zig");
const utils = @import("../utils.zig");
const vm = @import("../memory/vm.zig");

const log = std.log.scoped(.net);

// ---------------------------------------------------------------------------
// Tunables
// ---------------------------------------------------------------------------

pub const af_inet: u64 = 2;
pub const sock_stream: u64 = 1;
pub const pollin: u16 = 0x0001;
pub const pollerr: u16 = 0x0008;
pub const pollhup: u16 = 0x0010;

const max_sockets = 12;
const rx_buf_size = 8192;
const tx_buf_size = 8192;
const mss = 1400;
const max_frame = 1536;
const arp_entries = 8;
const arp_ttl_ticks = 6000; // 60 s at 10 ms ticks
const accept_q_size = 4;

const ip_proto_icmp: u8 = 1;
const ip_proto_tcp: u8 = 6;
const ip_proto_udp: u8 = 17;

const tcp_fin: u8 = 0x01;
const tcp_syn: u8 = 0x02;
const tcp_rst: u8 = 0x04;
const tcp_psh: u8 = 0x08;
const tcp_ack: u8 = 0x10;

const tcp_rto_initial: u32 = 20; // 200 ms
const tcp_rto_max: u32 = 200; // 2 s
const time_wait_ticks: u32 = 200; // 2 s (shortened from RFC 2*MSL)
const fin_wait_2_ticks: u32 = 6000; // 60 s idle timeout for half-closed

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

inline fn rd16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .big);
}
inline fn wr16(b: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, b[off..][0..2], v, .big);
}
inline fn rd32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .big);
}
inline fn wr32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .big);
}

inline fn seqLt(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}
inline fn seqLeq(a: u32, b: u32) bool {
    return a == b or seqLt(a, b);
}

fn rawFold(sum_in: u32) u16 {
    var sum = sum_in;
    while (sum >> 16 != 0) sum = (sum & 0xffff) + (sum >> 16);
    return @truncate(sum);
}

fn cksumAdd(sum_in: u32, data: []const u8) u32 {
    var sum = sum_in;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) {
        sum += (@as(u32, data[i]) << 8) | @as(u32, data[i + 1]);
    }
    if (i < data.len) sum += @as(u32, data[i]) << 8;
    return sum;
}

fn inetChecksum(data: []const u8) u16 {
    return @truncate(~@as(u32, rawFold(cksumAdd(0, data))));
}

// ---------------------------------------------------------------------------
// ARP cache
// ---------------------------------------------------------------------------

const ArpEntry = struct {
    used: bool = false,
    valid: bool = false,
    ip: [4]u8 = .{ 0, 0, 0, 0 },
    mac: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
    updated: u32 = 0,
    pending_len: usize = 0,
    pending: [max_frame]u8 = undefined,
};

var arp_table: [arp_entries]ArpEntry = @splat(.{});

// ---------------------------------------------------------------------------
// Socket / TCP control block
// ---------------------------------------------------------------------------

pub const SockState = enum {
    free,
    closed,
    bound,
    listen,
    syn_sent,
    syn_rcvd,
    established,
    fin_wait_1,
    fin_wait_2,
    closing,
    close_wait,
    last_ack,
    time_wait,
};

pub const Socket = struct {
    state: SockState = .free,

    local_port: u16 = 0,
    remote_ip: [4]u8 = .{ 0, 0, 0, 0 },
    remote_port: u16 = 0,

    // TCP send state.  snd_una/snd_nxt include SYN and FIN sequence numbers.
    iss: u32 = 0,
    snd_una: u32 = 0,
    snd_nxt: u32 = 0,
    snd_wnd: u32 = 0,

    // TCP receive state.
    rcv_nxt: u32 = 0,
    peer_fin: bool = false,

    // Receive ring buffer (bytes not yet read by the application).
    rx_buf: [rx_buf_size]u8 = undefined,
    rx_head: u32 = 0,
    rx_len: u32 = 0,

    // Transmit ring buffer: tx_len bytes starting at tx_head, of which
    // (snd_nxt - snd_una) minus FIN may be in flight.
    tx_buf: [tx_buf_size]u8 = undefined,
    tx_head: u32 = 0,
    tx_len: u32 = 0,

    fin_pending: bool = false,
    fin_sent: bool = false,

    // Retransmission timer (in net ticks, 10 ms each).
    rto_deadline: u32 = 0,
    rto_ticks: u32 = tcp_rto_initial,
    rto_retries: u8 = 0,
    time_wait_deadline: u32 = 0,

    // True while a user File owns this socket.  Sockets whose connection
    // ended but whose File is still open stay in the table in `.closed` state
    // instead of being recycled underneath the owner.
    owned: bool = false,

    // Listener state.
    parent: ?*Socket = null,
    accept_q: [accept_q_size]?*Socket = @splat(null),
    accept_len: u32 = 0,
    backlog: u32 = accept_q_size,
};

var sockets: [max_sockets]Socket = undefined;
var sockets_ready = false;

// ---------------------------------------------------------------------------
// Interface state
// ---------------------------------------------------------------------------

var lock: SpinLock = undefined;
var initialized = false;
var net_ticks: u32 = 0;
var ip_id: u16 = 1;
var iss_counter: u32 = 0x13570000;
var ephemeral_counter: u16 = 0;

var our_mac: [6]u8 = platform.net_mac;
var our_ip: [4]u8 = platform.net_ip;
var our_mask: [4]u8 = platform.net_mask;
var our_gw: [4]u8 = platform.net_gw;

var frame_buf: [max_frame]u8 = undefined;
var payload_tmp: [mss]u8 = undefined;
var dhcp_out_buf: [600]u8 = undefined;
var icmp_reply_buf: [max_frame]u8 = undefined;

// Frames received from the NIC are first queued here, then processed after
// the driver's poll() returns (avoiding re-entrant driver calls).
// Frames received between 10 ms timer ticks.  This used to be only 4 slots,
// so ACK bursts or several concurrent retransmissions during a bulk transfer
// could overflow the queue and silently drop SYNs/FIN ACKs (causing stalled
// handshakes and lingering sockets).  The driver already bounds the number
// of RX descriptors it can produce per poll, so mirror that queue depth.
var rx_queue: [64][max_frame]u8 = undefined;
var rx_queue_len: [64]usize = @splat(0);
var rx_queue_head: usize = 0;
var rx_queue_count: usize = 0;

// ---------------------------------------------------------------------------
// Initialisation
// ---------------------------------------------------------------------------

pub fn init() void {
    lock.init("net");
    for (&sockets) |*s| {
        s.state = .free;
    }
    sockets_ready = true;

    if (nic.getMac()) |m| {
        our_mac = m;
    }

    nic.init();

    initialized = true;
    log.info("net: {d}.{d}.{d}.{d}/{d}.{d}.{d}.{d} mac {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{
        our_ip[0],   our_ip[1],
        our_ip[2],   our_ip[3],
        our_mask[0], our_mask[1],
        our_mask[2], our_mask[3],
        our_mac[0],  our_mac[1],
        our_mac[2],  our_mac[3],
        our_mac[4],  our_mac[5],
    });
}

pub fn ourAddress() [4]u8 {
    return our_ip;
}

// ---------------------------------------------------------------------------
// Socket allocation
// ---------------------------------------------------------------------------

fn resetSocket(s: *Socket) void {
    s.state = .closed;
    s.local_port = 0;
    s.remote_ip = .{ 0, 0, 0, 0 };
    s.remote_port = 0;
    s.iss = 0;
    s.snd_una = 0;
    s.snd_nxt = 0;
    s.snd_wnd = 0;
    s.rcv_nxt = 0;
    s.peer_fin = false;
    s.rx_head = 0;
    s.rx_len = 0;
    s.tx_head = 0;
    s.tx_len = 0;
    s.fin_pending = false;
    s.fin_sent = false;
    s.rto_deadline = 0;
    s.rto_ticks = tcp_rto_initial;
    s.rto_retries = 0;
    s.time_wait_deadline = 0;
    s.owned = false;
    s.parent = null;
    s.accept_q = @splat(null);
    s.accept_len = 0;
    s.backlog = accept_q_size;
}

fn allocSocketLocked() ?*Socket {
    for (&sockets) |*s| {
        if (s.state == .free) {
            resetSocket(s);
            return s;
        }
    }
    return null;
}

/// Allocate a fresh, unbound socket.  Called from the socket() syscall.
pub fn allocSocket() ?*Socket {
    lock.acquire();
    defer lock.release();
    return allocSocketLocked();
}

fn freeSocketLocked(s: *Socket) void {
    // Wake anyone sleeping on this socket before recycling it.
    Process.wakeUp(@intFromPtr(&s.state));
    s.state = .free;
    s.owned = false;
    s.peer_fin = false;
    s.fin_pending = false;
    s.fin_sent = false;
    s.rto_deadline = 0;
    s.accept_len = 0;
    s.parent = null;
    Process.wakeUp(@intFromPtr(&s.rx_len));
    Process.wakeUp(@intFromPtr(&s.tx_head));
    Process.wakeUp(@intFromPtr(&s.accept_q));
}

/// Terminate a connection.  If a File still owns the socket, leave the slot
/// allocated in `.closed` state so the owner's pointer never dangles or gets
/// reused by an unrelated connection; `net.close` recycles it when the File
/// is finally closed.  Unowned sockets (accept-queue children, SYN_RCVD
/// children, sockets already closed by their File) are freed immediately.
fn finishSocketLocked(s: *Socket) void {
    s.peer_fin = true;
    s.fin_pending = false;
    s.rto_deadline = 0;
    if (s.owned) {
        s.state = .closed;
        s.fin_sent = false;
        Process.wakeUp(@intFromPtr(&s.state));
        Process.wakeUp(@intFromPtr(&s.rx_len));
        Process.wakeUp(@intFromPtr(&s.tx_head));
        Process.wakeUp(@intFromPtr(&s.accept_q));
    } else {
        freeSocketLocked(s);
    }
}

// Loopback delivery queue.  Locally addressed TCP segments are queued here
// and fed back into `tcpInput` from safe drain points; processing them inline
// inside `tcpSendSegment` would recurse through the shared frame scratch
// buffers and hold the net lock across nested senders.
const loopback_slots = 16;
var loopback_queue: [loopback_slots][max_frame]u8 = undefined;
var loopback_len: [loopback_slots]usize = @splat(0);
var loopback_head: usize = 0;
var loopback_count: usize = 0;
var loopback_work: [max_frame]u8 = undefined;

fn loopbackEnqueue(seg: []const u8) void {
    if (seg.len > max_frame or loopback_count >= loopback_slots) return;
    const slot = (loopback_head + loopback_count) % loopback_slots;
    @memcpy(loopback_queue[slot][0..seg.len], seg);
    loopback_len[slot] = seg.len;
    loopback_count += 1;
}

/// Deliver queued loopback TCP segments.  Must be called with `lock` held.
fn drainLoopback() void {
    var guard: usize = 0;
    while (loopback_count > 0 and guard < 512) : (guard += 1) {
        const slot = loopback_head;
        const n = loopback_len[slot];
        @memcpy(loopback_work[0..n], loopback_queue[slot][0..n]);
        loopback_len[slot] = 0;
        loopback_head = (loopback_head + 1) % loopback_slots;
        loopback_count -= 1;
        tcpInput(our_ip, loopback_work[0..n]);
    }
}

fn nextIss() u32 {
    iss_counter +%= 64000 +% (net_ticks << 4);
    return iss_counter;
}

fn rxWindow(s: *Socket) u16 {
    return @intCast(rx_buf_size - s.rx_len);
}

// ---------------------------------------------------------------------------
// Public socket API
// ---------------------------------------------------------------------------

pub fn bind(s: *Socket, port: u16) !void {
    lock.acquire();
    defer lock.release();

    if (s.state != .closed) return error.InvalidState;
    if (port == 0) return error.InvalidPort;

    // Reject duplicate binds on the same port.
    for (&sockets) |*o| {
        if (o != s and o.local_port == port and (o.state == .bound or o.state == .listen)) {
            return error.AddressInUse;
        }
    }
    s.local_port = port;
    s.state = .bound;
}

pub fn listen(s: *Socket, backlog: i32) !void {
    lock.acquire();
    defer lock.release();

    if (s.state != .bound and s.state != .closed) return error.InvalidState;
    if (s.local_port == 0) return error.NotBound;
    const b: u32 = if (backlog <= 0) 1 else @intCast(backlog);
    s.backlog = @min(b, accept_q_size);
    s.state = .listen;
}

/// Allocate an unused local ephemeral port for an active TCP open.
fn allocEphemeralPortLocked() ?u16 {
    var tries: u32 = 0;
    while (tries < 16384) : (tries += 1) {
        ephemeral_counter +%= 1;
        const candidate: u16 = 49152 + (ephemeral_counter % 16384);
        var used = false;
        for (&sockets) |*o| {
            if (o.state == .free or o.state == .closed) continue;
            if (o.local_port == candidate) {
                used = true;
                break;
            }
        }
        if (!used) return candidate;
    }
    return null;
}

/// Active open (TCP client connect).  Blocks until the peer accepts with
/// SYN+ACK, sends RST, or the SYN retransmission budget is exhausted.
pub fn connect(s: *Socket, remote_ip_in: [4]u8, remote_port: u16) !void {
    if (remote_port == 0) return error.InvalidPort;
    if (remote_ip_in[0] == 0 and remote_ip_in[1] == 0 and remote_ip_in[2] == 0 and remote_ip_in[3] == 0) {
        return error.InvalidAddress;
    }
    // 127.0.0.0/8 is this host.  Normalize it to our interface address so the
    // loopback connection's checksum pseudo-header and 4-tuple stay coherent.
    const remote_ip: [4]u8 = if (remote_ip_in[0] == 127) our_ip else remote_ip_in;

    lock.acquire();
    defer lock.release();

    if (s.state != .closed and s.state != .bound) return error.InvalidState;
    if (s.local_port == 0) {
        s.local_port = allocEphemeralPortLocked() orelse return error.NoPortAvailable;
    } else {
        for (&sockets) |*o| {
            if (o != s and o.local_port == s.local_port and
                (o.state == .bound or o.state == .listen or o.state == .syn_sent or
                    o.state == .established))
            {
                return error.AddressInUse;
            }
        }
    }

    s.remote_ip = remote_ip;
    s.remote_port = remote_port;
    s.iss = nextIss();
    s.snd_una = s.iss;
    s.snd_nxt = s.iss +% 1;
    s.rcv_nxt = 0;
    s.snd_wnd = 0;
    s.peer_fin = false;
    s.fin_pending = false;
    s.fin_sent = false;
    s.rx_head = 0;
    s.rx_len = 0;
    s.tx_head = 0;
    s.tx_len = 0;
    s.rto_ticks = tcp_rto_initial;
    s.rto_retries = 0;
    s.state = .syn_sent;
    s.rto_deadline = net_ticks + s.rto_ticks;
    tcpSendFromSocket(s, s.iss, 0, tcp_syn, &.{}, true);
    drainLoopback();

    while (s.state == .syn_sent) {
        if (Process.currentOrNull()) |p| {
            if (p.isKilled()) return error.ProcIsKilled;
        }
        Process.sleep(@intFromPtr(&s.state), &lock);
        drainLoopback();
    }
    if (s.state == .established) return;
    return error.ConnectionFailed;
}

/// Blocking accept.  Returns a new socket in the established state.
pub fn accept(s: *Socket) !*Socket {
    lock.acquire();
    defer lock.release();

    if (s.state != .listen) return error.InvalidState;
    drainLoopback();

    while (s.accept_len == 0) {
        if (s.state != .listen) return error.Closed;
        if (Process.currentOrNull()) |p| {
            if (p.isKilled()) return error.ProcIsKilled;
        }
        Process.sleep(@intFromPtr(&s.accept_q), &lock);
        drainLoopback();
    }

    const child = s.accept_q[0].?;
    var i: usize = 1;
    while (i < s.accept_len) : (i += 1) {
        s.accept_q[i - 1] = s.accept_q[i];
    }
    s.accept_q[s.accept_len - 1] = null;
    s.accept_len -= 1;
    return child;
}

fn copyToUser(virt_addr: u64, src: []const u8) !void {
    const proc = Process.current() catch return error.NoProcess;
    try vm.uvm.copyFromKernel(proc.page_table.?, virt_addr, src.ptr, src.len);
}

fn copyFromUser(dst: []u8, virt_addr: u64) !void {
    const proc = Process.current() catch return error.NoProcess;
    try vm.kvm.copyFromUser(proc.page_table.?, dst.ptr, virt_addr, dst.len);
}

/// Blocking read from a socket.  Copies into the current process's address
/// space, mirroring the semantics of Pipe.read.
pub fn socketRead(s: *Socket, virt_addr: u64, len: u32) !u32 {
    if (len == 0) return 0;

    lock.acquire();
    defer lock.release();

    drainLoopback();
    while (s.rx_len == 0) {
        if (s.peer_fin or s.state == .free or s.state == .closed or s.state == .bound or s.state == .listen) {
            return 0; // EOF or not connected
        }
        if (s.state == .time_wait) return 0;
        if (Process.currentOrNull()) |p| {
            if (p.isKilled()) return error.ProcIsKilled;
        }
        Process.sleep(@intFromPtr(&s.rx_len), &lock);
        drainLoopback();
    }

    var done: u32 = 0;
    while (done < len and s.rx_len > 0) {
        // Copy contiguous chunk out of the ring.
        const off = s.rx_head % rx_buf_size;
        const chunk: u32 = @min(@min(len - done, s.rx_len), rx_buf_size - off);
        copyToUser(virt_addr + done, s.rx_buf[off .. off + chunk]) catch |e| return e;
        s.rx_head = (s.rx_head + chunk) % rx_buf_size;
        s.rx_len -= chunk;
        done += chunk;
    }
    return done;
}

/// Blocking write to a socket.
pub fn socketWrite(s: *Socket, virt_addr: u64, len: u32) !u32 {
    if (len == 0) return 0;

    lock.acquire();
    defer lock.release();

    var done: u32 = 0;
    while (done < len) {
        if (s.fin_pending or s.fin_sent or
            (s.state != .established and s.state != .close_wait and s.state != .fin_wait_1 and s.state != .fin_wait_2))
        {
            if (done > 0) return done;
            return error.NotConnected;
        }
        if (Process.currentOrNull()) |p| {
            if (p.isKilled()) return error.ProcIsKilled;
        }

        const free = tx_buf_size - s.tx_len;
        if (free == 0) {
            // Wake-ups happen when ACKs free transmit buffer space.  Local
            // peers need a drain pass because their ACK is queued, not
            // delivered from the NIC timer interrupt.
            drainLoopback();
            if (tx_buf_size - s.tx_len > 0) continue;
            if (s.state != .established and s.state != .close_wait and
                s.state != .fin_wait_1 and s.state != .fin_wait_2) continue;
            Process.wakeUp(@intFromPtr(&s.tx_head));
            Process.sleep(@intFromPtr(&s.tx_head), &lock);
            continue;
        }

        const chunk: u32 = @min(len - done, free);
        var tmp: [256]u8 = undefined;
        var copied: u32 = 0;
        while (copied < chunk) {
            const n: usize = @min(@as(usize, chunk - copied), tmp.len);
            copyFromUser(tmp[0..n], virt_addr + done + copied) catch |e| {
                if (done > 0) return done;
                return e;
            };
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                s.tx_buf[(s.tx_head + s.tx_len) % tx_buf_size] = tmp[i];
                s.tx_len += 1;
            }
            copied += @intCast(n);
        }
        done += chunk;

        if (s.state == .established or s.state == .close_wait) {
            tcpSendDataLocked(s);
            drainLoopback();
        }
    }
    return done;
}

/// Close a socket when its last file reference goes away.
pub fn close(s: *Socket) void {
    lock.acquire();
    defer lock.release();

    if (!s.owned) {
        // Never wrapped by a File (e.g. OOM during accept()) or already
        // detached: recycle immediately.  A session-closing socket that was
        // detached by a previous close is no longer referenced by anyone and
        // is not passed here a second time.
        if (s.state == .free) return;
        finishSocketLocked(s);
        return;
    }
    s.owned = false;

    switch (s.state) {
        .free, .closed => {
            freeSocketLocked(s);
        },
        .bound => {
            freeSocketLocked(s);
        },
        .listen => {
            // Abort children still in SYN_RCVD or waiting in the accept queue.
            for (&sockets) |*o| {
                if (o != s and o.parent == s) {
                    finishSocketLocked(o);
                }
            }
            var i: u32 = 0;
            while (i < s.accept_len) : (i += 1) {
                if (s.accept_q[i]) |child| {
                    if (!child.owned) finishSocketLocked(child);
                    s.accept_q[i] = null;
                }
            }
            freeSocketLocked(s);
        },
        .syn_sent, .syn_rcvd => {
            freeSocketLocked(s);
        },
        .established, .close_wait, .fin_wait_1, .fin_wait_2 => {
            if (!s.fin_pending and !s.fin_sent) {
                s.fin_pending = true;
                tcpSendDataLocked(s);
                drainLoopback();
            }
            // Stay in the table until FIN/ACK timers finish; finishSocketLocked
            // now sees owned=false and recycles the slot.
        },
        .closing, .last_ack, .time_wait => {
            // Already closing; state machine will reclaim the entry.
        },
    }
}

/// Half-close the write side (TCP FIN) while leaving the File/socket readable
/// for the peer's remaining response data.  Used for forwarded channel EOF.
pub fn shutdownWrite(s: *Socket) void {
    lock.acquire();
    defer lock.release();
    switch (s.state) {
        .established, .close_wait => {
            if (!s.fin_pending and !s.fin_sent) {
                s.fin_pending = true;
                tcpSendDataLocked(s);
                drainLoopback();
            }
        },
        else => {},
    }
}

/// Readiness for poll().  Returns POLLIN/POLLHUP bits.
pub fn pollReady(s: *Socket) u16 {
    lock.acquire();
    defer lock.release();

    drainLoopback();
    var ev: u16 = 0;
    switch (s.state) {
        .free, .closed, .bound => ev |= pollhup,
        .listen => {
            if (s.accept_len > 0) ev |= pollin;
        },
        else => {
            if (s.rx_len > 0) {
                ev |= pollin;
            } else if (s.peer_fin) {
                ev |= pollin | pollhup;
            }
        },
    }
    return ev;
}

// ---------------------------------------------------------------------------
// Frame transmission helpers
// ---------------------------------------------------------------------------

fn sendFrame(len_in: usize) void {
    var len = len_in;
    if (len < 60) {
        // Ethernet minimum frame size without FCS.
        @memset(frame_buf[len..60], 0);
        len = 60;
    }
    _ = nic.tx(frame_buf[0..len]);
}

fn macEq(a: [6]u8, b: []const u8) bool {
    return std.mem.eql(u8, &a, b[0..6]);
}

fn ipEq(a: [4]u8, b: []const u8) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2] and a[3] == b[3];
}

fn ipInSubnet(ip: [4]u8) bool {
    for (0..4) |i| {
        if ((ip[i] & our_mask[i]) != (our_ip[i] & our_mask[i])) return false;
    }
    return true;
}

fn arpFind(ip: [4]u8) ?*ArpEntry {
    for (&arp_table) |*e| {
        if (e.used and std.mem.eql(u8, &e.ip, &ip)) return e;
    }
    return null;
}

fn arpAlloc(ip: [4]u8) *ArpEntry {
    if (arpFind(ip)) |e| return e;
    for (&arp_table) |*e| {
        if (!e.used) {
            e.* = .{};
            e.used = true;
            e.ip = ip;
            return e;
        }
    }
    // Evict the oldest entry.
    var oldest = &arp_table[0];
    for (&arp_table) |*e| {
        if (e.updated < oldest.updated) oldest = e;
    }
    oldest.* = .{};
    oldest.used = true;
    oldest.ip = ip;
    return oldest;
}

fn arpLearn(ip: [4]u8, mac: [6]u8) void {
    if (ip[0] == 0 and ip[1] == 0 and ip[2] == 0 and ip[3] == 0) return;
    const e = arpAlloc(ip);
    e.mac = mac;
    e.valid = true;
    e.updated = net_ticks;

    if (e.pending_len > 0) {
        const len = e.pending_len;
        @memcpy(frame_buf[0..len], e.pending[0..len]);
        @memcpy(frame_buf[0..6], &mac);
        e.pending_len = 0;
        sendFrame(len);
    }
}

fn arpSendRequest(target: [4]u8) void {
    var b: [60]u8 = @splat(0);
    @memset(b[0..6], 0xff);
    @memcpy(b[6..12], &our_mac);
    wr16(&b, 12, 0x0806);
    // ARP payload at 14
    wr16(&b, 14, 1); // HTYPE ethernet
    wr16(&b, 16, 0x0800); // PTYPE IPv4
    b[18] = 6;
    b[19] = 4;
    wr16(&b, 20, 1); // request
    @memcpy(b[22..28], &our_mac);
    @memcpy(b[28..32], &our_ip);
    // tha 32..38 zero
    @memcpy(b[38..42], &target);
    _ = nic.tx(b[0..60]);
}

fn arpInput(pkt: []const u8) void {
    if (pkt.len < 28) return;
    if (rd16(pkt, 0) != 1 or rd16(pkt, 2) != 0x0800) return;
    if (pkt[4] != 6 or pkt[5] != 4) return;
    const op = rd16(pkt, 6);
    var sha: [6]u8 = undefined;
    var spa: [4]u8 = undefined;
    var tpa: [4]u8 = undefined;
    @memcpy(&sha, pkt[8..14]);
    @memcpy(&spa, pkt[14..18]);
    @memcpy(&tpa, pkt[24..28]);

    arpLearn(spa, sha);

    if (op == 1 and ipEq(our_ip, &tpa)) {
        var b: [60]u8 = @splat(0);
        @memcpy(b[0..6], &sha);
        @memcpy(b[6..12], &our_mac);
        wr16(&b, 12, 0x0806);
        wr16(&b, 14, 1);
        wr16(&b, 16, 0x0800);
        b[18] = 6;
        b[19] = 4;
        wr16(&b, 20, 2); // reply
        @memcpy(b[22..28], &our_mac);
        @memcpy(b[28..32], &our_ip);
        @memcpy(b[32..38], &sha);
        @memcpy(b[38..42], &spa);
        _ = nic.tx(b[0..60]);
    }
}

/// Send the Ethernet frame currently in `frame_buf` (length includes Ethernet
/// header, IP header, payload) to `dst_ip`, resolving ARP on demand.
fn ipTransmit(dst_ip: [4]u8, frame_len: usize) void {
    const next_hop = if (dst_ip[0] == 255 and dst_ip[1] == 255 and dst_ip[2] == 255 and dst_ip[3] == 255)
        dst_ip
    else if (ipInSubnet(dst_ip))
        dst_ip
    else
        our_gw;

    if (next_hop[0] == 255 and next_hop[1] == 255 and next_hop[2] == 255 and next_hop[3] == 255) {
        // Limited broadcast (e.g. ARP is built separately); send to ff:ff.
        @memset(frame_buf[0..6], 0xff);
        sendFrame(frame_len);
        return;
    }

    if (arpFind(next_hop)) |e| {
        if (e.valid and net_ticks -% e.updated < arp_ttl_ticks) {
            @memcpy(frame_buf[0..6], &e.mac);
            sendFrame(frame_len);
            return;
        }
        // Stale or unresolved: store the frame and ask again.
        @memcpy(e.pending[0..frame_len], frame_buf[0..frame_len]);
        e.pending_len = frame_len;
        arpSendRequest(next_hop);
        return;
    }

    const e = arpAlloc(next_hop);
    @memcpy(e.pending[0..frame_len], frame_buf[0..frame_len]);
    e.pending_len = frame_len;
    arpSendRequest(next_hop);
}

// ---------------------------------------------------------------------------
// IP / ICMP input
// ---------------------------------------------------------------------------

fn ipOutputSimple(proto: u8, dst_ip: [4]u8, payload: []const u8) void {
    const total = 14 + 20 + payload.len;
    if (total > max_frame) return;
    @memset(frame_buf[0..34], 0);
    @memcpy(frame_buf[6..12], &our_mac);
    wr16(frame_buf[0..], 12, 0x0800);
    frame_buf[14] = 0x45;
    frame_buf[15] = 0;
    wr16(frame_buf[0..], 16, @intCast(20 + payload.len));
    wr16(frame_buf[0..], 18, ip_id);
    ip_id +%= 1;
    wr16(frame_buf[0..], 20, 0x4000); // DF
    frame_buf[22] = 64;
    frame_buf[23] = proto;
    frame_buf[24] = 0;
    frame_buf[25] = 0;
    @memcpy(frame_buf[26..30], &our_ip);
    @memcpy(frame_buf[30..34], &dst_ip);
    wr16(frame_buf[0..], 24, inetChecksum(frame_buf[14..34]));
    @memcpy(frame_buf[34 .. 34 + payload.len], payload);
    ipTransmit(dst_ip, total);
}

fn ipInput(pkt: []const u8) void {
    if (pkt.len < 20) return;
    if (pkt[0] >> 4 != 4) return;
    const ihl: usize = @as(usize, pkt[0] & 0x0f) * 4;
    if (ihl < 20 or ihl > pkt.len) return;
    const total = rd16(pkt, 2);
    if (total < ihl or total > pkt.len) return;

    if (rawFold(cksumAdd(0, pkt[0..ihl])) != 0xffff) return;

    var src_ip: [4]u8 = undefined;
    var dst_ip: [4]u8 = undefined;
    @memcpy(&src_ip, pkt[12..16]);
    @memcpy(&dst_ip, pkt[16..20]);

    // Accept unicast to us, limited broadcast (255.255.255.255) and the
    // directed subnet broadcast.  DHCP clients use the broadcasts before they
    // know their address.
    var for_us = ipEq(our_ip, &dst_ip);
    if (!for_us) {
        var all_ones = true;
        var subnet_bcast = true;
        for (0..4) |i| {
            if (dst_ip[i] != 255) all_ones = false;
            const bc = our_ip[i] | ~our_mask[i];
            if (dst_ip[i] != bc) subnet_bcast = false;
        }
        for_us = all_ones or subnet_bcast;
    }
    if (!for_us) return;
    // Do not accept packets with source 255.255.255.255 etc.
    if (src_ip[0] == 255) return;

    const proto = pkt[9];
    const payload = pkt[ihl..total];
    switch (proto) {
        ip_proto_icmp => icmpInput(src_ip, payload),
        ip_proto_tcp => tcpInput(src_ip, payload),
        ip_proto_udp => udpInput(src_ip, dst_ip, payload),
        else => {},
    }
}

fn icmpInput(src_ip: [4]u8, pkt: []const u8) void {
    if (pkt.len < 8) return;
    if (pkt[0] != 8 or pkt[1] != 0) return; // echo request only
    if (rawFold(cksumAdd(0, pkt)) != 0xffff) return;

    const len = pkt.len;
    if (len > icmp_reply_buf.len) return;
    @memcpy(icmp_reply_buf[0..len], pkt);
    icmp_reply_buf[0] = 0; // echo reply
    icmp_reply_buf[1] = 0;
    icmp_reply_buf[2] = 0;
    icmp_reply_buf[3] = 0;
    wr16(&icmp_reply_buf, 2, inetChecksum(icmp_reply_buf[0..len]));
    ipOutputSimple(ip_proto_icmp, src_ip, icmp_reply_buf[0..len]);
}

// ---------------------------------------------------------------------------
// UDP / DHCP
// ---------------------------------------------------------------------------

fn udpChecksumValid(src_ip: [4]u8, dst_ip: [4]u8, udp_seg: []const u8) bool {
    if (rd16(udp_seg, 6) == 0) return true; // checksum optional in IPv4 UDP
    var sum: u32 = 0;
    sum = cksumAdd(sum, &src_ip);
    sum = cksumAdd(sum, &dst_ip);
    sum += ip_proto_udp;
    sum += @as(u32, @intCast(udp_seg.len));
    sum = cksumAdd(sum, udp_seg);
    return rawFold(sum) == 0xffff;
}

fn sendUdp(dst_ip: [4]u8, sport: u16, dport: u16, payload: []const u8) void {
    const udp_len = 8 + payload.len;
    const total = 14 + 20 + udp_len;
    if (total > max_frame) return;

    @memset(frame_buf[0..34], 0);
    @memcpy(frame_buf[6..12], &our_mac);
    wr16(frame_buf[0..], 12, 0x0800);

    frame_buf[14] = 0x45;
    frame_buf[15] = 0;
    wr16(frame_buf[0..], 16, @intCast(20 + udp_len));
    wr16(frame_buf[0..], 18, ip_id);
    ip_id +%= 1;
    wr16(frame_buf[0..], 20, 0x4000);
    frame_buf[22] = 64;
    frame_buf[23] = ip_proto_udp;
    frame_buf[24] = 0;
    frame_buf[25] = 0;
    @memcpy(frame_buf[26..30], &our_ip);
    @memcpy(frame_buf[30..34], &dst_ip);
    wr16(frame_buf[0..], 24, inetChecksum(frame_buf[14..34]));

    const u = frame_buf[34..total];
    wr16(u, 0, sport);
    wr16(u, 2, dport);
    wr16(u, 4, @intCast(udp_len));
    wr16(u, 6, 0);
    @memcpy(u[8 .. 8 + payload.len], payload);

    var sum: u32 = 0;
    sum = cksumAdd(sum, &our_ip);
    sum = cksumAdd(sum, &dst_ip);
    sum += ip_proto_udp;
    sum += @as(u32, @intCast(udp_len));
    sum = cksumAdd(sum, u[0..udp_len]);
    var csum: u16 = @truncate(~@as(u32, rawFold(sum)));
    if (csum == 0) csum = 0xffff;
    wr16(u, 6, csum);

    ipTransmit(dst_ip, total);
}

fn udpInput(src_ip: [4]u8, dst_ip: [4]u8, seg: []const u8) void {
    if (seg.len < 8) return;
    const sport = rd16(seg, 0);
    const dport = rd16(seg, 2);
    const ulen: usize = rd16(seg, 4);
    if (ulen < 8 or ulen > seg.len) return;
    // The pseudo-header uses the actual IPv4 destination (e.g.
    // 255.255.255.255 for DHCP broadcasts), not always our unicast IP.
    if (!udpChecksumValid(src_ip, dst_ip, seg[0..ulen])) return;

    if (dport == 67) {
        // DHCP server: mirrors the official Milk-V usb0 dnsmasq setup
        // (server 192.168.42.1, pool .2-.242, no router/DNS options).
        log.debug("DHCP request from port {d}, {d} bytes", .{ sport, ulen - 8 });
        const cfg = dhcp.Config{ .ip = our_ip, .mask = our_mask };
        if (dhcp.handle(seg[8..ulen], cfg, &dhcp_out_buf)) |n| {
            log.debug("DHCP reply {d} bytes", .{n});
            sendUdp(.{ 255, 255, 255, 255 }, 67, 68, dhcp_out_buf[0..n]);
        }
    }
}

// ---------------------------------------------------------------------------
// TCP output
// ---------------------------------------------------------------------------

fn tcpSendSegment(
    src_ip: [4]u8,
    dst_ip: [4]u8,
    sport: u16,
    dport: u16,
    seq: u32,
    ack: u32,
    flags: u8,
    window: u16,
    payload: []const u8,
    with_mss: bool,
) void {
    const tcp_hl: usize = if (with_mss) 24 else 20;
    const total = 14 + 20 + tcp_hl + payload.len;
    if (total > max_frame) return;

    @memset(frame_buf[0..34], 0);
    @memcpy(frame_buf[6..12], &our_mac);
    wr16(frame_buf[0..], 12, 0x0800);

    // IPv4 header
    frame_buf[14] = 0x45;
    frame_buf[15] = 0;
    wr16(frame_buf[0..], 16, @intCast(20 + tcp_hl + payload.len));
    wr16(frame_buf[0..], 18, ip_id);
    ip_id +%= 1;
    wr16(frame_buf[0..], 20, 0x4000);
    frame_buf[22] = 64;
    frame_buf[23] = ip_proto_tcp;
    frame_buf[24] = 0;
    frame_buf[25] = 0;
    @memcpy(frame_buf[26..30], &src_ip);
    @memcpy(frame_buf[30..34], &dst_ip);
    wr16(frame_buf[0..], 24, inetChecksum(frame_buf[14..34]));

    // TCP header (at offset 34)
    const t = frame_buf[34..total];
    wr16(t, 0, sport);
    wr16(t, 2, dport);
    wr32(t, 4, seq);
    wr32(t, 8, ack);
    t[12] = @intCast((tcp_hl / 4) << 4);
    t[13] = flags;
    wr16(t, 14, window);
    wr16(t, 16, 0);
    wr16(t, 18, 0);
    if (with_mss) {
        t[20] = 2; // MSS option
        t[21] = 4;
        wr16(t, 22, mss);
    }
    if (payload.len > 0) @memcpy(t[tcp_hl .. tcp_hl + payload.len], payload);

    // TCP checksum over pseudo header + TCP segment (checksum field is 0).
    const tcp_len: u16 = @intCast(tcp_hl + payload.len);
    var sum: u32 = 0;
    sum = cksumAdd(sum, &src_ip);
    sum = cksumAdd(sum, &dst_ip);
    sum += 6; // protocol
    sum += @as(u32, tcp_len);
    sum = cksumAdd(sum, frame_buf[34 .. 34 + tcp_len]);
    wr16(frame_buf[34..], 16, @truncate(~@as(u32, rawFold(sum))));

    if (ipEq(src_ip, &our_ip) and ipEq(dst_ip, &our_ip)) {
        loopbackEnqueue(frame_buf[34 .. 34 + tcp_len]);
        return;
    }
    ipTransmit(dst_ip, total);
}

fn tcpSendFromSocket(s: *Socket, seq: u32, ack: u32, flags: u8, payload: []const u8, with_mss: bool) void {
    tcpSendSegment(our_ip, s.remote_ip, s.local_port, s.remote_port, seq, ack, flags, rxWindow(s), payload, with_mss);
}

fn tcpSendAck(s: *Socket) void {
    tcpSendFromSocket(s, s.snd_nxt, s.rcv_nxt, tcp_ack, &.{}, false);
}

fn tcpSendSynAck(s: *Socket) void {
    tcpSendFromSocket(s, s.iss, s.rcv_nxt, tcp_syn | tcp_ack, &.{}, true);
}

fn armRto(s: *Socket) void {
    if (s.rto_deadline == 0) {
        s.rto_deadline = net_ticks + s.rto_ticks;
    }
}

/// Transmit as much buffered data as the peer's window allows, then a FIN if
/// one is pending and all data has been sent.
fn tcpSendDataLocked(s: *Socket) void {
    if (s.state != .established and s.state != .close_wait) return;

    while (true) {
        const data_sent: u32 = s.snd_nxt -% s.snd_una; // no FIN while state is established/close_wait
        const unsent: u32 = if (s.tx_len > data_sent) s.tx_len - data_sent else 0;

        if (unsent == 0) break;
        const wnd_free: u32 = if (s.snd_wnd > data_sent) s.snd_wnd - data_sent else 0;
        if (wnd_free == 0) break;

        const n: u32 = @min(unsent, @min(wnd_free, @as(u32, mss)));
        const off = (s.tx_head + data_sent) % tx_buf_size;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            payload_tmp[i] = s.tx_buf[(off + i) % tx_buf_size];
        }

        tcpSendFromSocket(s, s.snd_nxt, s.rcv_nxt, tcp_ack | tcp_psh, payload_tmp[0..n], false);
        s.snd_nxt +%= n;
        armRto(s);
    }

    // Send FIN once every buffered byte has been transmitted.
    if (s.fin_pending and !s.fin_sent) {
        const data_sent: u32 = s.snd_nxt -% s.snd_una;
        if (data_sent == s.tx_len) {
            s.state = if (s.peer_fin) .last_ack else .fin_wait_1;
            tcpSendFromSocket(s, s.snd_nxt, s.rcv_nxt, tcp_fin | tcp_ack, &.{}, false);
            s.snd_nxt +%= 1;
            s.fin_sent = true;
            armRto(s);
        }
    }
}

// ---------------------------------------------------------------------------
// TCP input
// ---------------------------------------------------------------------------

fn findConnection(src_ip: [4]u8, src_port: u16, dst_port: u16) ?*Socket {
    for (&sockets) |*s| {
        switch (s.state) {
            .free, .closed, .bound, .listen => continue,
            else => {},
        }
        if (s.local_port == dst_port and s.remote_port == src_port and std.mem.eql(u8, &s.remote_ip, &src_ip)) {
            return s;
        }
    }
    return null;
}

fn findListener(dst_port: u16) ?*Socket {
    for (&sockets) |*s| {
        if (s.state == .listen and s.local_port == dst_port) return s;
    }
    return null;
}

fn listenerChildCount(l: *Socket) u32 {
    var n: u32 = 0;
    for (&sockets) |*s| {
        if (s.state == .syn_rcvd and s.parent == l) n += 1;
    }
    return n + l.accept_len;
}

fn enqueueAccept(l: *Socket, child: *Socket) bool {
    if (l.state != .listen) return false;
    if (l.accept_len >= accept_q_size) return false;
    l.accept_q[l.accept_len] = child;
    l.accept_len += 1;
    child.parent = null;
    Process.wakeUp(@intFromPtr(&l.accept_q));
    return true;
}

fn sendReset(src_ip: [4]u8, dst_ip: [4]u8, sport: u16, dport: u16, seg_seq: u32, seg_ack: u32, flags: u8, payload_len: u32) void {
    if (flags & tcp_rst != 0) return;
    var seq: u32 = 0;
    var ack: u32 = 0;
    var out_flags: u8 = tcp_rst;
    if (flags & tcp_ack != 0) {
        seq = seg_ack;
    } else {
        seq = 0;
        ack = seg_seq +% payload_len;
        if (flags & tcp_syn != 0) ack +%= 1;
        if (flags & tcp_fin != 0) ack +%= 1;
        out_flags |= tcp_ack;
    }
    tcpSendSegment(dst_ip, src_ip, dport, sport, seq, ack, out_flags, 0, &.{}, false);
}

fn tcpHandleSyn(listener: *Socket, src_ip: [4]u8, sport: u16, seq: u32, window: u16) void {
    log.debug("SYN from {d}.{d}.{d}.{d}:{d} -> port {d}", .{ src_ip[0], src_ip[1], src_ip[2], src_ip[3], sport, listener.local_port });
    if (listenerChildCount(listener) >= listener.backlog) return;

    const child = allocSocketLocked() orelse return;
    child.state = .syn_rcvd;
    child.local_port = listener.local_port;
    child.remote_ip = src_ip;
    child.remote_port = sport;
    child.parent = listener;
    child.iss = nextIss();
    child.snd_una = child.iss;
    child.snd_nxt = child.iss +% 1;
    child.snd_wnd = window;
    child.rcv_nxt = seq +% 1;
    child.rto_ticks = tcp_rto_initial;
    child.rto_retries = 0;
    child.rto_deadline = net_ticks + child.rto_ticks;
    tcpSendSynAck(child);
}

/// Consume in-order payload bytes, then a FIN if it immediately follows.
fn tcpAcceptData(s: *Socket, seg_seq: u32, payload: []const u8, has_fin: bool) void {
    const fin_seq = seg_seq +% @as(u32, @intCast(payload.len));

    var data = payload;
    var data_seq = seg_seq;
    if (seqLt(seg_seq, s.rcv_nxt)) {
        // Trim bytes we have already received (retransmissions / overlap).
        const overlap: u32 = s.rcv_nxt -% seg_seq;
        if (overlap >= data.len) {
            data = data[data.len..];
        } else {
            data = data[overlap..];
        }
        data_seq = s.rcv_nxt;
    }

    // Only in-order data starting at rcv_nxt is accepted.  Out-of-order
    // segments are dropped; the duplicate ACK we send makes the peer
    // retransmit them.
    if (data.len > 0 and data_seq == s.rcv_nxt) {
        const free: u32 = rx_buf_size - s.rx_len;
        const n: u32 = @min(@as(u32, @intCast(data.len)), free);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            s.rx_buf[(s.rx_head + s.rx_len) % rx_buf_size] = data[i];
            s.rx_len += 1;
        }
        s.rcv_nxt +%= n;
        if (n > 0) Process.wakeUp(@intFromPtr(&s.rx_len));
    }

    if (has_fin and !s.peer_fin and fin_seq == s.rcv_nxt) {
        s.rcv_nxt +%= 1;
        s.peer_fin = true;
        Process.wakeUp(@intFromPtr(&s.rx_len));

        switch (s.state) {
            .established => s.state = .close_wait,
            .fin_wait_1 => s.state = .closing,
            .fin_wait_2 => {
                s.state = .time_wait;
                s.time_wait_deadline = net_ticks + time_wait_ticks;
            },
            .time_wait => {
                s.time_wait_deadline = net_ticks + time_wait_ticks;
            },
            else => {},
        }
    }
}

fn tcpProcessAck(s: *Socket, ack: u32, window: u16) void {
    s.snd_wnd = window;

    if (seqLt(ack, s.snd_una) or seqLt(s.snd_nxt, ack)) {
        return; // old or invalid ACK
    }

    const acked: u32 = ack -% s.snd_una;
    if (acked == 0) return;

    // How many payload bytes does this ACK cover?  The FIN, if sent, is the
    // very last sequence number and is not part of tx_len.
    const payload_end: u32 = s.snd_nxt -% (if (s.fin_sent) @as(u32, 1) else 0);
    var data_acked: u32 = 0;
    if (seqLt(s.snd_una, payload_end)) {
        const upto: u32 = if (seqLeq(ack, payload_end)) ack else payload_end;
        data_acked = upto -% s.snd_una;
        if (data_acked > s.tx_len) data_acked = s.tx_len;
    }

    if (data_acked > 0) {
        s.tx_head = (s.tx_head + data_acked) % tx_buf_size;
        s.tx_len -= data_acked;
        Process.wakeUp(@intFromPtr(&s.tx_head));
    }
    s.snd_una = ack;

    if (s.snd_una == s.snd_nxt) {
        s.rto_deadline = 0;
        s.rto_retries = 0;
        s.rto_ticks = tcp_rto_initial;

        if (s.fin_sent) {
            switch (s.state) {
                .fin_wait_1 => {
                    s.state = .fin_wait_2;
                    s.time_wait_deadline = net_ticks + fin_wait_2_ticks;
                },
                .closing => {
                    s.state = .time_wait;
                    s.time_wait_deadline = net_ticks + time_wait_ticks;
                },
                .last_ack => {
                    finishSocketLocked(s);
                    return;
                },
                else => {},
            }
        }
    } else {
        // New data was acknowledged: restart the retransmission timer.
        s.rto_retries = 0;
        s.rto_ticks = tcp_rto_initial;
        s.rto_deadline = net_ticks + s.rto_ticks;
    }
}

fn tcpInput(src_ip: [4]u8, seg: []const u8) void {
    if (seg.len < 20) return;

    const sport = rd16(seg, 0);
    const dport = rd16(seg, 2);
    const seq = rd32(seg, 4);
    const ack = rd32(seg, 8);
    const data_off: usize = @as(usize, seg[12] >> 4) * 4;
    const flags = seg[13];
    const window = rd16(seg, 14);
    if (data_off < 20 or data_off > seg.len) return;
    if (seg.len > 0xffff) return;
    const total_len: u16 = @intCast(seg.len);

    // Verify the TCP checksum (pseudo header + segment).
    var sum: u32 = 0;
    sum = cksumAdd(sum, &src_ip);
    sum = cksumAdd(sum, &our_ip);
    sum += 6;
    sum += @as(u32, total_len);
    sum = cksumAdd(sum, seg[0..total_len]);
    if (rawFold(sum) != 0xffff) return;

    const payload = seg[data_off..total_len];

    // A fresh SYN may reuse the exact 4-tuple of a connection that is still
    // lingering in TIME_WAIT (Linux clients frequently reuse the ephemeral
    // port right after a previous session).  Drop the old entry and let the
    // listener accept the new connection.
    var maybe_conn = findConnection(src_ip, sport, dport);
    if (maybe_conn) |s| {
        // A fresh SYN (no ACK) on the same 4-tuple as an existing connection
        // that is not in SYN_RCVD means the peer has started a new connection
        // (typically reusing the ephemeral port while the old socket lingers
        // in FIN_WAIT/TIME_WAIT).  Recycle the old entry for the listener.
        if (s.state != .syn_rcvd and (flags & tcp_syn != 0) and (flags & tcp_ack == 0)) {
            finishSocketLocked(s);
            maybe_conn = null;
        }
    }

    if (maybe_conn) |s| {
        if (flags & tcp_rst != 0) {
            // Reset: abort the connection (and wake blocked readers/writers).
            if (s.state == .listen) return;
            if (s.state == .syn_rcvd) {
                finishSocketLocked(s);
                return;
            }
            finishSocketLocked(s);
            return;
        }

        switch (s.state) {
            .syn_sent => {
                if (flags & tcp_ack == 0 or ack != s.snd_nxt) {
                    // Stale/duplicate acknowledgement; keep waiting (or let
                    // the SYN RTO retry).
                    return;
                }
                if (flags & tcp_syn == 0) {
                    // ACK without SYN is invalid for a half-open connection.
                    return;
                }
                s.rcv_nxt = seq +% 1;
                s.snd_una = ack;
                s.snd_wnd = window;
                s.rto_deadline = 0;
                s.rto_retries = 0;
                s.rto_ticks = tcp_rto_initial;
                s.state = .established;
                log.debug("outbound connection established port {d} <-> {d}", .{ s.local_port, s.remote_port });
                tcpSendAck(s);
                Process.wakeUp(@intFromPtr(&s.state));
                // Fall through so payload/FIN is handled if present.
            },
            .syn_rcvd => {
                if (flags & tcp_syn != 0 and flags & tcp_ack == 0) {
                    // Retransmitted SYN.
                    s.rcv_nxt = seq +% 1;
                    tcpSendSynAck(s);
                    return;
                }
                if (flags & tcp_ack != 0 and ack == s.snd_nxt) {
                    s.snd_una = ack;
                    s.snd_wnd = window;
                    s.rto_deadline = 0;
                    s.rto_retries = 0;
                    s.rto_ticks = tcp_rto_initial;
                    s.state = .established;
                    log.debug("connection established port {d} <-> {d}", .{ s.local_port, s.remote_port });
                    const listener = s.parent;
                    if (listener) |l| {
                        if (!enqueueAccept(l, s)) {
                            finishSocketLocked(s);
                            return;
                        }
                    } else {
                        finishSocketLocked(s);
                        return;
                    }
                    // Fall through: the packet may carry data or FIN.
                } else {
                    return;
                }
            },
            else => {},
        }

        if (s.state == .free or s.state == .listen) return;

        // Process ACK.
        if (flags & tcp_ack != 0) {
            tcpProcessAck(s, ack, window);
            if (s.state == .free) return;
        }

        // States where received data is meaningful (or must be ACKed).
        switch (s.state) {
            .established, .close_wait, .fin_wait_1, .fin_wait_2, .closing, .last_ack, .time_wait => {
                const has_fin = flags & tcp_fin != 0;
                if (payload.len > 0 or has_fin) {
                    tcpAcceptData(s, seq, payload, has_fin);
                    tcpSendAck(s);
                }
                // Possibly the peer opened our window; push more data / FIN.
                if (s.state == .established or s.state == .close_wait) {
                    tcpSendDataLocked(s);
                }
            },
            else => {},
        }
        return;
    }

    // No existing connection: maybe a listener.
    if (flags & tcp_syn != 0 and flags & tcp_ack == 0) {
        log.debug("no connection for dport={d}; trying listener", .{dport});
        if (findListener(dport)) |l| {
            tcpHandleSyn(l, src_ip, sport, seq, window);
            return;
        }
    }

    // Nothing matched: send RST unless this was itself a RST.
    sendReset(src_ip, our_ip, sport, dport, seq, ack, flags, @intCast(payload.len));
}

// ---------------------------------------------------------------------------
// Timers and poll
// ---------------------------------------------------------------------------

fn retransmit(s: *Socket) void {
    switch (s.state) {
        .syn_sent => {
            tcpSendFromSocket(s, s.iss, 0, tcp_syn, &.{}, true);
        },
        .syn_rcvd => {
            tcpSendSynAck(s);
        },
        .established, .close_wait, .fin_wait_1, .closing, .last_ack => {
            if (s.snd_una == s.snd_nxt) return;
            const payload_end: u32 = s.snd_nxt -% (if (s.fin_sent) @as(u32, 1) else 0);
            if (s.fin_sent and s.snd_una == payload_end) {
                // Only the FIN is outstanding.
                tcpSendFromSocket(s, s.snd_una, s.rcv_nxt, tcp_fin | tcp_ack, &.{}, false);
            } else {
                var seg_len: u32 = @min(payload_end -% s.snd_una, @as(u32, mss));
                if (seg_len > s.tx_len) seg_len = s.tx_len;
                if (seg_len == 0) return;
                const off = s.tx_head % tx_buf_size;
                var i: u32 = 0;
                while (i < seg_len) : (i += 1) {
                    payload_tmp[i] = s.tx_buf[(off + i) % tx_buf_size];
                }
                tcpSendFromSocket(s, s.snd_una, s.rcv_nxt, tcp_ack | tcp_psh, payload_tmp[0..seg_len], false);
            }
        },
        else => {},
    }
}

fn tcpTimers() void {
    for (&sockets) |*s| {
        switch (s.state) {
            .free, .closed, .bound, .listen => continue,
            .time_wait => {
                if (@as(i32, @bitCast(net_ticks -% s.time_wait_deadline)) >= 0) {
                    finishSocketLocked(s);
                }
            },
            .syn_sent => {
                if (s.rto_deadline != 0 and @as(i32, @bitCast(net_ticks -% s.rto_deadline)) >= 0) {
                    s.rto_retries += 1;
                    if (s.rto_retries > 3) {
                        finishSocketLocked(s);
                        continue;
                    }
                    retransmit(s);
                    s.rto_ticks = @min(s.rto_ticks * 2, tcp_rto_max);
                    s.rto_deadline = net_ticks + s.rto_ticks;
                }
            },
            .fin_wait_2 => {
                if (@as(i32, @bitCast(net_ticks -% s.time_wait_deadline)) >= 0) {
                    finishSocketLocked(s);
                } else if (s.rto_deadline != 0 and @as(i32, @bitCast(net_ticks -% s.rto_deadline)) >= 0) {
                    s.rto_deadline = 0;
                }
            },
            else => {
                if (s.rto_deadline != 0 and @as(i32, @bitCast(net_ticks -% s.rto_deadline)) >= 0) {
                    s.rto_retries += 1;
                    if (s.rto_retries > 8) {
                        // Peer vanished; abort connection.
                        finishSocketLocked(s);
                        continue;
                    }
                    retransmit(s);
                    s.rto_ticks = @min(s.rto_ticks * 2, tcp_rto_max);
                    s.rto_deadline = net_ticks + s.rto_ticks;
                }
            },
        }
    }
}

fn onFrame(frame: []const u8) void {
    if (rx_queue_count >= rx_queue.len) return;
    if (frame.len > max_frame) return;
    const slot = (rx_queue_head + rx_queue_count) % rx_queue.len;
    @memcpy(rx_queue[slot][0..frame.len], frame);
    rx_queue_len[slot] = frame.len;
    rx_queue_count += 1;
}

fn handleFrame(frame: []const u8) void {
    if (frame.len < 14) return;

    // Destination filter: us, broadcast, or multicast.
    if (!macEq(our_mac, frame[0..6]) and frame[0] != 0xff and (frame[0] & 1) == 0) return;

    const ethertype = rd16(frame, 12);
    const payload = frame[14..];

    if (ethertype == 0x0806) {
        arpInput(payload);
        return;
    }
    if (ethertype != 0x0800) return;

    // Learn/refresh the sender's ARP entry from any IPv4 frame.
    if (payload.len >= 20) {
        var sip: [4]u8 = undefined;
        var smac: [6]u8 = undefined;
        @memcpy(&sip, payload[12..16]);
        @memcpy(&smac, frame[6..12]);
        if (ipInSubnet(sip)) {
            arpLearn(sip, smac);
        }
    }
    ipInput(payload);
}

/// Called from the 10 ms timer tick on CPU 0.  Polls the NIC, processes all
/// queued frames and advances TCP timers.
pub fn poll() void {
    if (!initialized) return;

    lock.acquire();
    defer lock.release();

    net_ticks +%= 1;

    nic.poll(&onFrame);
    while (rx_queue_count > 0) {
        const slot = rx_queue_head;
        rx_queue_head = (rx_queue_head + 1) % rx_queue.len;
        rx_queue_count -= 1;
        handleFrame(rx_queue[slot][0..rx_queue_len[slot]]);
    }

    tcpTimers();
    drainLoopback();
    tcpTimers();
}
