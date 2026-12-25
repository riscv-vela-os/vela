//! CDC-NCM (Network Control Model) NTB16 framing helpers.
//!
//! Official Milk-V Duo images (V1.1.2+) expose CDC-NCM on the USB-C port
//! (the host binds the driver-free `cdc_ncm` driver).  Each USB bulk transfer
//! carries one NCM Transfer Block (NTB): an NTH16 header, a 16-bit datagram
//! pointer table (NDP16) and zero or more Ethernet frames.  We support
//! NTB16 without CRC (the Linux cdc_ncm default) and one frame per transfer
//! in each direction.
//!
//! Pure logic, unit-testable on the host.

const std = @import("std");

pub const max_frame_len = 1514;
pub const max_ntb = 4096;

pub const notify_network_connection: u8 = 0x00;
pub const notify_speed_change: u8 = 0x2a;

const NTH16_SIGN: u32 = 0x484D434E; // "NCMH"
const NDP16_NOCRC_SIGN: u32 = 0x304D434E; // "NCM0"
const NDP16_CRC_SIGN: u32 = 0x314D434E; // "NCM1"

const nth16_len = 12;
const ndp16_header_len = 8;
const ndp16_entry_len = 4;
const ndp16_len = ndp16_header_len + 2 * ndp16_entry_len; // one frame + terminator
pub const ntb_header_total = nth16_len + ndp16_len; // 28: frame data follows

inline fn rd16le(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}
inline fn wr16le(b: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, b[off..][0..2], v, .little);
}
inline fn wr32le(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}

/// Wrap one Ethernet frame into an NTB16 block (NTH16 + NDP16 + frame).
/// `seq` is the 16-bit NTH sequence number (wraps naturally).
pub fn wrapFrame(frame: []const u8, seq: u16, out: []u8) ?usize {
    if (frame.len < 14 or frame.len > max_frame_len) return null;
    const data_off: usize = ntb_header_total; // 28, 4-byte aligned
    const raw_len = data_off + frame.len;
    const block_len = (raw_len + 3) & ~@as(usize, 3);
    if (block_len > out.len or block_len > max_ntb) return null;

    @memset(out[0..block_len], 0);

    // NTH16 transfer header at offset 0
    wr32le(out, 0, NTH16_SIGN);
    wr16le(out, 4, nth16_len);
    wr16le(out, 6, seq);
    wr16le(out, 8, @intCast(block_len));
    wr16le(out, 10, nth16_len); // wNdpIndex = 12

    // NDP16 at offset 12: one datagram entry + zero terminator
    wr32le(out, 12, NDP16_NOCRC_SIGN);
    wr16le(out, 16, ndp16_len);
    wr16le(out, 18, 0); // wNextNdpIndex
    wr16le(out, 20, data_off);
    wr16le(out, 22, @intCast(frame.len));
    wr16le(out, 24, 0);
    wr16le(out, 26, 0);

    @memcpy(out[data_off .. data_off + frame.len], frame);
    return block_len;
}

pub const Datagram = struct {
    data: []const u8,
};

/// Build a USB_CDC_NOTIFY_SPEED_CHANGE packet (8-byte header + 8-byte data).
/// Linux `cdc_ncm` expects this before the connection notification.
pub fn buildSpeedChange(out: *[16]u8, down_bps: u32, up_bps: u32) usize {
    const b: []u8 = out;
    @memset(b, 0);
    b[0] = 0xA1; // bmRequestType: class, interface, device-to-host
    b[1] = notify_speed_change;
    // wValue = 0, wIndex = control interface 0
    wr16le(b, 6, 8); // wLength = 8 bytes of speed data
    wr32le(b, 8, down_bps);
    wr32le(b, 12, up_bps);
    return 16;
}

/// Build a USB_CDC_NOTIFY_NETWORK_CONNECTION packet (8-byte header).
/// Linux `cdc_ncm` (FLAG_LINK_INTR) turns the host carrier on when it receives
/// this notification with wValue = 1; without it usb0 stays NO-CARRIER.
pub fn buildNetworkConnection(out: *[8]u8, connected: bool) usize {
    const b: []u8 = out;
    @memset(b, 0);
    b[0] = 0xA1;
    b[1] = notify_network_connection;
    wr16le(b, 2, if (connected) 1 else 0); // wValue
    // wIndex = 0, wLength = 0
    return 8;
}

/// Parse an NTB16 block (host -> device) and collect up to out.len Ethernet
/// datagrams.  Returns the number of datagrams found.  Malformed blocks or
/// entries are ignored safely.
pub fn parse(pkt: []const u8, out: []Datagram) usize {
    if (pkt.len < nth16_len + ndp16_header_len + ndp16_entry_len) return 0;
    if (std.mem.readInt(u32, pkt[0..4], .little) != NTH16_SIGN) return 0;
    const header_len: usize = rd16le(pkt, 4);
    if (header_len < nth16_len or header_len > pkt.len) return 0;
    var block_len: usize = rd16le(pkt, 8);
    if (block_len == 0) block_len = pkt.len;
    if (block_len < header_len + ndp16_header_len + ndp16_entry_len or block_len > pkt.len) return 0;

    var count: usize = 0;
    var ndp_index: usize = rd16le(pkt, 10);
    var chain: usize = 0;
    while (ndp_index != 0 and chain < 8) : (chain += 1) {
        if (ndp_index < header_len or ndp_index + ndp16_header_len > block_len) break;
        if (ndp_index % 4 != 0) break;

        const sig = std.mem.readInt(u32, pkt[ndp_index..][0..4], .little);
        if (sig != NDP16_NOCRC_SIGN) break; // CRC mode is not negotiated
        const ndp_len: usize = rd16le(pkt, ndp_index + 4);
        const next_ndp: usize = rd16le(pkt, ndp_index + 6);
        if (ndp_len < ndp16_header_len + ndp16_entry_len or ndp_len % 4 != 0) break;
        if (ndp_index + ndp_len > block_len) break;

        var off: usize = ndp_index + ndp16_header_len;
        const end = ndp_index + ndp_len;
        while (off + ndp16_entry_len <= end and count < out.len) : (off += ndp16_entry_len) {
            const index: usize = rd16le(pkt, off);
            const len: usize = rd16le(pkt, off + 2);
            if (index == 0 and len == 0) break; // terminator
            if (index < header_len or len == 0 or len > max_frame_len) continue;
            if (index > block_len or len > block_len - index) continue;
            out[count] = .{ .data = pkt[index .. index + len] };
            count += 1;
        }
        ndp_index = next_ndp;
    }
    return count;
}

test "ncm wrap and parse" {
    var frame: [64]u8 = undefined;
    for (&frame, 0..) |*b, i| b.* = @truncate(i * 3 + 1);
    var ntb: [256]u8 = undefined;
    const n = wrapFrame(&frame, 7, &ntb).?;
    // 28 + 64 = 92, already 4-byte aligned.
    try std.testing.expectEqual(@as(usize, 92), n);
    try std.testing.expectEqual(@as(u16, 0x434E), rd16le(&ntb, 0));
    try std.testing.expectEqual(@as(u16, 7), rd16le(&ntb, 6));
    try std.testing.expectEqual(@as(u16, 12), rd16le(&ntb, 10));
    try std.testing.expectEqual(@as(u16, 16), rd16le(&ntb, 16));

    var dg: [4]Datagram = undefined;
    const cnt = parse(ntb[0..n], &dg);
    try std.testing.expectEqual(@as(usize, 1), cnt);
    try std.testing.expectEqualSlices(u8, &frame, dg[0].data);

    // Odd frame length must be padded to a 4-byte block length.
    var frame2: [61]u8 = undefined;
    for (&frame2, 0..) |*b, i| b.* = @truncate(i + 5);
    const n2 = wrapFrame(&frame2, 8, &ntb).?;
    try std.testing.expectEqual(@as(usize, 92), n2);
    try std.testing.expectEqual(@as(u16, 92), rd16le(&ntb, 8));
    const cnt2 = parse(ntb[0..n2], &dg);
    try std.testing.expectEqual(@as(usize, 1), cnt2);
    try std.testing.expectEqualSlices(u8, &frame2, dg[0].data);
}

test "ncm parse multi-datagram and NDP at end (Linux host style)" {
    // Build an NTB16 with two datagrams followed by the NDP16 at the end,
    // like Linux cdc_ncm does for host-to-device transfers.
    var ntb: [256]u8 = @splat(0);
    var f1: [60]u8 = undefined;
    var f2: [70]u8 = undefined;
    for (&f1, 0..) |*b, i| b.* = @truncate(i);
    for (&f2, 0..) |*b, i| b.* = @truncate(255 - i);
    const d1_off: usize = 12;
    const d2_off: usize = 12 + 60; // 72, 4-byte aligned
    @memcpy(ntb[d1_off .. d1_off + 60], &f1);
    @memcpy(ntb[d2_off .. d2_off + 70], &f2);
    const ndp_off: usize = (d2_off + 70 + 3) & ~@as(usize, 3); // 144
    const block_len: usize = ndp_off + 8 + 3 * 4; // header + 2 entries + terminator
    std.mem.writeInt(u32, ntb[0..4], NTH16_SIGN, .little);
    wr16le(&ntb, 4, 12);
    wr16le(&ntb, 8, @intCast(block_len));
    wr16le(&ntb, 10, @intCast(ndp_off));
    std.mem.writeInt(u32, ntb[ndp_off..][0..4], NDP16_NOCRC_SIGN, .little);
    wr16le(&ntb, ndp_off + 4, 8 + 3 * 4);
    wr16le(&ntb, ndp_off + 6, 0);
    wr16le(&ntb, ndp_off + 8, d1_off);
    wr16le(&ntb, ndp_off + 10, 60);
    wr16le(&ntb, ndp_off + 12, d2_off);
    wr16le(&ntb, ndp_off + 14, 70);
    wr16le(&ntb, ndp_off + 16, 0);
    wr16le(&ntb, ndp_off + 18, 0);

    var dg: [4]Datagram = undefined;
    const cnt = parse(ntb[0..block_len], &dg);
    try std.testing.expectEqual(@as(usize, 2), cnt);
    try std.testing.expectEqualSlices(u8, &f1, dg[0].data);
    try std.testing.expectEqualSlices(u8, &f2, dg[1].data);
}

test "ncm notification packets" {
    var speed: [16]u8 = undefined;
    const n = buildSpeedChange(&speed, 480_000_000, 480_000_000);
    try std.testing.expectEqual(@as(usize, 16), n);
    try std.testing.expectEqual(@as(u8, 0xA1), speed[0]);
    try std.testing.expectEqual(@as(u8, notify_speed_change), speed[1]);
    try std.testing.expectEqual(@as(u16, 0), rd16le(&speed, 2));
    try std.testing.expectEqual(@as(u16, 0), rd16le(&speed, 4));
    try std.testing.expectEqual(@as(u16, 8), rd16le(&speed, 6));
    try std.testing.expectEqual(@as(u32, 480_000_000), std.mem.readInt(u32, speed[8..12], .little));
    try std.testing.expectEqual(@as(u32, 480_000_000), std.mem.readInt(u32, speed[12..16], .little));

    var conn: [8]u8 = undefined;
    const m = buildNetworkConnection(&conn, true);
    try std.testing.expectEqual(@as(usize, 8), m);
    try std.testing.expectEqual(@as(u8, 0xA1), conn[0]);
    try std.testing.expectEqual(@as(u8, notify_network_connection), conn[1]);
    try std.testing.expectEqual(@as(u16, 1), rd16le(&conn, 2));
    try std.testing.expectEqual(@as(u16, 0), rd16le(&conn, 4));
    try std.testing.expectEqual(@as(u16, 0), rd16le(&conn, 6));
}
