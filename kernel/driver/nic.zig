//! Network interface dispatch.  QEMU virtio-net on qemu/qemu-sbi, DWC2 NCM/RNDIS
//! gadget on the Duo 256.

const platform = @import("../platform.zig");
const virtio_net = @import("virtio_net.zig");
const dwc2_rndis = @import("dwc2_rndis.zig");

pub fn init() void {
    if (platform.use_virtio_net) {
        virtio_net.init();
    } else {
        dwc2_rndis.init();
    }
}

pub fn poll(cb: *const fn (frame: []const u8) void) void {
    if (platform.use_virtio_net) {
        virtio_net.poll(cb);
    } else {
        dwc2_rndis.poll(cb);
    }
}

pub fn tx(frame: []const u8) bool {
    if (platform.use_virtio_net) {
        return virtio_net.tx(frame);
    } else {
        return dwc2_rndis.tx(frame);
    }
}

pub fn getMac() ?[6]u8 {
    if (platform.use_virtio_net) {
        return virtio_net.getMac();
    } else {
        return dwc2_rndis.getMac();
    }
}
