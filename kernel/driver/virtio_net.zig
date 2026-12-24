//! Virtio-net driver for QEMU's virt machine (virtio-mmio, modern/version 2).
//!
//! The driver is deliberately polled from the 10 ms timer tick: this keeps it
//! tiny, avoids any PLIC configuration, and gives exactly the same structure
//! as the polled DWC2 NCM/RNDIS gadget used on the Duo 256.

const std = @import("std");

const assert = @import("../diag.zig").assert;
const kmem = @import("../memory/kmem.zig");
const memlayout = @import("../memlayout.zig");
const utils = @import("../utils.zig");

const log = std.log.scoped(.virtio_net);

const base = memlayout.virtio_net;

const Reg = struct {
    const magic = 0x000;
    const version = 0x004;
    const device_id = 0x008;
    const vendor_id = 0x00c;
    const device_features = 0x010;
    const device_features_sel = 0x014;
    const driver_features = 0x020;
    const driver_features_sel = 0x024;
    const queue_sel = 0x030;
    const queue_num_max = 0x034;
    const queue_num = 0x038;
    const queue_ready = 0x044;
    const queue_notify = 0x050;
    const interrupt_status = 0x060;
    const interrupt_ack = 0x064;
    const status = 0x070;
    const queue_desc_low = 0x080;
    const queue_desc_high = 0x084;
    const queue_avail_low = 0x090;
    const queue_avail_high = 0x094;
    const queue_used_low = 0x0a0;
    const queue_used_high = 0x0a4;
    const config = 0x100;
};

inline fn read32(off: u64) u32 {
    return @as(*volatile u32, @ptrFromInt(base + off)).*;
}
inline fn write32(off: u64, value: u32) void {
    @as(*volatile u32, @ptrFromInt(base + off)).* = value;
}
inline fn read8(off: u64) u8 {
    return @as(*volatile u8, @ptrFromInt(base + off)).*;
}

const Status = struct {
    const acknowledge: u32 = 1 << 0;
    const driver: u32 = 1 << 1;
    const driver_ok: u32 = 1 << 2;
    const features_ok: u32 = 1 << 3;
};

const feat_net_mac: u32 = 1 << 5;
const feat_net_mrg_rxbuf: u32 = 1 << 15;
const feat_version_1_high: u32 = 1 << 0; // bit 32 overall

const queue_size: u16 = 16;
const hdr_len: usize = 12; // struct virtio_net_hdr_mrg_rxbuf
const buf_size: usize = 2048;
const max_frame: usize = 1518;

const VqDesc = extern struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,
};
const vq_flag_write: u16 = 2;

const VqAvail = extern struct {
    flags: u16,
    idx: u16,
    ring: [queue_size]u16,
    used_event: u16,
};

const VqUsedElem = extern struct {
    id: u32,
    len: u32,
};
const VqUsed = extern struct {
    flags: u16,
    idx: u16,
    ring: [queue_size]VqUsedElem,
    avail_event: u16,
};

const Queue = struct {
    desc: *[queue_size]VqDesc,
    avail: *VqAvail,
    used: *VqUsed,
    last_used: u16 = 0,
    free: [queue_size]bool = @splat(false),
};

var rx_bufs: [queue_size][buf_size]u8 align(4096) = undefined;
var tx_bufs: [queue_size][buf_size]u8 align(4096) = undefined;
var rxq: Queue = undefined;
var txq: Queue = undefined;
var mac: [6]u8 = undefined;
var initialized: bool = false;

fn setupQueue(sel: u32, q: *Queue) void {
    write32(Reg.queue_sel, sel);
    const qmax = read32(Reg.queue_num_max);
    assert(qmax >= queue_size);

    const desc_page = kmem.alloc() catch @panic("virtio_net: out of memory");
    const avail_page = kmem.alloc() catch @panic("virtio_net: out of memory");
    const used_page = kmem.alloc() catch @panic("virtio_net: out of memory");
    @memset(desc_page, 0);
    @memset(avail_page, 0);
    @memset(used_page, 0);

    q.* = .{
        .desc = @ptrCast(desc_page),
        .avail = @ptrCast(avail_page),
        .used = @ptrCast(used_page),
        .last_used = 0,
        .free = @splat(false),
    };

    write32(Reg.queue_num, queue_size);
    const desc_addr = @intFromPtr(q.desc);
    const avail_addr = @intFromPtr(q.avail);
    const used_addr = @intFromPtr(q.used);
    write32(Reg.queue_desc_low, @truncate(desc_addr));
    write32(Reg.queue_desc_high, @truncate(desc_addr >> 32));
    write32(Reg.queue_avail_low, @truncate(avail_addr));
    write32(Reg.queue_avail_high, @truncate(avail_addr >> 32));
    write32(Reg.queue_used_low, @truncate(used_addr));
    write32(Reg.queue_used_high, @truncate(used_addr >> 32));
    write32(Reg.queue_ready, 1);
}

pub fn init() void {
    if (read32(Reg.magic) != 0x74726976 or
        read32(Reg.version) != 2 or
        read32(Reg.device_id) != 1)
    {
        log.err("virtio-net device not found (magic={x} version={d} id={d})", .{
            read32(Reg.magic),
            read32(Reg.version),
            read32(Reg.device_id),
        });
        return;
    }

    // reset
    write32(Reg.status, 0);
    var status: u32 = 0;
    status |= Status.acknowledge;
    write32(Reg.status, status);
    status |= Status.driver;
    write32(Reg.status, status);

    // Read feature words (0 = low 32 bits, 1 = high 32 bits).
    write32(Reg.device_features_sel, 0);
    const feat_lo = read32(Reg.device_features);
    write32(Reg.device_features_sel, 1);
    const feat_hi = read32(Reg.device_features);

    // We only need MAC, mergeable RX buffers (makes the 12-byte modern header
    // unconditional) and VIRTIO_F_VERSION_1.
    if (feat_lo & feat_net_mac == 0 or feat_lo & feat_net_mrg_rxbuf == 0 or feat_hi & feat_version_1_high == 0) {
        log.err("virtio-net missing required features (lo={x} hi={x})", .{ feat_lo, feat_hi });
        return;
    }
    const drv_lo = feat_lo & (feat_net_mac | feat_net_mrg_rxbuf);
    const drv_hi = feat_hi & feat_version_1_high;
    write32(Reg.driver_features_sel, 0);
    write32(Reg.driver_features, drv_lo);
    write32(Reg.driver_features_sel, 1);
    write32(Reg.driver_features, drv_hi);

    status |= Status.features_ok;
    write32(Reg.status, status);
    if (read32(Reg.status) & Status.features_ok == 0) {
        log.err("virtio-net feature negotiation failed", .{});
        return;
    }

    setupQueue(0, &rxq);
    setupQueue(1, &txq);

    // Fill the RX queue with all buffers.
    for (0..queue_size) |i| {
        rxq.desc[i] = .{
            .addr = @intFromPtr(&rx_bufs[i]),
            .len = buf_size,
            .flags = vq_flag_write,
            .next = 0,
        };
        rxq.avail.ring[i] = @intCast(i);
    }
    rxq.avail.idx = queue_size;
    utils.fence();
    write32(Reg.queue_notify, 0);

    // TX descriptors are allocated on demand.
    for (0..queue_size) |i| {
        txq.free[i] = true;
        txq.desc[i] = .{ .addr = 0, .len = 0, .flags = 0, .next = 0 };
    }
    txq.avail.idx = 0;

    for (0..6) |i| mac[i] = read8(Reg.config + i);

    status |= Status.driver_ok;
    write32(Reg.status, status);
    initialized = true;

    log.info("VirtIO net initialized, mac {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
    });
}

pub fn isPresent() bool {
    return read32(Reg.magic) == 0x74726976 and read32(Reg.version) == 2 and read32(Reg.device_id) == 1;
}

pub fn getMac() ?[6]u8 {
    if (!initialized) return null;
    return mac;
}

/// Reclaim completed TX descriptors.  Must be called from poll/send paths.
fn reapTx() void {
    while (txq.last_used != @atomicLoad(u16, &txq.used.idx, .acquire)) {
        const id = txq.used.ring[txq.last_used % queue_size].id;
        txq.last_used +%= 1;
        if (id < queue_size) {
            txq.free[id] = true;
            txq.desc[id].addr = 0;
            txq.desc[id].len = 0;
        }
    }
}

/// Poll for received frames.  Calls `cb` for every complete Ethernet frame.
pub fn poll(cb: *const fn (frame: []const u8) void) void {
    if (!initialized) return;

    const used_idx = @atomicLoad(u16, &rxq.used.idx, .acquire);
    while (rxq.last_used != used_idx) {
        const elem = rxq.used.ring[rxq.last_used % queue_size];
        rxq.last_used +%= 1;

        const id: usize = elem.id;
        if (id < queue_size and elem.len >= hdr_len and elem.len <= buf_size) {
            const total = elem.len;
            // With VIRTIO_NET_F_MRG_RXBUF the device returns one buffer per
            // packet as long as the packet fits into a single 2 KiB buffer.
            const num_buffers = std.mem.readInt(u16, rx_bufs[id][10..12], .little);
            if (num_buffers == 1) {
                cb(rx_bufs[id][hdr_len..total]);
            }
        }

        // Return the buffer to the device.
        rxq.desc[id].addr = @intFromPtr(&rx_bufs[id]);
        rxq.desc[id].len = buf_size;
        rxq.desc[id].flags = vq_flag_write;
        rxq.desc[id].next = 0;
        rxq.avail.ring[rxq.avail.idx % queue_size] = @intCast(id);
        rxq.avail.idx +%= 1;
        utils.fence();
        write32(Reg.queue_notify, 0);
    }
}

/// Send one Ethernet frame.  Returns true if it was queued.
pub fn tx(frame: []const u8) bool {
    if (!initialized) return false;
    if (frame.len > max_frame) return false;

    reapTx();

    // Find a free TX descriptor.
    var slot: ?usize = null;
    for (0..queue_size) |i| {
        if (txq.free[i]) {
            slot = i;
            break;
        }
    }
    if (slot == null) {
        // Device queue is full; try reaping once more and drop if still busy.
        reapTx();
        for (0..queue_size) |i| {
            if (txq.free[i]) {
                slot = i;
                break;
            }
        }
        if (slot == null) return false;
    }
    const i = slot.?;
    txq.free[i] = false;

    const buf = &tx_bufs[i];
    @memset(buf[0..hdr_len], 0);
    // num_buffers = 1 for VIRTIO_NET_F_MRG_RXBUF
    std.mem.writeInt(u16, buf[10..12], 1, .little);
    @memcpy(buf[hdr_len .. hdr_len + frame.len], frame);

    txq.desc[i] = .{
        .addr = @intFromPtr(buf),
        .len = @intCast(hdr_len + frame.len),
        .flags = 0,
        .next = 0,
    };
    txq.avail.ring[txq.avail.idx % queue_size] = @intCast(i);
    txq.avail.idx +%= 1;
    utils.fence();
    write32(Reg.queue_notify, 1);

    // Acknowledge any interrupt status bit (we are polled, but this keeps the
    // device model happy).
    const isr = read32(Reg.interrupt_status);
    if (isr != 0) write32(Reg.interrupt_ack, isr);
    return true;
}
