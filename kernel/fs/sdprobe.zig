//! Pure on-disk parsing helpers for the optional persistent SD root.
//!
//! Kept free of kernel imports so the validation rules can be unit-tested on
//! the host (`zig test kernel/fs/sdprobe.zig`).  The SDHCI driver only
//! trusts a partition after both the MBR signature and every superblock,
//! journal, root-inode, root-directory and metadata-bitmap invariant checked
//! here pass; anything else must fall back to the safe embedded RAM disk
//! instead of mounting a malformed or partially written filesystem.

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
    n_log: u32,
    log_start: u32,
    inode_start: u32,
    inode_blocks: u32,
    bitmap_start: u32,
    bitmap_blocks: u32,
    /// First data block (== number of metadata blocks); block addresses in
    /// inodes must never point below this value.
    data_start: u32,
};

pub const RootInodeInfo = struct {
    size: u32,
    first_block: u32,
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
    BadBitmap,
};

pub const inode_size = layout.disk_inode_size;

fn readU16le(bytes: []const u8) u16 {
    return std.mem.readInt(u16, bytes[0..2], .little);
}

fn readU32le(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .little);
}

fn allZero(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b != 0) return false;
    }
    return true;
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
    const log_end: u64 = @as(u64, log_start) + @as(u64, n_log);
    if (log_end > @as(u64, size)) return error.BadLayout;

    const inode_blocks = n_inodes / inodes_per_block + 1;
    if (inode_start != log_start + n_log) return error.BadLayout;
    const inode_end: u64 = @as(u64, inode_start) + @as(u64, inode_blocks);
    if (inode_end > @as(u64, size)) return error.BadLayout;
    if (@as(u64, bitmap_start) != inode_end) return error.BadLayout;

    const bitmap_blocks = @as(u64, size) / @as(u64, bitmap_bits_per_block) + 1;
    const bitmap_end: u64 = @as(u64, bitmap_start) + bitmap_blocks;
    if (bitmap_end > @as(u64, size)) return error.BadLayout;
    // A single unlink/truncate may free blocks spread across every bitmap
    // block of the filesystem; one journal transaction must be able to hold
    // all those bitmap updates plus inode/directory blocks.
    if (bitmap_blocks + 8 > @as(u64, expected_log_size)) return error.UnsupportedGeometry;
    const nmeta: u64 = 2 + @as(u64, n_log) + @as(u64, inode_blocks) + bitmap_blocks;
    // The probe validates the metadata region through the first bitmap block;
    // every supported geometry has all metadata inside blocks 0..8191.
    if (nmeta > @as(u64, bitmap_bits_per_block)) return error.UnsupportedGeometry;
    if (@as(u64, size) <= nmeta + 8) return error.BadLayout;
    if (@as(u64, n_blocks) != @as(u64, size) - nmeta) return error.BadLayout;

    return .{
        .part_index = 0,
        .part_start = 0,
        .part_sectors = 0,
        .fs_blocks = size,
        .n_blocks = n_blocks,
        .n_inodes = n_inodes,
        .n_log = n_log,
        .log_start = log_start,
        .inode_start = inode_start,
        .inode_blocks = inode_blocks,
        .bitmap_start = bitmap_start,
        .bitmap_blocks = @intCast(bitmap_blocks),
        .data_start = @intCast(nmeta),
    };
}

/// Validate the journal header in the first sector of FS block 2 (the header
/// block).  The header layout is `u32 n; u32 block[n]`; all 127 possible
/// entries for a 128-block journal fit in one 512-byte sector.  Rejecting a
/// corrupt header here prevents journal recovery from writing to arbitrary
/// blocks of the partition (including the superblock or the log itself, which
/// could deadlock/duplicate buffers during replay) and lets boot fall back to
/// the RAM disk.
pub fn validateJournalHeader(
    header_sector: *const [sector_size]u8,
    fs_blocks: u32,
    expected_log_size: u32,
    min_home_block: u32,
) ProbeError!void {
    // 4-byte count + 127 * 4-byte block entries fill one 512-byte sector.
    if (expected_log_size < 2 or expected_log_size > 128) {
        return error.UnsupportedGeometry;
    }
    if (min_home_block < 2 or min_home_block >= fs_blocks) {
        return error.UnsupportedGeometry;
    }
    const n = readU32le(header_sector[0..4]);
    if (n > expected_log_size - 1) return error.BadJournal;

    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const off: usize = 4 + @as(usize, i) * 4;
        const blockno = readU32le(header_sector[off..][0..4]);
        // Valid transactions only modify inode/bitmap/data blocks; block 0,
        // the superblock, and the journal area must never be replay targets.
        if (blockno < min_home_block or blockno >= fs_blocks) return error.BadJournal;
        var j: u32 = 0;
        while (j < i) : (j += 1) {
            const prev_off: usize = 4 + @as(usize, j) * 4;
            if (readU32le(header_sector[prev_off..][0..4]) == blockno) {
                return error.BadJournal;
            }
        }
    }
}

/// Validate the root inode fields that the mount path depends on.  `bytes`
/// points at the 68-byte root inode (inode number 1) inside the first inode
/// block: type directory, nlink >= 1, plausible size, and every non-zero
/// direct/indirect block pointer inside the data area without duplicates.
pub fn validateRootInode(
    bytes: *const [inode_size]u8,
    fs_blocks: u32,
    data_start: u32,
) ProbeError!RootInodeInfo {
    const kind = readU16le(bytes[0..2]);
    const major = readU16le(bytes[2..4]);
    const minor = readU16le(bytes[4..6]);
    const nlink = readU16le(bytes[6..8]);
    const size = readU32le(bytes[8..12]);
    if (kind != 1) return error.BadRootInode; // T_DIR
    if (major != 0 or minor != 0) return error.BadRootInode;
    if (nlink == 0) return error.BadRootInode;
    if (size < layout.dirent_size * 2) return error.BadRootInode;
    if (size % layout.dirent_size != 0) return error.BadRootInode;
    if (@as(u64, size) > @as(u64, layout.max_file) * fs_block_size) {
        return error.BadRootInode;
    }

    var addrs: [layout.n_direct + 2]u32 = undefined;
    for (&addrs, 0..) |*addr, i| {
        addr.* = readU32le(bytes[12 + i * 4 ..][0..4]);
    }
    if (addrs[0] == 0) return error.BadRootInode;
    for (addrs, 0..) |addr, i| {
        if (addr == 0) continue;
        if (addr < data_start or addr >= fs_blocks) return error.BadRootInode;
        var j: usize = 0;
        while (j < i) : (j += 1) {
            if (addrs[j] == addr) return error.BadRootInode;
        }
    }
    return .{ .size = size, .first_block = addrs[0] };
}

/// Validate the first 1 KiB data block of the root directory.  Checks that
/// "." and ".." are intact and every non-empty entry refers to a plausible
/// inode number below the filesystem's inode count.
pub fn validateRootDirBlock(
    block: *const [fs_block_size]u8,
    n_inodes: u32,
) ProbeError!void {
    const ds: usize = layout.dirent_size;
    var off: usize = 0;
    while (off < block.len) : (off += ds) {
        const inum = readU16le(block[off..][0..2]);
        const name = block[off + 2 ..][0..layout.dir_size];
        if (off == 0) {
            if (inum != layout.root_ino) return error.BadRootInode;
            if (name[0] != '.' or name[1] != 0 or !allZero(name[2..])) {
                return error.BadRootInode;
            }
        } else if (off == ds) {
            if (inum != layout.root_ino) return error.BadRootInode;
            if (name[0] != '.' or name[1] != '.' or name[2] != 0 or
                !allZero(name[3..]))
            {
                return error.BadRootInode;
            }
        } else if (inum != 0) {
            if (inum >= n_inodes) return error.BadRootInode;
            if (name[0] == 0) return error.BadRootInode;
        }
    }
}

/// Verify that all metadata blocks (boot, superblock, journal, inode blocks
/// and bitmap blocks) are marked allocated in the first bitmap block.  A
/// corrupted bitmap must not let the allocator overwrite filesystem metadata.
pub fn validateMetadataBitmap(
    bitmap_block: *const [fs_block_size]u8,
    data_start: u32,
) ProbeError!void {
    if (data_start == 0 or data_start > bitmap_bits_per_block) {
        return error.UnsupportedGeometry;
    }
    var blockno: u32 = 0;
    while (blockno < data_start) : (blockno += 1) {
        const bit: u3 = @intCast(blockno % 8);
        if (bitmap_block[blockno / 8] & (@as(u8, 1) << bit) == 0) {
            return error.BadBitmap;
        }
    }
}

/// Verify that `blockno` is marked in use in its bitmap block.
pub fn validateBlockUsed(
    bitmap_block: *const [fs_block_size]u8,
    blockno: u32,
) ProbeError!void {
    const bit_in_block = blockno % bitmap_bits_per_block;
    const bit: u3 = @intCast(bit_in_block % 8);
    if (bitmap_block[bit_in_block / 8] & (@as(u8, 1) << bit) == 0) {
        return error.BadBitmap;
    }
}

/// Probe partition 2 (the official Linux rootfs slot) for a Vela FS.
/// Only partition 2 is considered: partition 1 is the boot FAT and we never
/// want to accidentally mount an unrelated partition containing FS magic.
/// The 32-byte superblock is at partition byte offset 1024, i.e. the first
/// 32 bytes of the first 512-byte sector of FS block 1.
pub fn probePartition2(
    mbr: *const [sector_size]u8,
    sb_sector: *const [sector_size]u8,
    expected_log_size: u32,
    inodes_per_block: u32,
) ProbeError!SuperblockInfo {
    const parts = try parseMbr(mbr);
    const part = parts[1];
    if (part.ptype == 0 or part.start_lba == 0 or part.sectors == 0) return error.MissingPartition;
    if (part.sectors <= 2) return error.InvalidPartition;

    var sb: [32]u8 = undefined;
    @memcpy(&sb, sb_sector[0..32]);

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

fn putU16le(bytes: []u8, v: u16) void {
    std.mem.writeInt(u16, bytes[0..2], v, .little);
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

fn makeTestRootInode(buf: *[inode_size]u8) void {
    @memset(buf, 0);
    putU16le(buf[0..2], 1); // T_DIR
    putU16le(buf[6..8], 1); // nlink = 1
    putU32le(buf[8..12], 1024);
    putU32le(buf[12..16], 501);
}

fn makeTestRootDir(buf: *[fs_block_size]u8) void {
    @memset(buf, 0);
    putU16le(buf[0..2], 1);
    buf[2] = '.';
    putU16le(buf[16..18], 1);
    buf[18] = '.';
    buf[19] = '.';
    putU16le(buf[32..34], 2);
    buf[34] = 'x';
}

test "valid 4 MiB and 768 MiB filesystems probe cleanly" {
    // Default embedded ramdisk: 4096 blocks, 200 inodes, log 128, 15 inodes/block.
    var sb: [32]u8 = undefined;
    makeTestSuperblock(&sb, 4096, 200, 128, 15);
    const a = try validateSuperblock(&sb, 4096, 128, 15);
    try std.testing.expectEqual(@as(u32, 4096), a.fs_blocks);
    try std.testing.expectEqual(@as(u32, 145), a.data_start);

    // Official p2: 1,572,864 sectors = 786,432 KiB blocks = 768 MiB.
    makeTestSuperblock(&sb, 786_432, 4096, 128, 15);
    const b = try validateSuperblock(&sb, 786_432, 128, 15);
    try std.testing.expectEqual(@as(u32, 786_432), b.fs_blocks);
    try std.testing.expectEqual(@as(u32, 4096), b.n_inodes);
    try std.testing.expectEqual(@as(u32, 130), b.inode_start);
    try std.testing.expectEqual(@as(u32, 274), b.inode_blocks);
    try std.testing.expectEqual(@as(u32, 404), b.bitmap_start);
    try std.testing.expectEqual(@as(u32, 97), b.bitmap_blocks);
    try std.testing.expectEqual(@as(u32, 501), b.data_start);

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

    // Out-of-range inode/bitmap start must be rejected before mounting.
    makeTestSuperblock(&sb, 4096, 200, 128, 15);
    putU32le(sb[24..28], 4000);
    try std.testing.expectError(error.BadLayout, validateSuperblock(&sb, 4096, 128, 15));

    makeTestSuperblock(&sb, 4096, 200, 128, 15);
    putU32le(sb[28..32], 4096);
    try std.testing.expectError(error.BadLayout, validateSuperblock(&sb, 4096, 128, 15));
}

test "partition 2 probe checks MBR and parses contiguous 32-byte superblock" {
    const mbr = makeTestMbr(262145, 1_572_864, 0x83);
    var sector: [sector_size]u8 = @splat(0);
    var sb: [32]u8 = undefined;
    makeTestSuperblock(&sb, 786_432, 4096, 128, 15);
    // The superblock is the first 32 bytes of FS block 1/sector p2+2; all
    // fields (including n_log/inode_start/bitmap_start) are in this sector.
    @memcpy(sector[0..32], sb[0..32]);

    const info = try probePartition2(&mbr, &sector, 128, 15);
    try std.testing.expectEqual(@as(u32, 262145), info.part_start);
    try std.testing.expectEqual(@as(u32, 786_432), info.fs_blocks);
    try std.testing.expectEqual(@as(u32, 404), info.bitmap_start);

    // ext4 superblock does not carry our magic -> must fall back.
    putU32le(sector[0..4], 0x0010_0000);
    try std.testing.expectError(error.BadMagic, probePartition2(&mbr, &sector, 128, 15));

    // Missing / invalid p2.
    const empty_mbr = makeTestMbr(0, 0, 0);
    try std.testing.expectError(error.MissingPartition, probePartition2(&empty_mbr, &sector, 128, 15));

    // Bad MBR signature.
    var bad_mbr = mbr;
    bad_mbr[510] = 0;
    try std.testing.expectError(error.BadMbrSignature, probePartition2(&bad_mbr, &sector, 128, 15));
}

test "journal header bounds and root inode checks" {
    var hdr: [sector_size]u8 = @splat(0);
    try validateJournalHeader(&hdr, 786_432, 128, 130); // n == 0 clean

    putU32le(hdr[0..4], 2);
    putU32le(hdr[4..8], 500);
    putU32le(hdr[8..12], 786_431);
    try validateJournalHeader(&hdr, 786_432, 128, 130);

    // n above journal capacity.
    putU32le(hdr[0..4], 128);
    try std.testing.expectError(error.BadJournal, validateJournalHeader(&hdr, 786_432, 128, 130));

    // Block index outside filesystem / block zero / metadata home block.
    putU32le(hdr[0..4], 2);
    putU32le(hdr[8..12], 786_432);
    try std.testing.expectError(error.BadJournal, validateJournalHeader(&hdr, 786_432, 128, 130));
    putU32le(hdr[8..12], 0);
    try std.testing.expectError(error.BadJournal, validateJournalHeader(&hdr, 786_432, 128, 130));
    putU32le(hdr[8..12], 129);
    try std.testing.expectError(error.BadJournal, validateJournalHeader(&hdr, 786_432, 128, 130));

    // Duplicate home blocks could alias the same replay buffer.
    putU32le(hdr[8..12], 500);
    try std.testing.expectError(error.BadJournal, validateJournalHeader(&hdr, 786_432, 128, 130));

    var inode: [inode_size]u8 = undefined;
    makeTestRootInode(&inode);
    const root = try validateRootInode(&inode, 786_432, 501);
    try std.testing.expectEqual(@as(u32, 1024), root.size);
    try std.testing.expectEqual(@as(u32, 501), root.first_block);

    inode[0] = 2; // T_FILE
    try std.testing.expectError(error.BadRootInode, validateRootInode(&inode, 786_432, 501));
    makeTestRootInode(&inode);
    putU32le(inode[12..16], 786_432);
    try std.testing.expectError(error.BadRootInode, validateRootInode(&inode, 786_432, 501));
    putU32le(inode[12..16], 500); // metadata block
    try std.testing.expectError(error.BadRootInode, validateRootInode(&inode, 786_432, 501));
    makeTestRootInode(&inode);
    putU32le(inode[8..12], 0);
    try std.testing.expectError(error.BadRootInode, validateRootInode(&inode, 786_432, 501));
    makeTestRootInode(&inode);
    putU32le(inode[8..12], 1023); // not a whole number of dirents
    try std.testing.expectError(error.BadRootInode, validateRootInode(&inode, 786_432, 501));
    makeTestRootInode(&inode);
    putU32le(inode[16..20], 501); // duplicate direct block
    try std.testing.expectError(error.BadRootInode, validateRootInode(&inode, 786_432, 501));
}

test "root directory block and metadata bitmap checks" {
    var dir: [fs_block_size]u8 = undefined;
    makeTestRootDir(&dir);
    try validateRootDirBlock(&dir, 4096);

    putU16le(dir[0..2], 2);
    try std.testing.expectError(error.BadRootInode, validateRootDirBlock(&dir, 4096));
    makeTestRootDir(&dir);
    dir[18] = 'x';
    try std.testing.expectError(error.BadRootInode, validateRootDirBlock(&dir, 4096));
    makeTestRootDir(&dir);
    putU16le(dir[32..34], 4096);
    try std.testing.expectError(error.BadRootInode, validateRootDirBlock(&dir, 4096));

    var bitmap: [fs_block_size]u8 = @splat(0xff);
    try validateMetadataBitmap(&bitmap, 501);
    try validateBlockUsed(&bitmap, 501);
    bitmap[501 / 8] &= ~(@as(u8, 1) << @intCast(501 % 8));
    try std.testing.expectError(error.BadBitmap, validateBlockUsed(&bitmap, 501));
    bitmap[0] &= ~@as(u8, 1);
    try std.testing.expectError(error.BadBitmap, validateMetadataBitmap(&bitmap, 501));
}
