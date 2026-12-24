#!/usr/bin/env python3
"""Build artifacts for the Milk-V Duo 256M (U-Boot) boot flow.

  mkimage_riscv.py image   kernel.elf Image
  mkimage_riscv.py bootscr boot.cmd  boot.scr

`image` converts the ELF (linked at 0x80200040) into a RISC-V Linux-style
flat Image: a 64-byte header at 0x80200000 whose code0 is `jal zero, +64`,
jumping over the header to the kernel payload.  BSS is materialised as zeros
so U-Boot's flat copy leaves the kernel with a clean BSS.
"""
import struct
import sys
import time
import zlib

IMAGE_LOAD_ADDR = 0x80200000
ENTRY_ADDR = 0x80200040
TEXT_OFFSET = 0x200000  # 2 MiB from start of RAM (0x80000000)

def die(msg):
    print("mkimage_riscv: " + msg, file=sys.stderr)
    sys.exit(1)

def build_image(elf_path, out_path):
    data = open(elf_path, "rb").read()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        die("expected a 64-bit little-endian ELF")
    e_entry, e_phoff = struct.unpack_from("<QQ", data, 24)
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)
    segs = []
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        p_type, p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align = struct.unpack_from("<IIQQQQQQ", data, off)
        if p_type == 1 and p_memsz > 0:
            segs.append((p_paddr, p_offset, p_filesz, p_memsz))
    if not segs:
        die("ELF has no PT_LOAD segments")
    base = min(s[0] for s in segs)
    end = max(s[0] + s[3] for s in segs)
    if base != IMAGE_LOAD_ADDR:
        die("kernel load address is 0x%x, expected 0x%x" % (base, IMAGE_LOAD_ADDR))
    if e_entry != ENTRY_ADDR:
        die("ELF entry is 0x%x, expected 0x%x (64-byte Image header at 0x%x)" % (
            e_entry, ENTRY_ADDR, IMAGE_LOAD_ADDR))

    image = bytearray(end - base)  # zero-filled: covers .bss as well
    for paddr, poff, filesz, memsz in segs:
        image[paddr - base:paddr - base + filesz] = data[poff:poff + filesz]

    image_size = len(image)
    # Patch the 64-byte RISC-V Image header reserved at the start of .text.
    struct.pack_into("<I", image, 0, 0x0400006F)   # jal x0, +64
    struct.pack_into("<I", image, 4, 0x00000013)   # nop
    struct.pack_into("<Q", image, 8, TEXT_OFFSET)
    struct.pack_into("<Q", image, 16, image_size)
    struct.pack_into("<Q", image, 24, 0)           # flags: little-endian
    struct.pack_into("<I", image, 32, 2)           # version 0.2
    struct.pack_into("<I", image, 36, 0)
    struct.pack_into("<Q", image, 40, 0)
    image[48:56] = b"RISCV\x00\x00\x00"
    struct.pack_into("<I", image, 56, 0x05435352)  # "RSC\x05"
    struct.pack_into("<I", image, 60, 0)

    with open(out_path, "wb") as f:
        f.write(image)
    print("mkimage_riscv: wrote %s (%d bytes, load 0x%x, entry 0x%x, end 0x%x)" % (
        out_path, image_size, IMAGE_LOAD_ADDR, ENTRY_ADDR, end))

def build_bootscr(cmd_path, out_path):
    script = open(cmd_path, "rb").read()
    # Legacy U-Boot image header (big-endian), type=script, comp=none,
    # os=linux, arch=riscv.
    size = len(script)
    dcrc = zlib.crc32(script) & 0xFFFFFFFF
    hdr = bytearray(64)
    struct.pack_into(">IIIIIII", hdr, 0,
                     0x27051956, 0, 0, size, 0, 0, dcrc)
    hdr[28] = 5   # IH_OS_LINUX
    hdr[29] = 26  # IH_ARCH_RISCV
    hdr[30] = 6   # IH_TYPE_SCRIPT
    hdr[31] = 0   # IH_COMP_NONE
    name = b"xv6-zig boot script"
    hdr[32:32 + len(name)] = name
    hcrc = zlib.crc32(hdr) & 0xFFFFFFFF
    struct.pack_into(">I", hdr, 4, hcrc)
    with open(out_path, "wb") as f:
        f.write(hdr)
        f.write(script)
    print("mkimage_riscv: wrote %s (%d byte script)" % (out_path, size))

if __name__ == "__main__":
    if len(sys.argv) != 4:
        die("usage: mkimage_riscv.py image <kernel.elf> <Image> | bootscr <boot.cmd> <boot.scr>")
    mode, src, dst = sys.argv[1:4]
    if mode == "image":
        build_image(src, dst)
    elif mode == "bootscr":
        build_bootscr(src, dst)
    else:
        die("unknown mode " + mode)
