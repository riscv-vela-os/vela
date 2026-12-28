//! Small general-purpose allocator backed directly by Vela's sbrk syscall.
//! Free blocks are kept in an address-sorted doubly linked list and coalesced
//! with adjacent neighbours, so long editing sessions reuse memory instead of
//! leaking heap on every allocation.

const std = @import("std");
const sys = @import("vela_sys.zig");

const Header = extern struct {
    size: usize, // total block size in bytes, including this header
    prev: ?*Header,
    next: ?*Header,
};

const header_size = @sizeOf(Header);
const min_split = header_size + 16;

var free_head: ?*Header = null;
var heap_end: usize = 0;
var dummy: u8 = 0;

fn alignUp(v: usize, a: usize) usize {
    return (v + (a - 1)) & ~(a - 1);
}

fn listRemove(h: *Header) void {
    if (h.prev) |p| p.next = h.next else free_head = h.next;
    if (h.next) |n| n.prev = h.prev;
    h.prev = null;
    h.next = null;
}

fn insertSorted(h: *Header) void {
    var cur = free_head;
    var prev: ?*Header = null;
    const addr = @intFromPtr(h);
    while (cur) |c| {
        if (@intFromPtr(c) > addr) break;
        prev = c;
        cur = c.next;
    }
    h.prev = prev;
    h.next = cur;
    if (prev) |p| p.next = h else free_head = h;
    if (cur) |c| c.prev = h;
}

fn mergeFree(h: *Header) void {
    // Coalesce with next free block if adjacent.
    if (h.next) |n| {
        if (@intFromPtr(h) + h.size == @intFromPtr(n)) {
            h.size += n.size;
            h.next = n.next;
            if (n.next) |nn| nn.prev = h;
        }
    }
    // Coalesce with previous free block if adjacent.
    if (h.prev) |p| {
        if (@intFromPtr(p) + p.size == @intFromPtr(h)) {
            p.size += h.size;
            p.next = h.next;
            if (h.next) |n| n.prev = p;
        }
    }
}

fn grow(need: usize) ?*Header {
    const chunk = alignUp(@max(need, 16 * 1024), 4096);
    const base = sys.sbrk(@intCast(chunk));
    if (base == 0) return null;
    const aligned = alignUp(base, 16);
    // The leading alignment sliver is unusable; shrink chunk accordingly.
    const usable_end = base + chunk;
    if (aligned + header_size + 16 > usable_end) return null;
    const h: *Header = @ptrFromInt(aligned);
    h.* = .{ .size = usable_end - aligned, .prev = null, .next = null };
    if (heap_end == 0) heap_end = aligned;
    insertSorted(h);
    mergeFree(h);
    return h;
}

fn mapAlloc(len: usize, alignment: std.mem.Alignment) ?[*]u8 {
    if (len == 0) return null;
    const align_bytes = @max(alignment.toByteUnits(), 16);
    const padded = alignUp(len, 16);

    var iter = free_head;
    while (iter) |h| {
        const next = h.next;
        const block_start = @intFromPtr(h);
        const block_end = block_start + h.size;
        const payload = alignUp(block_start + header_size, align_bytes);
        const data_end = payload + padded;
        if (data_end > block_end) {
            iter = next;
            continue;
        }
        // If the alignment gap between the block header and chosen payload is
        // too small to be its own block, just consume it as part of the
        // allocated block (the header stays at block_start).
        const hdr_addr = payload - header_size;
        if (hdr_addr - block_start > 0 and hdr_addr - block_start < header_size + 16) {
            // Still usable: the header moves forward inside the free block;
            // the leading fragment is abandoned (bounded by alignment).
        }
        listRemove(h);
        const new_hdr: *Header = @ptrFromInt(hdr_addr);
        const remaining = block_end - data_end;
        new_hdr.* = .{ .size = data_end - hdr_addr, .prev = null, .next = null };
        if (remaining >= min_split) {
            new_hdr.size = data_end - hdr_addr;
            const suffix: *Header = @ptrFromInt(data_end);
            suffix.* = .{ .size = remaining, .prev = null, .next = null };
            insertSorted(suffix);
            mergeFree(suffix);
        } else {
            new_hdr.size = block_end - hdr_addr;
        }
        @memset(@as([*]u8, @ptrFromInt(payload))[0..len], 0);
        return @ptrFromInt(payload);
    }
    const need = header_size + align_bytes + padded + header_size;
    _ = grow(need) orelse return null;
    return mapAlloc(len, alignment);
}

fn mapFree(ptr: *anyopaque, len: usize) void {
    _ = len;
    const payload = @intFromPtr(ptr);
    if (payload < header_size + 1) return;
    const h: *Header = @ptrFromInt(payload - header_size);
    h.prev = null;
    h.next = null;
    insertSorted(h);
    mergeFree(h);
}

fn vAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    _ = ctx;
    _ = ret_addr;
    return mapAlloc(len, alignment);
}

fn vResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    _ = ctx;
    _ = memory;
    _ = alignment;
    _ = new_len;
    _ = ret_addr;
    return false;
}

fn vRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    _ = ctx;
    _ = memory;
    _ = alignment;
    _ = new_len;
    _ = ret_addr;
    return null;
}

fn vFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    _ = ctx;
    _ = alignment;
    _ = ret_addr;
    mapFree(memory.ptr, memory.len);
}

const vtable = std.mem.Allocator.VTable{
    .alloc = vAlloc,
    .resize = vResize,
    .remap = vRemap,
    .free = vFree,
};

pub fn allocator() std.mem.Allocator {
    return .{ .ptr = @ptrCast(&dummy), .vtable = &vtable };
}
