//! Minimal DHCP server (RFC 2131) for the USB gadget network.
//!
//! Official Milk-V Duo images run dnsmasq on usb0 with
//!   dhcp-range=192.168.42.2,192.168.42.242,1h
//! and the board address 192.168.42.1.  This module implements the same
//! DISCOVER/OFFER and REQUEST/ACK exchange (plus INFORM) without leases: the
//! offered address is a deterministic hash of the client MAC in the official
//! pool.  No router or DNS options are sent, matching Milk-V's dnsmasq config
//! (`dhcp-option=3`, `dhcp-option=6` with empty values).
//!
//! Pure logic, no hardware or kernel dependencies, unit-testable on the host.

const std = @import("std");

pub const Config = struct {
    ip: [4]u8,
    mask: [4]u8,
    pool_first: u8 = 2,
    pool_last: u8 = 242,
    lease_seconds: u32 = 3600,
};

pub const default_config = Config{
    .ip = .{ 192, 168, 42, 1 },
    .mask = .{ 255, 255, 255, 0 },
};

const MSG_DISCOVER: u8 = 1;
const MSG_OFFER: u8 = 2;
const MSG_REQUEST: u8 = 3;
const MSG_ACK: u8 = 5;
const MSG_NAK: u8 = 6;
const MSG_RELEASE: u8 = 7;
const MSG_INFORM: u8 = 8;

const magic_cookie = [4]u8{ 0x63, 0x82, 0x53, 0x63 };

inline fn rd16(b: []const u8, off: usize) u16 {
    return (@as(u16, b[off]) << 8) | b[off + 1];
}
inline fn rd32(b: []const u8, off: usize) u32 {
    return (@as(u32, b[off]) << 24) | (@as(u32, b[off + 1]) << 16) | (@as(u32, b[off + 2]) << 8) | b[off + 3];
}
inline fn wr16(b: []u8, off: usize, v: u16) void {
    b[off] = @truncate(v >> 8);
    b[off + 1] = @truncate(v);
}
inline fn wr32(b: []u8, off: usize, v: u32) void {
    b[off] = @truncate(v >> 24);
    b[off + 1] = @truncate(v >> 16);
    b[off + 2] = @truncate(v >> 8);
    b[off + 3] = @truncate(v);
}

fn sameIp(a: [4]u8, b: []const u8) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2] and a[3] == b[3];
}

/// Deterministic address for `mac` in [pool_first, pool_last].
pub fn offerIp(cfg: Config, mac: [6]u8) [4]u8 {
    var hash: u32 = 2166136261;
    for (mac) |b| {
        hash ^= b;
        hash *%= 16777619;
    }
    const span: u32 = @as(u32, cfg.pool_last) - @as(u32, cfg.pool_first) + 1;
    var last: u8 = @intCast(@as(u32, cfg.pool_first) + (hash % span));
    if (last == cfg.ip[3]) {
        last = if (last == cfg.pool_last) cfg.pool_first else last + 1;
    }
    return .{ cfg.ip[0], cfg.ip[1], cfg.ip[2], last };
}

fn broadcastIp(cfg: Config) [4]u8 {
    return .{ cfg.ip[0] | ~cfg.mask[0], cfg.ip[1] | ~cfg.mask[1], cfg.ip[2] | ~cfg.mask[2], cfg.ip[3] | ~cfg.mask[3] };
}

const Request = struct {
    msg_type: u8 = 0,
    xid: [4]u8 = .{ 0, 0, 0, 0 },
    flags: u16 = 0,
    ciaddr: [4]u8 = .{ 0, 0, 0, 0 },
    giaddr: [4]u8 = .{ 0, 0, 0, 0 },
    chaddr: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
    requested_ip: ?[4]u8 = null,
    server_id: ?[4]u8 = null,
};

fn parse(pkt: []const u8) ?Request {
    if (pkt.len < 240) return null;
    if (pkt[0] != 1 or pkt[1] != 1 or pkt[2] != 6) return null; // BOOTREQUEST, Ethernet, 6-byte MAC
    if (!std.mem.eql(u8, pkt[236..240], &magic_cookie)) return null;

    var r = Request{};
    @memcpy(&r.xid, pkt[4..8]);
    r.flags = rd16(pkt, 10);
    @memcpy(&r.ciaddr, pkt[12..16]);
    @memcpy(&r.giaddr, pkt[24..28]);
    @memcpy(&r.chaddr, pkt[28..34]);

    var any_mac = false;
    for (r.chaddr) |b| {
        if (b != 0) any_mac = true;
    }
    if (!any_mac) return null;

    var i: usize = 240;
    while (i < pkt.len) {
        const code = pkt[i];
        if (code == 0) {
            i += 1;
            continue;
        }
        if (code == 255) break;
        if (i + 1 >= pkt.len) break;
        const len: usize = pkt[i + 1];
        if (i + 2 + len > pkt.len) break;
        const data = pkt[i + 2 .. i + 2 + len];
        switch (code) {
            53 => {
                if (len >= 1) r.msg_type = data[0];
            },
            50 => {
                if (len >= 4) r.requested_ip = .{ data[0], data[1], data[2], data[3] };
            },
            54 => {
                if (len >= 4) r.server_id = .{ data[0], data[1], data[2], data[3] };
            },
            else => {},
        }
        i += 2 + len;
    }
    if (r.msg_type == 0) return null;
    return r;
}

const Response = struct {
    buf: []u8,
    len: usize = 300,

    fn optByte(self: *Response, a: u8, b: u8) void {
        if (self.len + 3 > self.buf.len) return;
        self.buf[self.len] = a;
        self.buf[self.len + 1] = 1;
        self.buf[self.len + 2] = b;
        self.len += 3;
    }
    fn optU32(self: *Response, a: u8, v: u32) void {
        if (self.len + 6 > self.buf.len) return;
        self.buf[self.len] = a;
        self.buf[self.len + 1] = 4;
        wr32(self.buf, self.len + 2, v);
        self.len += 6;
    }
    fn optIp(self: *Response, a: u8, ip: [4]u8) void {
        if (self.len + 6 > self.buf.len) return;
        self.buf[self.len] = a;
        self.buf[self.len + 1] = 4;
        self.buf[self.len + 2] = ip[0];
        self.buf[self.len + 3] = ip[1];
        self.buf[self.len + 4] = ip[2];
        self.buf[self.len + 5] = ip[3];
        self.len += 6;
    }
};

fn buildReply(pkt: []const u8, req: Request, cfg: Config, msg_type: u8, yiaddr: [4]u8, out: []u8) ?usize {
    if (out.len < 300) return null;
    @memset(out[0..300], 0);
    out[0] = 2; // BOOTREPLY
    out[1] = 1; // Ethernet
    out[2] = 6; // hlen
    out[3] = 0; // hops
    @memcpy(out[4..8], &req.xid);
    wr16(out, 10, req.flags);
    // ciaddr is zero in server replies; giaddr and chaddr are echoed.
    @memcpy(out[24..28], &req.giaddr);
    @memcpy(out[28..44], pkt[28..44]); // chaddr + 10 bytes padding
    @memcpy(out[236..240], &magic_cookie);

    @memcpy(out[16..20], &yiaddr);
    @memcpy(out[20..24], &cfg.ip); // siaddr = next server

    var r = Response{ .buf = out };
    r.len = 240;
    r.optByte(53, msg_type);
    r.optIp(54, cfg.ip);
    if (msg_type != MSG_NAK) {
        r.optIp(1, cfg.mask);
        r.optU32(51, cfg.lease_seconds);
        r.optU32(58, cfg.lease_seconds / 2);
        r.optU32(59, (cfg.lease_seconds / 8) * 7);
        r.optIp(28, broadcastIp(cfg));
    }
    if (r.len < r.buf.len) {
        r.buf[r.len] = 255; // END
        r.len += 1;
    }
    if (r.len < 300) r.len = 300; // BOOTP minimum message size
    return r.len;
}

/// Process one DHCP client message (UDP payload) and write the reply payload
/// into `out`.  Returns the reply length, or null if no reply is required.
pub fn handle(pkt: []const u8, cfg: Config, out: []u8) ?usize {
    const req = parse(pkt) orelse return null;

    switch (req.msg_type) {
        MSG_DISCOVER => {
            const yi = offerIp(cfg, req.chaddr);
            return buildReply(pkt, req, cfg, MSG_OFFER, yi, out);
        },
        MSG_REQUEST => {
            // If the client selected a specific server, only answer when it
            // named us.
            if (req.server_id) |sid| {
                if (!sameIp(sid, &cfg.ip)) return null;
            }
            const yi = offerIp(cfg, req.chaddr);
            var requested: [4]u8 = .{ 0, 0, 0, 0 };
            var have_req = false;
            if (req.requested_ip) |rip| {
                requested = rip;
                have_req = true;
            } else {
                // Renewing state: ciaddr holds the leased address.
                var nonzero = false;
                for (req.ciaddr) |b| {
                    if (b != 0) nonzero = true;
                }
                if (nonzero) {
                    requested = req.ciaddr;
                    have_req = true;
                }
            }
            if (have_req and sameIp(requested, &yi)) {
                return buildReply(pkt, req, cfg, MSG_ACK, yi, out);
            }
            return buildReply(pkt, req, cfg, MSG_NAK, .{ 0, 0, 0, 0 }, out);
        },
        MSG_INFORM => {
            return buildReply(pkt, req, cfg, MSG_ACK, .{ 0, 0, 0, 0 }, out);
        },
        MSG_RELEASE, MSG_ACK, MSG_NAK, MSG_OFFER => return null,
        else => return null,
    }
}

test "dhcp discover and request" {
    const cfg = default_config;
    var pkt: [300]u8 = @splat(0);
    pkt[0] = 1;
    pkt[1] = 1;
    pkt[2] = 6;
    pkt[4] = 0x12;
    pkt[5] = 0x34;
    pkt[6] = 0x56;
    pkt[7] = 0x78;
    wr16(&pkt, 10, 0x8000); // broadcast flag
    const mac = [6]u8{ 0x02, 0x52, 0x4e, 0x44, 0x53, 0x01 };
    @memcpy(pkt[28..34], &mac);
    @memcpy(pkt[236..240], &magic_cookie);
    pkt[240] = 53;
    pkt[241] = 1;
    pkt[242] = MSG_DISCOVER;
    pkt[243] = 255;

    var out: [600]u8 = undefined;
    const n = handle(pkt[0..244], cfg, &out).?;
    try std.testing.expectEqual(@as(usize, 300), n);
    try std.testing.expectEqual(@as(u8, 2), out[0]); // BOOTREPLY
    try std.testing.expectEqualSlices(u8, pkt[4..8], out[4..8]); // xid
    const offered = offerIp(cfg, mac);
    try std.testing.expectEqualSlices(u8, &offered, out[16..20]);
    try std.testing.expectEqualSlices(u8, &cfg.ip, out[20..24]);
    try std.testing.expectEqualSlices(u8, &mac, out[28..34]);
    try std.testing.expectEqualSlices(u8, &magic_cookie, out[236..240]);

    // Find message type option 53 in reply.
    var i: usize = 240;
    var reply_type: u8 = 0;
    while (i < n) {
        if (out[i] == 255) break;
        if (out[i] == 0) {
            i += 1;
            continue;
        }
        const len = out[i + 1];
        if (out[i] == 53 and len == 1) reply_type = out[i + 2];
        i += 2 + len;
    }
    try std.testing.expectEqual(MSG_OFFER, reply_type);

    // Build REQUEST for the offered address.
    var reqpkt: [300]u8 = @splat(0);
    @memcpy(reqpkt[0..300], pkt[0..300]);
    @memcpy(reqpkt[44..300], pkt[44..300]);
    var o: usize = 240;
    reqpkt[o] = 53;
    reqpkt[o + 1] = 1;
    reqpkt[o + 2] = MSG_REQUEST;
    o += 3;
    reqpkt[o] = 50;
    reqpkt[o + 1] = 4;
    @memcpy(reqpkt[o + 2 .. o + 6], &offered);
    o += 6;
    reqpkt[o] = 54;
    reqpkt[o + 1] = 4;
    @memcpy(reqpkt[o + 2 .. o + 6], &cfg.ip);
    o += 6;
    reqpkt[o] = 255;
    o += 1;
    const n2 = handle(reqpkt[0..o], cfg, &out).?;
    i = 240;
    reply_type = 0;
    while (i < n2) {
        if (out[i] == 255) break;
        if (out[i] == 0) {
            i += 1;
            continue;
        }
        const len = out[i + 1];
        if (out[i] == 53 and len == 1) reply_type = out[i + 2];
        i += 2 + len;
    }
    try std.testing.expectEqual(MSG_ACK, reply_type);
    try std.testing.expectEqualSlices(u8, &offered, out[16..20]);
}
