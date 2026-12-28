//! Minimal static ELF64 RISC-V executable writer compatible with Vela OS's loader.
const std = @import("std");
const util = @import("util.zig");
const codegen = @import("codegen.zig");

const Allocator = util.Allocator;
const Error = util.Error;

const page_file_offset: u64 = 0x1000;
const max_elf_size: u64 = 64 * 1024 * 1024;

fn put16(buf: []u8, off: usize, v: u16) void {
    buf[off] = @truncate(v);
    buf[off + 1] = @truncate(v >> 8);
}
fn put32(buf: []u8, off: usize, v: u32) void {
    var i: usize = 0;
    while (i < 4) : (i += 1) buf[off + i] = @truncate(v >> @intCast(i * 8));
}
fn put64(buf: []u8, off: usize, v: u64) void {
    var i: usize = 0;
    while (i < 8) : (i += 1) buf[off + i] = @truncate(v >> @intCast(i * 8));
}

fn writePhdr(buf: []u8, off: usize, flags: u32, file_off: u64, vaddr: u64, filesz: u64, memsz: u64) void {
    put32(buf, off + 0, 1); // PT_LOAD
    put32(buf, off + 4, flags);
    put64(buf, off + 8, file_off);
    put64(buf, off + 16, vaddr);
    put64(buf, off + 24, vaddr);
    put64(buf, off + 32, filesz);
    put64(buf, off + 40, memsz);
    put64(buf, off + 48, 0x1000);
}

pub fn build(alloc: Allocator, em: *const codegen.EmitOutput) Error![]u8 {
    const text_size: u64 = em.text.len;
    if (text_size == 0) return error.CompileFailed;
    const file_len = page_file_offset + em.data_base + em.data_filesz;
    if (file_len > max_elf_size) return error.CompileFailed;
    if (em.data_base + em.data_memsz > 0x7000_0000) return error.CompileFailed;
    const out = alloc.alloc(u8, @intCast(file_len)) catch return error.OutOfMemory;
    @memset(out, 0);

    // ELF header (64 bytes).
    out[0] = 0x7f;
    out[1] = 'E';
    out[2] = 'L';
    out[3] = 'F';
    out[4] = 2; // ELFCLASS64
    out[5] = 1; // ELFDATA2LSB
    out[6] = 1; // EV_CURRENT
    out[7] = 0;
    put16(out, 16, 2); // ET_EXEC
    put16(out, 18, 243); // EM_RISCV
    put32(out, 20, 1); // EV_CURRENT
    put64(out, 24, em.entry);
    put64(out, 32, 64); // e_phoff
    put64(out, 40, 0); // e_shoff
    put32(out, 48, 0); // e_flags (soft-float ABI)
    put16(out, 52, 64); // e_ehsize
    put16(out, 54, 56); // e_phentsize
    put16(out, 56, 3); // e_phnum
    put16(out, 58, 0);
    put16(out, 60, 0);
    put16(out, 62, 0);

    // Program headers.
    writePhdr(out, 64, 5, page_file_offset, 0, text_size, text_size); // R+X
    writePhdr(out, 64 + 56, 4, page_file_offset + em.rodata_base, em.rodata_base, em.rodata_size, em.rodata_size); // R
    writePhdr(out, 64 + 112, 6, page_file_offset + em.data_base, em.data_base, em.data_filesz, em.data_memsz); // R+W

    // Text.
    @memcpy(out[@intCast(page_file_offset)..][0..@intCast(text_size)], em.text);
    // Data objects (rodata + initialized data).
    for (em.data) |obj| {
        if (!obj.has_init) continue;
        if (obj.init.len != obj.size) return error.CompileFailed;
        const foff = page_file_offset + obj.addr;
        if (foff + obj.size > file_len) return error.CompileFailed;
        @memcpy(out[@intCast(foff)..][0..@intCast(obj.size)], obj.init);
    }
    return out;
}
