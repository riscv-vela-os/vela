//! Pure on-disk parsing helpers for the optional persistent SD root.
//!
//! Kept free of kernel imports so the validation rules can be unit-tested on
//! the host (`zig test kernel/fs/sdprobe.zig`).  The SDHCI driver only
//! trusts a partition after both the MBR signature and every superblock layout
//! invariant checked here pass; anything else must fall back to the safe
//! embedded RAM disk instead of mounting a malformed filesystem.

const std = @import("std");
const layout = @import("layout.zig");

pub const sector_size = 512;
pub const fs_block_size = layout.block_size;
pub const fs_magic: u32 = layout.magic;
pub const bitmap_bits_per_block = layout.bitmap_bits_per_block;

pub const Partition = struct {
    index: u8, // 1-based MBR slot
    ptype: u8,
    start_lba: u32,
    sectors: u32,
};

pub const SuperblockInfo = struct {
    part_index: u8,
    part_start: u32,
    part_sectors: u32,
    fs_blocks: u32,
    n_blocks: u32,
    n_inodes: u32,
    inode_start: u32,
};

pub const ProbeError = error{
    BadMbrSignature,
    MissingPartition,
    InvalidPartition,
    BadMagic,
    TooSmall,
    TooLarge,
    BadLayout,
    UnsupportedGeometry,
    BadJournal,
    BadRootInode,
};

pub const inode_size = layout.disk_inode_size;

fn readU32le(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .little);
}

/// Parse the four primary MBR entries.  `mbr` must be one 512-byte sector.
/// Returns error.BadMbrSignature when the 0x55AA boot signature is absent.
pub fn parseMbr(mbr: *const [sector_size]u8) ProbeError![4]Partition {
    if (mbr[510] != 0x55 or mbr[511] != 0xaa) return error.BadMbrSignature;

    var parts: [4]Partition = undefined;
    for (&parts, 0..) |*part, i| {
        const off = 446 + i * 16;
        part.* = .{
            .index = @intCast(i + 1),
            .ptype = mbr[off + 4],
            .start_lba = readU32le(mbr[off + 8 ..][0..4]),
            .sectors = readU32le(mbr[off + 12 ..][0..4]),
        };
    }
    return parts;
}

/// Validate a Vela/xv6 filesystem superblock stored at byte offset 1024 of a
/// partition.  `expected_log_size` and `inodes_per_block` come from the
/// running kernel so a filesystem built with an incompatible on-disk layout is
/// rejected rather than mounted and later corrupting memory or disk.
pub fn validateSuperblock(
    sb_bytes: *const [32]u8,
    max_fs_blocks: u32,
    expected_log_size: u32,
    inodes_per_block: u32,
) ProbeError!SuperblockInfo {
    const magic = readU32le(sb_bytes[0..4]);
    const size = readU32le(sb_bytes[4..8]);
    const n_blocks = readU32le(sb_bytes[8..12]);
    const n_inodes = readU32le(sb_bytes[12..16]);
    const n_log = readU32le(sb_bytes[16..20]);
    const log_start = readU32le(sb_bytes[20..24]);
    const inode_start = readU32le(sb_bytes[24..28]);
    const bitmap_start = readU32le(sb_bytes[28..32]);

    if (magic != fs_magic) return error.BadMagic;
    if (size < 64) return error.TooSmall;
    if (size > max_fs_blocks) return error.TooLarge;
    if (expected_log_size < 2 or expected_log_size > 255) return error.UnsupportedGeometry;
    if (inodes_per_block == 0 or inodes_per_block > 64) return error.UnsupportedGeometry;
    if (n_log != expected_log_size) return error.BadLayout;
    if (n_inodes < 2 or n_inodes > 60_000) return error.UnsupportedGeometry;
    if (log_start != 2) return error.BadLayout;

    const inode_blocks = n_inodes / inodes_per_block + 1;
    if (inode_start != log_start + n_log) return error.BadLayout;
    if (bitmap_start != @as(u64, inode_start) + inode_blocks) return error.BadLayout;

    const bitmap_blocks = @as(u64, size) / bitmap_bits_per_block + 1;
    // A single unlink/truncate may free blocks spread across every bitmap
    // block of the filesystem; one journal transaction must be able to hold
    // all those bitmap updates plus inode/directory blocks.
    if (bitmap_blocks + 8 > expected_log_size) return error.UnsupportedGeometry;
    const nmeta = @as(u64, 2) + n_log + inode_blocks + bitmap_blocks;
    if (@as(u64, size) <= nmeta + 8) return error.BadLayout;
    if (n_blocks != size - nmeta) return error.BadLayout;

    return .{
        .part_index = 0,
        .part_start = 0,
        .part_sectors = 0,
        .fs_blocks = size,
        .n_blocks = n_blocks,
        .n_inodes = n_inodes,
        .inode_start = inode_start,
    };
}

/// Validate the journal header in the first sector of FS block 2 (the header
/// block).  The header layout is `u32 n; u32 block[n]`; all 127 possible
/// entries for a 128-block journal fit in one 512-byte sector.  Rejecting a
/// corrupt header here prevents journal recovery from writing to arbitrary
/// blocks of the partition (and lets boot fall back to the RAM disk).
pub fn validateJournalHeader(
    header_sector: *const [sector_size]u8,
    fs_blocks: u32,
    expected_log_size: u32,
) ProbeError!void {
    // 4-byte count + 127 * 4-byte block entries fill one 512-byte sector.
    if (expected_log_size < 2 or expected_log_size > 128) {
        return error.UnsupportedGeometry;
    }
    const n = readU32le(header_sector[0..4]);
    if (n > expected_log_size - 1) return error.BadJournal;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const off: usize = 4 + @as(usize, i) * 4;
        const blockno = readU32le(header_sector[off..][0..4]);
        if (blockno == 0 or blockno >= fs_blocks) return error.BadJournal;
    }
}

/// Validate the root inode fields that the mount path depends on.  `bytes`
/// points at the 68-byte root inode (inode number 1) inside the first inode
/// block: type directory, nlink >= 1, plausible size and a direct data block
/// inside the filesystem.
pub fn validateRootInode(bytes: *const [inode_size]u8, fs_blocks: u32) ProbeError!void {
    const kind = std.mem.readInt(u16, bytes[0..2], .little);
    const nlink = std.mem.readInt(u16, bytes[6..8], .little);
    const size = readU32le(bytes[8..12]);
    const first_block = readU32le(bytes[12..16]);
    if (kind != 1) return error.BadRootInode; // T_DIR
    if (nlink == 0) return error.BadRootInode;
    if (size == 0) return error.BadRootInode;
    if (@as(u64, size) > @as(u64, fs_blocks) * fs_block_size) return error.BadRootInode;
    if (first_block == 0 or first_block >= fs_blocks) return error.BadRootInode;
}

/// Probe partition 2 (the official Linux rootfs slot) for a Vela FS.
/// Only partition 2 is considered: partition 1 is the boot FAT and we never
/// want to accidentally mount an unrelated partition containing FS magic.
/// The superblock is read from partition byte offset 1024..2047 (FS block 1),
/// which fits in two 512-byte sectors.
pub fn probePartition2(
    mbr: *const [sector_size]u8,
    sb_low: *const [sector_size]u8,
    sb_high: *const [sector_size]u8,
    expected_log_size: u32,
    inodes_per_block: u32,
) ProbeError!SuperblockInfo {
    const parts = try parseMbr(mbr);
    const part = parts[1];
    if (part.ptype == 0 or part.start_lba == 0 or part.sectors == 0) return error.MissingPartition;
    if (part.sectors <= 2) return error.InvalidPartition;

    var sb: [32]u8 = undefined;
    @memcpy(sb[0..16], sb_low[0..16]);
    @memcpy(sb[16..32], sb_high[0..16]);

    const max_blocks: u32 = @intCast(@min(@as(u64, part.sectors) / 2, std.math.maxInt(u32)));
    var info = try validateSuperblock(&sb, max_blocks, expected_log_size, inodes_per_block);
    info.part_index = 2;
    info.part_start = part.start_lba;
    info.part_sectors = part.sectors;
    return info;
}

fn putU32le(bytes: []u8, v: u32) void {
    std.mem.writeInt(u32, bytes[0..4], v, .little);
}

fn makeTestSuperblock(buf: *[32]u8, size: u32, n_inodes: u32, n_log: u32, ipb: u32) void {
    @memset(buf, 0);
    const inode_blocks = n_inodes / ipb + 1;
    const bitmap_blocks = size / bitmap_bits_per_block + 1;
    const nmeta = 2 + n_log + inode_blocks + bitmap_blocks;
    putU32le(buf[0..4], fs_magic);
    putU32le(buf[4..8], size);
    putU32le(buf[8..12], size - nmeta);
    putU32le(buf[12..16], n_inodes);
    putU32le(buf[16..20], n_log);
    putU32le(buf[20..24], 2);
    putU32le(buf[24..28], 2 + n_log);
    putU32le(buf[28..32], 2 + n_log + inode_blocks);
}

fn makeTestMbr(start: u32, sectors: u32, ptype: u8) [sector_size]u8 {
    var mbr: [sector_size]u8 = @splat(0);
    const off = 446 + 16;
    mbr[off + 4] = ptype;
    putU32le(mbr[off + 8 ..][0..4], start);
    putU32le(mbr[off + 12 ..][0..4], sectors);
    mbr[510] = 0x55;
    mbr[511] = 0xaa;
    return mbr;
}

test "valid 4 MiB and 768 MiB filesystems probe cleanly" {
    // Default embedded ramdisk: 4096 blocks, 200 inodes, log 128, 15 inodes/block.
    var sb: [32]u8 = undefined;
    makeTestSuperblock(&sb, 4096, 200, 128, 15);
    const a = try validateSuperblock(&sb, 4096, 128, 15);
    try std.testing.expectEqual(@as(u32, 4096), a.fs_blocks);

    // Official p2: 1,572,864 sectors = 786,432 KiB blocks = 768 MiB.
    makeTestSuperblock(&sb, 786_432, 4096, 128, 15);
    const b = try validateSuperblock(&sb, 786_432, 128, 15);
    try std.testing.expectEqual(@as(u32, 786_432), b.fs_blocks);
    try std.testing.expectEqual(@as(u32, 4096), b.n_inodes);

    // Larger than the journal can safely free in one transaction.
    makeTestSuperblock(&sb, 1_000_000, 4096, 128, 15);
    try std.testing.expectError(error.UnsupportedGeometry, validateSuperblock(&sb, 1_000_000, 128, 15));
}

test "superblock rejects wrong magic, truncated size, and inconsistent layout" {
    var sb: [32]u8 = undefined;
    makeTestSuperblock(&sb, 4096, 200, 128, 15);
    try std.testing.expectError(error.TooLarge, validateSuperblock(&sb, 4095, 128, 15));

    putU32le(sb[0..4], 0);
    try std.testing.expectError(error.BadMagic, validateSuperblock(&sb, 4096, 128, 15));

    makeTestSuperblock(&sb, 4096, 200, 128, 15);
    try std.testing.expectError(error.BadLayout, validateSuperblock(&sb, 4096, 30, 15));

    makeTestSuperblock(&sb, 4096, 200, 128, 15);
    putU32le(sb[24..28], 3);
    try std.testing.expectError(error.BadLayout, validateSuperblock(&sb, 4096, 128, 15));

    makeTestSuperblock(&sb, 4096, 200, 128, 15);
    putU32le(sb[8..12], 9999);
    try std.testing.expectError(error.BadLayout, validateSuperblock(&sb, 4096, 128, 15));
}

test "partition 2 probe checks MBR and reads superblock across two sectors" {
    const mbr = makeTestMbr(262145, 1_572_864, 0x83);
    var low: [sector_size]u8 = @splat(0);
    var high: [sector_size]u8 = @splat(0);
    var sb: [32]u8 = undefined;
    makeTestSuperblock(&sb, 786_432, 4096, 128, 15);
    @memcpy(low[0..16], sb[0..16]);
    @memcpy(high[0..16], sb[16..32]);

    const info = try probePartition2(&mbr, &low, &high, 128, 15);
    try std.testing.expectEqual(@as(u32, 262145), info.part_start);
    try std.testing.expectEqual(@as(u32, 786_432), info.fs_blocks);

    // ext4 superblock does not carry our magic -> must fall back.
    putU32le(low[0..4], 0x0010_0000);
    try std.testing.expectError(error.BadMagic, probePartition2(&mbr, &low, &high, 128, 15));

    // Missing / invalid p2.
    const empty_mbr = makeTestMbr(0, 0, 0);
    try std.testing.expectError(error.MissingPartition, probePartition2(&empty_mbr, &low, &high, 128, 15));

    // Bad MBR signature.
    var bad_mbr = mbr;
    bad_mbr[510] = 0;
    try std.testing.expectError(error.BadMbrSignature, probePartition2(&bad_mbr, &low, &high, 128, 15));
}

test "journal header bounds and root inode checks" {
    var hdr: [sector_size]u8 = @splat(0);
    try validateJournalHeader(&hdr, 786_432, 128); // n == 0 clean

    putU32le(hdr[0..4], 2);
    putU32le(hdr[4..8], 500);
    putU32le(hdr[8..12], 786_431);
    try validateJournalHeader(&hdr, 786_432, 128);

    // n above journal capacity.
    putU32le(hdr[0..4], 128);
    try std.testing.expectError(error.BadJournal, validateJournalHeader(&hdr, 786_432, 128));

    // Block index outside filesystem / block zero.
    putU32le(hdr[0..4], 2);
    putU32le(hdr[8..12], 786_432);
    try std.testing.expectError(error.BadJournal, validateJournalHeader(&hdr, 786_432, 128));
    putU32le(hdr[8..12], 0);
    try std.testing.expectError(error.BadJournal, validateJournalHeader(&hdr, 786_432, 128));

    var inode: [inode_size]u8 = @splat(0);
    inode[0] = 1; // T_DIR
    inode[1] = 0;
    inode[6] = 1; // nlink = 1
    putU32le(inode[8..12], 1024);
    putU32le(inode[12..16], 501);
    try validateRootInode(&inode, 786_432);

    inode[0] = 2; // T_FILE
    try std.testing.expectError(error.BadRootInode, validateRootInode(&inode, 786_432));
    inode[0] = 1;
    putU32le(inode[12..16], 786_432);
    try std.testing.expectError(error.BadRootInode, validateRootInode(&inode, 786_432));
    putU32le(inode[12..16], 501);
    putU32le(inode[8..12], 0);
    try std.testing.expectError(error.BadRootInode, validateRootInode(&inode, 786_432));
}
