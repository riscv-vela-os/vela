//! RNDIS 1.0 protocol encoder/decoder (USB class-independent).
//!
//! Used by the CV1800B/SG2002 DWC2 gadget driver (`driver/dwc2_rndis.zig`).  The code
//! is pure Zig with no hardware access so it can be unit-tested on the host
//! with `zig test kernel/net/rndis.zig`.

const std = @import("std");

pub const max_transfer_size: u32 = 4096;
/// RNDIS packet header (44 bytes) + one maximum-size Ethernet frame.
pub const max_rndis_packet = 44 + 1518;
pub const max_control_response = 1024;

const MSG_PACKET: u32 = 0x00000001;
const MSG_INITIALIZE: u32 = 0x00000002;
const MSG_HALT: u32 = 0x00000003;
const MSG_QUERY: u32 = 0x00000004;
const MSG_SET: u32 = 0x00000005;
const MSG_RESET: u32 = 0x00000006;
const MSG_KEEPALIVE: u32 = 0x00000008;

const MSG_INITIALIZE_CMPLT: u32 = 0x80000002;
const MSG_QUERY_CMPLT: u32 = 0x80000004;
const MSG_SET_CMPLT: u32 = 0x80000005;
const MSG_RESET_CMPLT: u32 = 0x80000006;
const MSG_KEEPALIVE_CMPLT: u32 = 0x80000008;

const STATUS_SUCCESS: u32 = 0;
const STATUS_NOT_SUPPORTED: u32 = 0xC00000BB;

const OID_GEN_SUPPORTED_LIST: u32 = 0x00010101;
const OID_GEN_HARDWARE_STATUS: u32 = 0x00010102;
const OID_GEN_MEDIA_SUPPORTED: u32 = 0x00010103;
const OID_GEN_MEDIA_IN_USE: u32 = 0x00010104;
const OID_GEN_MAXIMUM_FRAME_SIZE: u32 = 0x00010106;
const OID_GEN_LINK_SPEED: u32 = 0x00010107;
const OID_GEN_TRANSMIT_BLOCK_SIZE: u32 = 0x00010108;
const OID_GEN_RECEIVE_BLOCK_SIZE: u32 = 0x00010109;
const OID_GEN_VENDOR_ID: u32 = 0x0001010A;
const OID_GEN_VENDOR_DESCRIPTION: u32 = 0x0001010B;
const OID_GEN_CURRENT_PACKET_FILTER: u32 = 0x0001010E;
const OID_GEN_MAXIMUM_TOTAL_SIZE: u32 = 0x00010111;
const OID_GEN_PHYSICAL_MEDIUM: u32 = 0x00010112;
const OID_802_3_PERMANENT_ADDRESS: u32 = 0x01010101;
const OID_802_3_CURRENT_ADDRESS: u32 = 0x01010102;
const OID_802_3_MAXIMUM_LIST_SIZE: u32 = 0x01010103;
const OID_802_3_MULTICAST_LIST: u32 = 0x01010104;

const supported_oids = [_]u32{
    OID_GEN_SUPPORTED_LIST,
    OID_GEN_HARDWARE_STATUS,
    OID_GEN_MEDIA_SUPPORTED,
    OID_GEN_MEDIA_IN_USE,
    OID_GEN_MAXIMUM_FRAME_SIZE,
    OID_GEN_LINK_SPEED,
    OID_GEN_TRANSMIT_BLOCK_SIZE,
    OID_GEN_RECEIVE_BLOCK_SIZE,
    OID_GEN_VENDOR_ID,
    OID_GEN_VENDOR_DESCRIPTION,
    OID_GEN_CURRENT_PACKET_FILTER,
    OID_GEN_MAXIMUM_TOTAL_SIZE,
    OID_GEN_PHYSICAL_MEDIUM,
    OID_802_3_PERMANENT_ADDRESS,
    OID_802_3_CURRENT_ADDRESS,
    OID_802_3_MAXIMUM_LIST_SIZE,
    OID_802_3_MULTICAST_LIST,
};

const vendor_description = "vela RNDIS";

pub var mac: [6]u8 = .{ 0x02, 0x52, 0x4e, 0x44, 0x53, 0x01 };
pub var packet_filter: u32 = 0;
pub var initialized: bool = false;
pub var link_up: bool = false;

pub fn init(mac_addr: [6]u8) void {
    mac = mac_addr;
    packet_filter = 0;
    initialized = false;
    link_up = false;
}

pub fn resetState() void {
    packet_filter = 0;
    initialized = false;
}

inline fn rd32le(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}
inline fn wr32le(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}
inline fn wr16le(b: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, b[off..][0..2], v, .little);
}

const Resp = struct {
    buf: []u8,
    len: usize = 0,

    fn putU32(self: *Resp, v: u32) bool {
        if (self.len + 4 > self.buf.len) return false;
        wr32le(self.buf, self.len, v);
        self.len += 4;
        return true;
    }
    fn putBytes(self: *Resp, data: []const u8) bool {
        if (self.len + data.len > self.buf.len) return false;
        @memcpy(self.buf[self.len .. self.len + data.len], data);
        self.len += data.len;
        return true;
    }
    fn setU32(self: *Resp, off: usize, v: u32) void {
        wr32le(self.buf, off, v);
    }
};

fn queryData(oid: u32, out: []u8) ?[]const u8 {
    switch (oid) {
        OID_GEN_SUPPORTED_LIST => {
            for (supported_oids, 0..) |o, i| {
                if ((i + 1) * 4 > out.len) break;
                wr32le(out, i * 4, o);
            }
            return out[0 .. supported_oids.len * 4];
        },
        OID_GEN_HARDWARE_STATUS => {
            wr32le(out, 0, 0); // NdisHardwareStatusReady
            return out[0..4];
        },
        OID_GEN_MEDIA_SUPPORTED, OID_GEN_MEDIA_IN_USE, OID_GEN_PHYSICAL_MEDIUM => {
            wr32le(out, 0, 0); // 802.3
            return out[0..4];
        },
        OID_GEN_MAXIMUM_FRAME_SIZE => {
            wr32le(out, 0, 1500);
            return out[0..4];
        },
        OID_GEN_LINK_SPEED => {
            wr32le(out, 0, 4_800_000); // 100bps units -> 480 Mbps
            return out[0..4];
        },
        OID_GEN_TRANSMIT_BLOCK_SIZE, OID_GEN_RECEIVE_BLOCK_SIZE => {
            wr32le(out, 0, max_transfer_size);
            return out[0..4];
        },
        OID_GEN_VENDOR_ID => {
            wr32le(out, 0, 0x00524e44); // "RND"
            return out[0..4];
        },
        OID_GEN_VENDOR_DESCRIPTION => {
            @memcpy(out[0..vendor_description.len], vendor_description);
            out[vendor_description.len] = 0;
            return out[0 .. vendor_description.len + 1];
        },
        OID_GEN_CURRENT_PACKET_FILTER => {
            wr32le(out, 0, packet_filter);
            return out[0..4];
        },
        OID_GEN_MAXIMUM_TOTAL_SIZE => {
            wr32le(out, 0, max_transfer_size - 8);
            return out[0..4];
        },
        OID_802_3_PERMANENT_ADDRESS, OID_802_3_CURRENT_ADDRESS => {
            @memcpy(out[0..6], &mac);
            return out[0..6];
        },
        OID_802_3_MAXIMUM_LIST_SIZE => {
            wr32le(out, 0, 32);
            return out[0..4];
        },
        OID_802_3_MULTICAST_LIST => {
            return out[0..0];
        },
        else => return null,
    }
}

/// Handle one RNDIS control message (SEND_ENCAPSULATED_COMMAND payload).
/// Returns the encapsulated response to return via GET_ENCAPSULATED_RESPONSE,
/// or null if no response is expected (e.g. HALT).
pub fn handleControl(msg: []const u8, resp_buf: []u8) ?[]const u8 {
    if (msg.len < 8) return null;
    const msg_type = rd32le(msg, 0);
    const msg_len = rd32le(msg, 4);
    if (msg_len > msg.len or msg_len < 8) return null;
    const req_id = rd32le(msg, 8); // request id is at offset 8 for most msgs

    switch (msg_type) {
        MSG_INITIALIZE => {
            if (msg_len < 24) return null;
            initialized = true;
            var r = Resp{ .buf = resp_buf };
            _ = r.putU32(MSG_INITIALIZE_CMPLT);
            _ = r.putU32(52);
            _ = r.putU32(req_id);
            _ = r.putU32(STATUS_SUCCESS);
            _ = r.putU32(1); // major version
            _ = r.putU32(0); // minor version
            _ = r.putU32(0x00000001); // connectionless, link up
            _ = r.putU32(0); // 802.3 medium
            _ = r.putU32(1); // max packets per transfer
            _ = r.putU32(max_transfer_size);
            _ = r.putU32(0); // packet alignment factor
            _ = r.putU32(0); // AF list offset
            _ = r.putU32(0); // AF list size
            return r.buf[0..r.len];
        },
        MSG_QUERY => {
            if (msg_len < 24) return null;
            const oid = rd32le(msg, 12);
            // QUERY_CMPLT header: 20 bytes before data.
            var r = Resp{ .buf = resp_buf };
            _ = r.putU32(MSG_QUERY_CMPLT);
            _ = r.putU32(0); // length patched below
            _ = r.putU32(req_id);
            _ = r.putU32(STATUS_NOT_SUPPORTED);
            _ = r.putU32(0); // info length
            _ = r.putU32(0); // info offset
            const data_start = r.len;
            if (queryData(oid, resp_buf[data_start..])) |data| {
                r.len = data_start + data.len;
                r.setU32(12, STATUS_SUCCESS);
                r.setU32(16, @intCast(data.len));
                // Buffer offsets in RNDIS are relative to the RequestId field
                // (message offset 8), so the data right after this 24-byte
                // header is at offset 24 - 8 = 16.
                r.setU32(20, 16);
            }
            r.setU32(4, @intCast(r.len));
            return r.buf[0..r.len];
        },
        MSG_SET => {
            if (msg_len < 28) return null;
            const oid = rd32le(msg, 12);
            const buf_len = rd32le(msg, 16);
            const buf_off = rd32le(msg, 20);
            const data_off: usize = 8 + @as(usize, buf_off);
            const data_ok = data_off <= msg_len and buf_len <= msg_len - data_off;
            var status: u32 = STATUS_SUCCESS;
            if (oid == OID_GEN_CURRENT_PACKET_FILTER and buf_len >= 4 and data_ok) {
                packet_filter = rd32le(msg, data_off);
            } else if (oid == OID_802_3_MULTICAST_LIST) {
                // Accept any multicast list (we deliver everything to the stack).
            } else if (oid == OID_GEN_CURRENT_PACKET_FILTER) {
                status = STATUS_NOT_SUPPORTED;
            } else {
                // Unknown set OIDs are acknowledged; harmless for a gadget.
            }
            var r = Resp{ .buf = resp_buf };
            _ = r.putU32(MSG_SET_CMPLT);
            _ = r.putU32(16);
            _ = r.putU32(req_id);
            _ = r.putU32(status);
            return r.buf[0..r.len];
        },
        MSG_RESET => {
            packet_filter = 0;
            var r = Resp{ .buf = resp_buf };
            _ = r.putU32(MSG_RESET_CMPLT);
            _ = r.putU32(16);
            _ = r.putU32(STATUS_SUCCESS);
            _ = r.putU32(0); // addressing reset = false
            return r.buf[0..r.len];
        },
        MSG_KEEPALIVE => {
            var r = Resp{ .buf = resp_buf };
            _ = r.putU32(MSG_KEEPALIVE_CMPLT);
            _ = r.putU32(16);
            _ = r.putU32(req_id);
            _ = r.putU32(STATUS_SUCCESS);
            return r.buf[0..r.len];
        },
        MSG_HALT => {
            resetState();
            return null;
        },
        MSG_PACKET => {
            // Not a control message.
            return null;
        },
        else => return null,
    }
}

/// Wrap an Ethernet frame in a REMOTE_NDIS_PACKET_MSG for bulk IN.
pub fn wrapFrame(frame: []const u8, out: []u8) ?usize {
    const total = 44 + frame.len;
    if (total > out.len) return null;
    @memset(out[0..44], 0);
    wr32le(out, 0, MSG_PACKET);
    wr32le(out, 4, @intCast(total));
    wr32le(out, 8, 36); // data offset from start of message
    wr32le(out, 12, @intCast(frame.len));
    @memcpy(out[44 .. 44 + frame.len], frame);
    return total;
}

/// Extract the Ethernet frame from a REMOTE_NDIS_PACKET_MSG received on
/// bulk OUT.  Returns null for malformed packets.
pub fn unwrapFrame(pkt: []const u8) ?[]const u8 {
    if (pkt.len < 44) return null;
    if (rd32le(pkt, 0) != MSG_PACKET) return null;
    const msg_len = rd32le(pkt, 4);
    const data_off = rd32le(pkt, 8);
    const data_len = rd32le(pkt, 12);
    if (msg_len > pkt.len or msg_len < 44) return null;
    if (data_off < 36) return null;
    const start: usize = 8 + @as(usize, data_off);
    if (start > msg_len or data_len > msg_len - start) return null;
    return pkt[start .. start + data_len];
}

test "rndis init and query" {
    init(.{ 0x02, 0, 0, 0, 0, 1 });
    var resp: [max_control_response]u8 = undefined;

    var init_msg: [24]u8 = @splat(0);
    wr32le(&init_msg, 0, MSG_INITIALIZE);
    wr32le(&init_msg, 4, 24);
    wr32le(&init_msg, 8, 0x11223344);
    wr32le(&init_msg, 16, 16384);
    const r = handleControl(&init_msg, &resp).?;
    try std.testing.expectEqual(@as(usize, 52), r.len);
    try std.testing.expectEqual(MSG_INITIALIZE_CMPLT, rd32le(r, 0));
    try std.testing.expectEqual(@as(u32, 0x11223344), rd32le(r, 8));

    var q: [28]u8 = @splat(0);
    wr32le(&q, 0, MSG_QUERY);
    wr32le(&q, 4, 28);
    wr32le(&q, 8, 7);
    wr32le(&q, 12, OID_802_3_PERMANENT_ADDRESS);
    const qr = handleControl(&q, &resp).?;
    try std.testing.expectEqual(STATUS_SUCCESS, rd32le(qr, 12));
    try std.testing.expectEqual(@as(u32, 6), rd32le(qr, 16));
    try std.testing.expectEqual(@as(u32, 16), rd32le(qr, 20));
    try std.testing.expectEqualSlices(u8, &mac, qr[24..30]);

    var set: [32]u8 = @splat(0);
    wr32le(&set, 0, MSG_SET);
    wr32le(&set, 4, 32);
    wr32le(&set, 8, 9);
    wr32le(&set, 12, OID_GEN_CURRENT_PACKET_FILTER);
    wr32le(&set, 16, 4);
    wr32le(&set, 20, 20); // 8 + 20 = 28
    wr32le(&set, 28, 0x0f);
    const sr = handleControl(&set, &resp).?;
    try std.testing.expectEqual(MSG_SET_CMPLT, rd32le(sr, 0));
    try std.testing.expectEqual(@as(u32, 0x0f), packet_filter);
}

test "rndis frame wrap/unwrap" {
    var frame: [60]u8 = undefined;
    for (&frame, 0..) |*b, i| b.* = @truncate(i);
    var pkt: [256]u8 = undefined;
    const n = wrapFrame(&frame, &pkt).?;
    try std.testing.expectEqual(@as(usize, 44 + 60), n);
    const got = unwrapFrame(pkt[0..n]).?;
    try std.testing.expectEqualSlices(u8, &frame, got);
}
