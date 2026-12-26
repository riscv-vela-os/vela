const fs = @import("fs.zig");
const layout = @import("layout.zig");

pub const InodeType = enum(u16) {
    free = 0,
    directory = 1,
    file = 2,
    device = 3,
};

/// On-disk Inode structure.
/// addrs[0..n_direct) are direct blocks, addrs[n_direct] is single-indirect,
/// and addrs[n_direct + 1] is double-indirect.
pub const DiskInode = extern struct {
    type: InodeType,
    major: u16,
    minor: u16,
    nlink: u16,
    size: u32,
    addrs: [layout.n_direct + 2]u32,
};

comptime {
    if (@sizeOf(DiskInode) != layout.disk_inode_size) {
        @compileError("DiskInode size does not match layout.disk_inode_size");
    }
}
