#!/usr/bin/env python3
"""Build artifacts for the Milk-V Duo / Duo 256M (U-Boot) boot flow.

  mkimage_riscv.py image   kernel.elf Image
  mkimage_riscv.py bootscr boot.cmd  boot.scr
  mkimage_riscv.py fit Image boot.sd "description" \
      [--compression lzma|gzip] \
      --config <config-name> <dtb> [--config <config-name> <dtb> ...] \
      [--default <config-name>]

`image` converts the ELF (linked at 0x80200040) into a RISC-V Linux-style
flat Image: a 64-byte header at 0x80200000 whose code0 is `jal zero, +64`,
jumping over the header to the kernel payload.  BSS is materialised as zeros
so U-Boot's flat copy leaves the kernel with a clean BSS.
"""
import gzip
import hashlib
import lzma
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


def build_fit(image_path, out_path, description, configs, default_name=None,
              compression="lzma"):
    """Create a U-Boot FIT image (`boot.sd`) with one or more board configs.

    `configs` is a list of `(config_name, dtb_path)` pairs.  Each configuration
    gets its own FDT subimage (`fdt-1`, `fdt-2`, ...) and references the common
    compressed kernel (`kernel-1`).  The first configuration is the default
    unless `default_name` says otherwise.

    Stock Milk-V Duo 64M V1 U-Boot has `CONFIG_LZMA=y` and
    `# CONFIG_GZIP is not set`, so LZMA (the official image format) is the
    default and required for the V1 SDK; V2 also supports LZMA.  The Duo 64M
    images use `config-cv1800b_milkv_duo_sd` (V1 SDK, recommended for 64M) or
    `config-cv1800b_milkv_duo_musl_riscv64_sd` (V2 SDK).  Including both lets
    one `boot.sd` work with either stock firmware generation.  Duo 256M uses
    `config-sg2002_milkv_duo256m_musl_riscv64_sd`.
    """
    if not configs:
        die("fit requires at least one --config <name> <dtb>")
    if not description:
        die("empty FIT description")
    image = open(image_path, "rb").read()
    if image[:4] != b"\x6f\x00\x00\x04":
        die("kernel Image does not start with the expected jump header")
    if compression == "lzma":
        # LZMA_Alone header identical to the official images: props=0x5d,
        # dict=0x04000000, uncompressed size unknown (0xffffffffffffffff).
        kernel_data = lzma.compress(image, format=lzma.FORMAT_ALONE, preset=9)
    elif compression == "gzip":
        kernel_data = gzip.compress(image, compresslevel=9, mtime=0)
    else:
        die("unsupported FIT kernel compression: " + compression)
    kernel_crc = zlib.crc32(kernel_data) & 0xffffffff

    seen = set()
    parsed = []
    for name, dtb_path in configs:
        if not name or name in seen:
            die("invalid or duplicate FIT configuration name: %r" % (name,))
        seen.add(name)
        dtb = open(dtb_path, "rb").read()
        if dtb[:4] != b"\xd0\x0d\xfe\xed":
            die("invalid device tree blob: " + dtb_path)
        parsed.append((name, dtb))
    if default_name is None:
        default_name = parsed[0][0]
    if default_name not in seen:
        die("default configuration %r is not in configs" % (default_name,))

    f = FdtBuilder()
    f.begin("")
    f.prop_u32("timestamp", int(time.time()))
    f.prop_str("description", description)
    # Official Duo FIT images use 64-bit (two-cell) load/entry addresses:
    # root #address-cells = <2>, load/entry = <0 0x80200000>.
    f.prop_u32("#address-cells", 2)
    f.begin("images")
    f.begin("kernel-1")
    f.prop_str("description", "vela kernel Image (" + compression + ")")
    f.prop("data", kernel_data)
    f.prop_str("type", "kernel")
    f.prop_str("arch", "riscv")
    f.prop_str("os", "linux")
    f.prop_str("compression", compression)
    f.prop_u32("load", 0, 0x80200000)
    f.prop_u32("entry", 0, 0x80200000)
    f.begin("hash-1")
    f.prop_str("algo", "crc32")
    f.prop("value", struct.pack(">I", kernel_crc))
    f.end()
    f.end()
    for idx, (cfg_name, dtb) in enumerate(parsed, 1):
        f.begin("fdt-%d" % idx)
        f.prop_str("description", "Milk-V Duo device tree (%s)" % cfg_name)
        f.prop("data", dtb)
        f.prop_str("type", "flat_dt")
        f.prop_str("arch", "riscv")
        f.prop_str("compression", "none")
        f.begin("hash-1")
        f.prop_str("algo", "sha256")
        f.prop("value", hashlib.sha256(dtb).digest())
        f.end()
        f.end()
    f.end()
    f.begin("configurations")
    f.prop_str("default", default_name)
    for idx, (cfg_name, _) in enumerate(parsed, 1):
        f.begin(cfg_name)
        f.prop_str("description", "boot vela from Milk-V Duo SD boot partition (%s)" % cfg_name)
        f.prop_str("kernel", "kernel-1")
        f.prop_str("fdt", "fdt-%d" % idx)
        f.end()
    f.end()
    f.end()
    fit = f.finish()
    with open(out_path, "wb") as fo:
        fo.write(fit)
    print("mkimage_riscv: wrote %s (%d bytes FIT; kernel %s %d bytes from %d; configs %s; default %s)" % (
        out_path, len(fit), compression, len(kernel_data), len(image),
        ",".join(name for name, _ in configs), default_name))


def build_fit_cli(args):
    if len(args) < 6:
        die("usage: mkimage_riscv.py fit <Image> <boot.sd> <description> [--compression lzma|gzip] --config <name> <dtb> [--config ...] [--default <name>]")
    image_path, out_path, description = args[0], args[1], args[2]
    configs = []
    default_name = None
    compression = "lzma"
    i = 3
    while i < len(args):
        flag = args[i]
        if flag == "--config":
            if i + 2 >= len(args):
                die("--config requires <name> <dtb>")
            configs.append((args[i + 1], args[i + 2]))
            i += 3
        elif flag == "--default":
            if i + 1 >= len(args):
                die("--default requires <name>")
            default_name = args[i + 1]
            i += 2
        elif flag == "--compression":
            if i + 1 >= len(args):
                die("--compression requires lzma or gzip")
            compression = args[i + 1]
            i += 2
        else:
            die("unknown fit option: " + flag)
    build_fit(image_path, out_path, description, configs, default_name, compression)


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
    name = b"vela boot script"
    hdr[32:32 + len(name)] = name
    hcrc = zlib.crc32(hdr) & 0xFFFFFFFF
    struct.pack_into(">I", hdr, 4, hcrc)
    with open(out_path, "wb") as f:
        f.write(hdr)
        f.write(script)
    print("mkimage_riscv: wrote %s (%d byte script)" % (out_path, size))

if __name__ == "__main__":
    if len(sys.argv) < 4:
        die("usage: mkimage_riscv.py image <kernel.elf> <Image> | bootscr <boot.cmd> <boot.scr> | fit <Image> <boot.sd> <description> --config <name> <dtb> ...")
    mode = sys.argv[1]
    if mode == "image" and len(sys.argv) == 4:
        build_image(sys.argv[2], sys.argv[3])
    elif mode == "bootscr" and len(sys.argv) == 4:
        build_bootscr(sys.argv[2], sys.argv[3])
    elif mode == "fit":
        build_fit_cli(sys.argv[2:])
    else:
        die("unknown mode or wrong argument count: " + mode)
