//! Block device dispatch.
//!
//! QEMU uses virtio-mmio (`virtio_disk`).  Duo boards have no virtio block
//! device: they boot from an embedded RAM disk by default, and optionally
//! mount a persistent Vela filesystem from microSD partition 2 when one is
//! present (SDHCI PIO driver).  If SD probe or validation fails for any
//! reason, boot transparently falls back to the embedded RAM disk.

const platform = @import("../platform.zig");
const sdhci = @import("sdhci.zig");
const virtio_disk = @import("virtio_disk.zig");
const ramdisk = @import("ramdisk.zig");

var use_sd = false;
var sd_root: sdhci.RootDisk = .{ .base_lba = 0, .sectors = 0, .fs_blocks = 0 };

/// True when the root filesystem was probed on microSD and is persistent.
pub fn isPersistent() bool {
    return use_sd;
}

pub fn init() void {
    if (platform.use_virtio_disk) {
        virtio_disk.init();
        return;
    }
    if (platform.is_duo) {
        if (sdhci.probeRoot()) |root| {
            sd_root = root;
            use_sd = true;
            return;
        }
        ramdisk.init();
        return;
    }
    ramdisk.init();
}

pub fn intr() void {
    if (platform.use_virtio_disk) virtio_disk.intr();
}

pub fn diskReadWrite(buffer: anytype, is_write: bool) void {
    if (platform.use_virtio_disk) {
        virtio_disk.diskReadWrite(buffer, is_write);
        return;
    }
    if (platform.is_duo and use_sd) {
        if (buffer.blockno >= sd_root.fs_blocks) @panic("SDHCI block out of range");
        const lba = sd_root.base_lba + buffer.blockno * 2;
        if (is_write) {
            if (!sdhci.writeSector(lba, buffer.data[0..512])) @panic("SDHCI write failed");
            if (!sdhci.writeSector(lba + 1, buffer.data[512..1024])) @panic("SDHCI write failed");
        } else {
            if (!sdhci.readSector(lba, buffer.data[0..512])) @panic("SDHCI read failed");
            if (!sdhci.readSector(lba + 1, buffer.data[512..1024])) @panic("SDHCI read failed");
        }
        return;
    }
    ramdisk.diskReadWrite(buffer, is_write);
}
