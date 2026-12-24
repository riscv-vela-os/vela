//! Block device dispatch.  QEMU uses virtio-mmio; the Duo 256 has no virtio
//! and boots from a ramdisk image embedded in the kernel.

const platform = @import("../platform.zig");
const virtio_disk = @import("virtio_disk.zig");
const ramdisk = @import("ramdisk.zig");

pub const init = if (platform.use_virtio_disk) virtio_disk.init else ramdisk.init;
pub const intr = if (platform.use_virtio_disk) virtio_disk.intr else ramdisk.intr;
pub const diskReadWrite = if (platform.use_virtio_disk) virtio_disk.diskReadWrite else ramdisk.diskReadWrite;
