//! On-disk filesystem geometry shared by kernel code, tools, and tests.
//!
//! Keep this file dependency-free: `sdprobe.zig` imports it for host-side
//! validation tests.  The C side mirrors these sizes in include/fs.h and
//! mkfs/mkfs.c; both are built from the same tree.

pub const block_size: u32 = 1024;
pub const magic: u32 = 0x10203040;
pub const root_ino: u32 = 1;

pub const n_direct: u32 = 12;
pub const n_indirect: u32 = block_size / @sizeOf(u32);

/// Direct + single-indirect + double-indirect data blocks per file.
/// 12 + 256 + 256*256 = 65804 blocks (~64 MiB) on a 1 KiB-block filesystem.
pub const max_file: u32 = n_direct + n_indirect + n_indirect * n_indirect;

/// `struct dinode`: 4 x u16 header + u32 size + (12 direct + 2 indirect) u32.
pub const disk_inode_size: u32 = 8 + 4 + (n_direct + 2) * 4;
comptime {
    if (disk_inode_size != 68) @compileError("update include/fs.h and mkfs/mkfs.c");
}

/// 1024 / 68 = 15 inodes per block (4 bytes of tail padding per block).
pub const inodes_per_block: u32 = block_size / disk_inode_size;

/// One bitmap block tracks 8192 blocks (8 MiB of 1 KiB filesystem blocks).
pub const bitmap_bits_per_block: u32 = block_size * 8;

pub const dir_size = 14;
/// `struct dirent`: 2-byte inode number + 14-byte name.
pub const dirent_size: u32 = 2 + dir_size;
comptime {
    if (dirent_size != 16) @compileError("update include/fs.h and mkfs/mkfs.c");
}
