#!/usr/bin/env python3
"""Build artifacts for the Milk-V Duo 256M (U-Boot) boot flow.

  mkimage_riscv.py image   kernel.elf Image
  mkimage_riscv.py bootscr boot.cmd  boot.scr

`image` converts the ELF (linked at 0x80200040) into a RISC-V Linux-style
flat Image: a 64-byte header at 0x80200000 whose code0 is `jal zero, +64`,
jumping over the header to the kernel payload.  BSS is materialised as zeros
so U-Boot's flat copy leaves the kernel with a clean BSS.
"""
import gzip
import hashlib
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

# ---------------------------------------------------------------------------
# FIT image (U-Boot bootm) generation without external mkimage
# ---------------------------------------------------------------------------

class FdtBuilder:
    def __init__(self):
        self.struct = bytearray()
        self.strings = bytearray()
        self.str_off = {}

    def _str(self, name):
        if name not in self.str_off:
            self.str_off[name] = len(self.strings)
            self.strings += name.encode() + b"\0"
        return self.str_off[name]

    def begin(self, name):
        self.struct += struct.pack(">I", 1)  # FDT_BEGIN_NODE
        b = name.encode() + b"\0"
        b += b"\0" * ((4 - len(b) % 4) % 4)
        self.struct += b

    def end(self):
        self.struct += struct.pack(">I", 2)  # FDT_END_NODE

    def prop(self, name, data):
        self.struct += struct.pack(">III", 3, len(data), self._str(name))
        self.struct += data
        self.struct += b"\0" * ((4 - len(data) % 4) % 4)

    def prop_str(self, name, value):
        self.prop(name, value.encode() + b"\0")

    def prop_u32(self, name, *values):
        self.prop(name, b"".join(struct.pack(">I", v & 0xffffffff) for v in values))

    def finish(self):
        self.struct += struct.pack(">I", 9)  # FDT_END
        # libfdt expects totalsize to include padding to a 4-byte boundary.
        self.strings += b"\0" * ((4 - len(self.strings) % 4) % 4)
        self.struct += b"\0" * ((4 - len(self.struct) % 4) % 4)
        off_mem = 40
        off_struct = 56  # 40-byte header + 16-byte empty memory reservation map
        off_strings = off_struct + len(self.struct)
        total = off_strings + len(self.strings)
        hdr = struct.pack(">IIIIIIIIII",
                          0xd00dfeed, total, off_struct, off_strings, off_mem,
                          17, 16, 0, len(self.strings), len(self.struct))
        return hdr + b"\0" * 16 + bytes(self.struct) + bytes(self.strings)


def build_fit(image_path, dtb_path, out_path, config_name="config-sg2002_milkv_duo256m_musl_riscv64_sd"):
    """Create a U-Boot FIT image (`boot.sd`) for the official Duo 256M flow.

    Stock Duo 256M U-Boot (SDK v2) runs `sdboot`, loads `boot.sd` from the FAT
    boot partition and calls `bootm` with the FIT configuration
    `config-sg2002_milkv_duo256m_musl_riscv64_sd`.  The kernel is our flat
    RISC-V Image (gzip-compressed) loaded at 0x80200000; its 64-byte header
    jumps to _entry at 0x80200040.  The FDT is only required by U-Boot's
    bootm plumbing (our kernel ignores it).
    """
    image = open(image_path, "rb").read()
    dtb = open(dtb_path, "rb").read()
    if dtb[:4] != b"\xd0\x0d\xfe\xed":
        die("invalid device tree blob")
    if image[:4] != b"\x6f\x00\x00\x04":
        die("kernel Image does not start with the expected jump header")
    image_gz = gzip.compress(image, compresslevel=9, mtime=0)
    kernel_crc = zlib.crc32(image_gz) & 0xffffffff
    fdt_hash = hashlib.sha256(dtb).digest()

    f = FdtBuilder()
    f.begin("")
    f.prop_u32("timestamp", int(time.time()))
    f.prop_str("description", "xv6-zig Milk-V Duo 256M FIT image")
    f.prop_u32("#address-cells", 1)
    f.begin("images")
    f.begin("kernel-1")
    f.prop_str("description", "xv6-zig kernel Image (gzip)")
    f.prop("data", image_gz)
    f.prop_str("type", "kernel")
    f.prop_str("arch", "riscv")
    f.prop_str("os", "linux")
    f.prop_str("compression", "gzip")
    f.prop_u32("load", 0x80200000)
    f.prop_u32("entry", 0x80200000)
    f.begin("hash-1")
    f.prop_str("algo", "crc32")
    f.prop("value", struct.pack(">I", kernel_crc))
    f.end()
    f.end()
    f.begin("fdt-1")
    f.prop_str("description", "Milk-V Duo 256M device tree")
    f.prop("data", dtb)
    f.prop_str("type", "flat_dt")
    f.prop_str("arch", "riscv")
    f.prop_str("compression", "none")
    f.begin("hash-1")
    f.prop_str("algo", "sha256")
    f.prop("value", fdt_hash)
    f.end()
    f.end()
    f.end()
    f.begin("configurations")
    f.prop_str("default", config_name)
    f.begin(config_name)
    f.prop_str("description", "boot xv6-zig from Milk-V Duo 256M SD boot partition")
    f.prop_str("kernel", "kernel-1")
    f.prop_str("fdt", "fdt-1")
    f.end()
    f.end()
    f.end()
    fit = f.finish()
    with open(out_path, "wb") as fo:
        fo.write(fit)
    print("mkimage_riscv: wrote %s (%d bytes FIT; kernel gzip %d bytes from %d; config %s)" % (
        out_path, len(fit), len(image_gz), len(image), config_name))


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
    if len(sys.argv) < 4:
        die("usage: mkimage_riscv.py image <kernel.elf> <Image> | bootscr <boot.cmd> <boot.scr> | fit <Image> <dtb> <boot.sd>")
    mode = sys.argv[1]
    if mode == "image" and len(sys.argv) == 4:
        build_image(sys.argv[2], sys.argv[3])
    elif mode == "bootscr" and len(sys.argv) == 4:
        build_bootscr(sys.argv[2], sys.argv[3])
    elif mode == "fit" and len(sys.argv) == 5:
        build_fit(sys.argv[2], sys.argv[3], sys.argv[4])
    else:
        die("unknown mode or wrong argument count: " + mode)
