//! In-memory block device used on the Duo 256.
//!
//! The complete xv6 file system image (built by mkfs, including sshd and the
//! shell) is embedded into the kernel image as `ramdisk`.  At boot it is copied
//! into this writable buffer; reads and writes then behave like a normal fast
//! block device.  The file system is therefore writable but volatile.

const std = @import("std");
const fs = @import("../fs/fs.zig");

const log = std.log.scoped(.ramdisk);

const image align(4096) = @embedFile("ramdisk").*;

/// Writable copy of the embedded image.  Kept in .bss: `image` lives in
/// .rodata (about 4 MiB) and this buffer takes another 4 MiB of RAM at boot.
var data: [image.len]u8 align(4096) = undefined;
var ready: bool = false;

// Bounds required by Zig's safety checks; mkfs makes sure the image is a whole
// number of blocks.
comptime {
    if (image.len % fs.block_size != 0) {
        @compileError("ramdisk image is not a multiple of fs.block_size");
    }
}

pub fn init() void {
    @memcpy(&data, &image);
    ready = true;
    log.info("RAM disk initialized ({d} KiB, {d} blocks)", .{
        image.len / 1024,
        image.len / fs.block_size,
    });
}

pub fn intr() void {}

pub fn diskReadWrite(buffer: *fs.Buffer, is_write: bool) void {
    if (!ready) @panic("ramdisk used before init");

    const off: usize = @as(usize, @intCast(buffer.blockno)) * fs.block_size;
    if (off + fs.block_size > data.len) {
        @panic("ramdisk access beyond image");
    }

    if (is_write) {
        @memcpy(data[off..][0..fs.block_size], &buffer.data);
    } else {
        @memcpy(&buffer.data, data[off..][0..fs.block_size]);
    }
}
