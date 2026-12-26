const std = @import("std");
const SleepLock = @import("../lock/SleepLock.zig");
const param = @import("../param.zig");
const assert = @import("../diag.zig").assert;
pub const layout = @import("layout.zig");
pub const Buffer = @import("Buffer.zig");
pub const DiskInode = @import("dinode.zig").DiskInode;
pub const File = @import("File.zig");
pub const Inode = @import("Inode.zig");
pub const InodeType = @import("dinode.zig").InodeType;
pub const journal = @import("journal.zig");
pub const OpenMode = @import("fcntl.zig").OpenMode;
pub const path = @import("path.zig");
pub const Pipe = @import("Pipe.zig");
pub const Stat = @import("stat.zig").Stat;
pub const SuperBlock = @import("SuperBlock.zig").SuperBlock;

pub const root_ino = layout.root_ino; // root i-number
pub const block_size = layout.block_size;

pub const magic = layout.magic;

pub const n_direct = layout.n_direct;
pub const n_indirect = layout.n_indirect;
pub const max_file = layout.max_file; // direct + single + double indirect

pub const inodes_per_block = layout.inodes_per_block;

pub const bitmap_bits_per_block = layout.bitmap_bits_per_block;

// Directory is a file containing a sequence of dirent structures.
pub const dir_size = layout.dir_size;

pub const DirEntry = extern struct {
    inum: u16,
    name: [dir_size]u8,
};

pub var super_block: SuperBlock = undefined;

// File system implementation.  Five layers:
//   + Blocks: allocator for raw disk blocks.
//   + Log: crash recovery for multi-step updates.
//   + Files: inode allocator, reading, writing, metadata.
//   + Directories: inode with special contents (list of other inodes!)
//   + Names: paths like /usr/rtm/xv6/fs.c for convenient naming.
//
// This file contains the low-level file system manipulation
// routines.  The (higher-level) system call implementations
// are in sysfile.c.

//Init fs
pub fn init(dev: u32) void {
    super_block.init();
    super_block.read(dev);
    assert(super_block.magic == magic);
    journal.init(dev, &super_block);
}

// Blocks ----------------------------------------------------------------------

/// Zero a block
pub const block = struct {
    fn zero(dev: u32, blockno: u32) void {
        const buffer = Buffer.readFrom(dev, blockno);
        defer buffer.release();

        @memset(&buffer.data, 0);
        journal.write(buffer);
    }

    /// Allocate a zeroed disk block, return null if out of disk space.
    /// Also mark the relevant bit in bitmap to 1.
    pub fn alloc(dev: u32) ?u32 {
        var buffer: *Buffer = undefined;
        var blockno: u32 = 0;
        while (blockno < super_block.size) : ({
            blockno += bitmap_bits_per_block;
        }) {
            buffer = Buffer.readFrom(
                dev,
                super_block.getBitmapBlockNo(blockno),
            );

            var bitmap_offset: u32 = 0;
            while (bitmap_offset < bitmap_bits_per_block and
                blockno + bitmap_offset < super_block.size) : ({
                bitmap_offset += 1;
            }) {
                const mask: u8 = @as(u8, 1) << @intCast(bitmap_offset % 8);
                const block_in_use = &buffer.data[bitmap_offset / 8];
                if (block_in_use.* & mask == 0) { // Is block free?
                    block_in_use.* |= mask; // Mark block in use.
                    journal.write(buffer);
                    buffer.release();
                    zero(dev, blockno + bitmap_offset);
                    return blockno + bitmap_offset;
                }
            }

            buffer.release();
        }
        return null;
    }

    /// Free a disk block.
    /// Also mark the relevant bit in bitmap to 0.
    pub fn free(dev: u32, blockno: u32) void {
        const buffer = Buffer.readFrom(
            dev,
            super_block.getBitmapBlockNo(blockno),
        );
        defer buffer.release();

        const bitmap_offset = blockno % bitmap_bits_per_block;
        const mask: u8 = @as(u8, 1) << @intCast(bitmap_offset % 8);
        const block_in_use = &buffer.data[bitmap_offset / 8];
        assert(block_in_use.* & mask != 0); // Block should not be freed
        block_in_use.* &= ~mask; // Mark block free.
        journal.write(buffer);
    }
};

/// File-system usage information for the fsinfo() syscall.
pub const FsInfo = extern struct {
    total_blocks: u64,
    free_blocks: u64,
    block_size: u64,
    total_inodes: u32,
    free_inodes: u32,
    /// Bit 0: root is a persistent SD filesystem (0 = embedded RAM disk).
    flags: u32,
};

/// Count free data blocks (from the on-disk bitmap) and free inodes (zeroed
/// inode slots).  This walks the bitmap through the block cache; it is a
/// read-only inspection used by `df`, so no journal transaction is needed.
pub fn info() FsInfo {
    const sb = &super_block;
    var free_blocks: u64 = 0;

    var base: u32 = 0;
    while (base < sb.size) : (base += bitmap_bits_per_block) {
        const buffer = Buffer.readFrom(param.root_dev, sb.getBitmapBlockNo(base));
        defer buffer.release();

        var i: u32 = 0;
        while (i < bitmap_bits_per_block and base + i < sb.size) : (i += 1) {
            const mask: u8 = @as(u8, 1) << @intCast(i % 8);
            if (buffer.data[i / 8] & mask == 0) free_blocks += 1;
        }
    }

    var free_inodes: u32 = 0;
    var cur_block: u32 = 0xffffffff;
    var buf: ?*Buffer = null;
    defer if (buf) |b| b.release();

    var inum: u32 = 1;
    while (inum < sb.n_inodes) : (inum += 1) {
        const blockno = sb.getInodeBlockNo(inum);
        if (blockno != cur_block) {
            if (buf) |b| b.release();
            buf = Buffer.readFrom(param.root_dev, blockno);
            cur_block = blockno;
        }
        const off = (inum % inodes_per_block) * @sizeOf(DiskInode);
        const bytes: [*]const u8 = buf.?.data[off..].ptr;
        const typ = std.mem.readInt(u16, bytes[0..2], .little);
        if (typ == 0) free_inodes += 1;
    }

    return .{
        .total_blocks = sb.size,
        .free_blocks = free_blocks,
        .block_size = block_size,
        .total_inodes = sb.n_inodes,
        .free_inodes = free_inodes,
        .flags = 0,
    };
}
