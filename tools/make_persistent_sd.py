#!/usr/bin/env python3
"""Build the optional Vela persistent root filesystem for the microSD card.

Two safe, explicit modes:

  # Standalone FS image (768 MiB, matching official p2):
  python3 tools/make_persistent_sd.py --fs-out vela-persistent-fs.img

  # Clone a Milk-V Duo SD image and replace only p2 with the Vela filesystem:
  python3 tools/make_persistent_sd.py --base milkv-duo-sd-v1.1.4.img \
      --out vela-duo64-persistent.img

The boot partition (p1: fip.bin / boot.sd) and the MBR are never modified.
The stock ext4 rootfs in p2 is overwritten only in this opt-in output image;
booting a normal Vela image with an unmodified p2 still falls back to the
embedded RAM disk because the kernel validates a Vela superblock and its
metadata before using the card.

Run `zig build mkfs user` first (or pass --mkfs / --user-dir).
"""

from __future__ import annotations

import argparse
import os
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

BLOCK_SIZE = 1024
SECTOR_SIZE = 512
FS_MAGIC = 0x10203040
LOG_SIZE = 128  # keep in sync with kernel/param.zig / include/param.h
INODES_PER_BLOCK = 15  # 1024 / sizeof(struct dinode=68)
INODE_SIZE = 68  # sizeof(struct dinode) in include/fs.h
DIRENT_SIZE = 16  # sizeof(struct dirent): u16 inum + char[14]
MAX_FILE_BLOCKS = 12 + 256 + 256 * 256  # 65804 (~64.26 MiB)
BPB = BLOCK_SIZE * 8
MAX_BLOCKS = 786432  # 768 MiB, official p2 size
DEFAULT_INODES = 4096
P2_OFFSET = 446 + 16  # second primary MBR entry
EXTRA_TOOLS = ("vela-top", "vela-ed", "vela-httpd")
REQUIRED_NAMES = ("_init", "_sh", "_sshd", "_scp", *EXTRA_TOOLS)


def die(msg: str) -> "None":
    print(f"error: {msg}", file=sys.stderr)
    raise SystemExit(1)


def read_mbr_entries(mbr: bytes) -> list[tuple[int, int, int, int]]:
    entries = []
    for i in range(4):
        off = 446 + i * 16
        ptype = mbr[off + 4]
        start, sectors = struct.unpack_from("<II", mbr, off + 8)
        entries.append((i + 1, ptype, start, sectors))
    return entries


def read_mbr(path: Path) -> tuple[int, int, int]:
    with path.open("rb") as f:
        mbr = f.read(512)
    if len(mbr) < 512 or mbr[510] != 0x55 or mbr[511] != 0xAA:
        die(f"{path}: missing MBR signature")
    entries = read_mbr_entries(mbr)
    _, ptype, start, sectors = entries[1]
    if ptype == 0 or start == 0 or sectors <= 2:
        die(f"{path}: partition 2 is missing or too small")
    p2_end = start + sectors
    for idx, other_type, other_start, other_sectors in entries:
        if idx == 2 or other_type == 0 or other_sectors == 0:
            continue
        other_end = other_start + other_sectors
        if start < other_end and other_start < p2_end:
            die(f"{path}: partition 2 overlaps partition {idx} in the MBR")
    return ptype, start, sectors


def bit_is_set(buf: bytes, bit: int) -> bool:
    return (buf[bit // 8] & (1 << (bit % 8))) != 0


def validate_filesystem_image(path: Path, blocks: int, inodes: int) -> None:
    """Verify the generated image satisfies the kernel's mount-time checks."""
    if path.stat().st_size != blocks * BLOCK_SIZE:
        die("mkfs produced an unexpected image size")
    with path.open("rb") as f:
        f.seek(BLOCK_SIZE)
        sb = f.read(32)
        if len(sb) != 32:
            die("filesystem is too short for a superblock")
        magic, size, nblocks, ninodes, nlog, logstart, inodestart, bmapstart = struct.unpack(
            "<8I", sb
        )
        inode_blocks = inodes // INODES_PER_BLOCK + 1
        bitmap_blocks = blocks // BPB + 1
        nmeta = 2 + nlog + inode_blocks + bitmap_blocks
        if magic != FS_MAGIC:
            die("mkfs wrote wrong superblock magic")
        if size != blocks or ninodes != inodes or nlog != LOG_SIZE:
            die("mkfs geometry does not match the kernel layout")
        if nblocks != size - nmeta:
            die("mkfs block accounting is inconsistent")
        if logstart != 2 or inodestart != 2 + nlog or bmapstart != inodestart + inode_blocks:
            die("mkfs metadata layout is inconsistent")
        if bitmap_blocks + 8 > LOG_SIZE:
            die(
                f"{blocks} blocks needs {bitmap_blocks} bitmap blocks; "
                f"kernel journal ({LOG_SIZE}) cannot free a maximally fragmented file safely"
            )
        if nmeta > BPB or nmeta + 8 >= blocks:
            die("filesystem too small for metadata and data blocks")

        # Fresh image: empty journal header block (first sector checked by the
        # kernel), sane root inode and root directory, and metadata blocks
        # marked allocated in the first bitmap block.
        f.seek(2 * BLOCK_SIZE)
        journal_header = f.read(SECTOR_SIZE)
        if len(journal_header) != SECTOR_SIZE or any(journal_header):
            die("fresh filesystem journal header is not empty")

        f.seek(inodestart * BLOCK_SIZE + INODE_SIZE)
        root = f.read(INODE_SIZE)
        if len(root) != INODE_SIZE:
            die("filesystem is missing the root inode")
        kind, major, minor, nlink, rsize, _first_block = struct.unpack_from(
            "<HHHHII", root, 0
        )
        addrs = struct.unpack_from("<14I", root, 12)
        if kind != 1 or major != 0 or minor != 0 or nlink == 0:
            die("invalid root inode header in generated filesystem")
        if rsize < DIRENT_SIZE * 2 or rsize % DIRENT_SIZE != 0:
            die("invalid root directory size in generated filesystem")
        if rsize > MAX_FILE_BLOCKS * BLOCK_SIZE:
            die("root directory exceeds maximum file size")
        if addrs[0] == 0 or addrs[0] < nmeta or addrs[0] >= blocks:
            die("root directory first block is outside the data area")
        seen: set[int] = set()
        for addr in addrs:
            if addr == 0:
                continue
            if addr < nmeta or addr >= blocks:
                die("root inode block pointer outside data area")
            if addr in seen:
                die("root inode contains duplicate block pointers")
            seen.add(addr)

        f.seek(bmapstart * BLOCK_SIZE)
        bitmap = f.read(BLOCK_SIZE)
        if len(bitmap) != BLOCK_SIZE:
            die("filesystem is missing its first bitmap block")
        for blockno in range(nmeta):
            if not bit_is_set(bitmap, blockno):
                die(f"metadata block {blockno} is not marked allocated")
        root_bitmap_block = bmapstart + addrs[0] // BPB
        if root_bitmap_block == bmapstart:
            root_bitmap = bitmap
        else:
            f.seek(root_bitmap_block * BLOCK_SIZE)
            root_bitmap = f.read(BLOCK_SIZE)
            if len(root_bitmap) != BLOCK_SIZE:
                die("filesystem is missing the root bitmap block")
        if not bit_is_set(root_bitmap, addrs[0] % BPB):
            die("root directory block is not marked allocated")

        f.seek(addrs[0] * BLOCK_SIZE)
        rootdir = f.read(BLOCK_SIZE)
        if len(rootdir) != BLOCK_SIZE:
            die("filesystem is missing the root directory block")
        for off in range(0, BLOCK_SIZE, DIRENT_SIZE):
            inum = struct.unpack_from("<H", rootdir, off)[0]
            name = rootdir[off + 2 : off + 2 + 14]
            if off == 0:
                if inum != 1 or name != b"." + b"\0" * 13:
                    die('root directory is missing its "." entry')
            elif off == DIRENT_SIZE:
                if inum != 1 or name != b".." + b"\0" * 12:
                    die('root directory is missing its ".." entry')
            elif inum != 0:
                if inum >= inodes or name[0] == 0:
                    die("root directory has an invalid entry")


def collect_userland(repo: Path, user_dir: Path) -> list[Path]:
    # Mirror the default fs.img contents (all _* user binaries) plus the
    # native tools built into zig-out/user (vela-top, vela-ed, vela-httpd).
    files: list[Path] = []
    readme = repo / "misc" / "README"
    if not readme.is_file():
        die(f"missing {readme}")
    files.append(readme)

    missing = [name for name in REQUIRED_NAMES if not (user_dir / name).is_file()]
    if missing:
        die(f"{user_dir}: missing {', '.join(missing)}; run 'zig build mkfs user' first")

    seen = {"README"}
    for path in sorted(user_dir.iterdir()):
        if not path.is_file():
            continue
        if path.name.startswith("_"):
            name = path.name[1:]
        elif path.name in EXTRA_TOOLS:
            name = path.name
        else:
            continue
        if not name or len(name) > 14:
            die(f"user binary name too long for xv6 DIRSIZ: {path.name}")
        if name in seen:
            die(f"duplicate on-disk file name: {name}")
        seen.add(name)
        files.append(path)
    for tool in EXTRA_TOOLS:
        if tool not in seen:
            die(f"{user_dir}: missing native tool {tool}")
    return files


def build_fs(
    mkfs: Path,
    files: list[Path],
    out: Path,
    blocks: int,
    inodes: int,
) -> None:
    out.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".vela-fs-", dir=str(out.parent))
    os.close(fd)
    tmp = Path(tmp_name)
    try:
        env = os.environ.copy()
        env["VELA_MKFS_SIZE"] = str(blocks)
        env["VELA_MKFS_INODES"] = str(inodes)
        env["VELA_MKFS_DEVTMP"] = "1"
        res = subprocess.run(
            [str(mkfs), str(tmp), *(str(p) for p in files)],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if res.returncode != 0:
            sys.stderr.write(res.stdout)
            die(f"mkfs failed (exit {res.returncode})")
        validate_filesystem_image(tmp, blocks, inodes)
        os.chmod(tmp, 0o644)
        os.replace(tmp, out)
    finally:
        if tmp.exists():
            tmp.unlink()


def patch_base(
    base: Path,
    out: Path,
    fs_image: Path,
    p2_start: int,
    p2_sectors: int,
    force: bool,
) -> None:
    if out.resolve() == base.resolve():
        die("--out must differ from --base (use a new output image)")
    if out.exists() and not force:
        die(f"{out} already exists; pass --force to overwrite")

    base_size = base.stat().st_size
    p2_end = (p2_start + p2_sectors) * SECTOR_SIZE
    if base_size < p2_end:
        die(f"{base}: image is shorter than its partition 2")
    fs_size = fs_image.stat().st_size
    if fs_size > p2_sectors * SECTOR_SIZE:
        die(f"{fs_image}: filesystem does not fit in partition 2")

    out.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".vela-sd-", dir=str(out.parent))
    os.close(fd)
    tmp = Path(tmp_name)
    try:
        shutil.copyfile(base, tmp)
        with tmp.open("r+b") as dst, fs_image.open("rb") as src:
            dst.seek(p2_start * SECTOR_SIZE)
            shutil.copyfileobj(src, dst, length=4 * 1024 * 1024)
            # If a smaller --blocks value was chosen, clear the rest of p2 so
            # stale ext4 data cannot remain exposed beyond the Vela FS extent.
            tail = p2_sectors * SECTOR_SIZE - fs_size
            zero_chunk = b"\0" * (4 * 1024 * 1024)
            while tail > 0:
                n = min(tail, len(zero_chunk))
                dst.write(zero_chunk[:n])
                tail -= n
            dst.flush()
            os.fsync(dst.fileno())

        # Verify the copy left the MBR/p1 and the new p2 superblock intact.
        with base.open("rb") as bf, tmp.open("rb") as tf:
            if bf.read(512) != tf.read(512):
                die("internal error: MBR changed while patching p2")
            bf.seek(p2_start * SECTOR_SIZE + BLOCK_SIZE)
            tf.seek(p2_start * SECTOR_SIZE + BLOCK_SIZE)
            with fs_image.open("rb") as ff:
                ff.seek(BLOCK_SIZE)
                expected_sb = ff.read(32)
            if tf.read(32) != expected_sb:
                die("internal error: p2 superblock verification failed")

        os.chmod(tmp, stat.S_IRUSR | stat.S_IWUSR | stat.S_IRGRP | stat.S_IROTH)
        os.replace(tmp, out)
    finally:
        if tmp.exists():
            tmp.unlink()


def main() -> None:
    repo = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(
        description="Build a Vela persistent microSD root filesystem (p2) or patch a Duo image."
    )
    ap.add_argument("--fs-out", type=Path, help="write a standalone Vela FS image here")
    ap.add_argument("--base", type=Path, help="base Duo SD image whose p2 should be replaced")
    ap.add_argument("--out", type=Path, help="new SD image to write (with --base)")
    ap.add_argument("--blocks", type=int, default=None, help="filesystem size in 1 KiB blocks")
    ap.add_argument("--inodes", type=int, default=DEFAULT_INODES, help="on-disk inodes (default 4096)")
    ap.add_argument("--mkfs", type=Path, default=repo / "zig-out" / "mkfs" / "mkfs")
    ap.add_argument("--user-dir", type=Path, default=repo / "zig-out" / "user")
    ap.add_argument("--force", action="store_true", help="overwrite --fs-out / --out if present")
    args = ap.parse_args()

    if args.fs_out and (args.base or args.out):
        die("choose either --fs-out or --base/--out, not both")
    if args.base or args.out:
        if not (args.base and args.out):
            die("--base and --out must be used together")
    elif not args.fs_out:
        die("specify --fs-out PATH or --base IMG --out IMG")

    if not args.mkfs.is_file():
        die(f"{args.mkfs}: not found; run 'zig build mkfs user' first")
    if args.inodes < 20 or args.inodes > 60000:
        die("--inodes must be 20..60000")

    files = collect_userland(repo, args.user_dir)
    # Three extra inodes are pre-created for /console, /dev and /dev/null.
    if args.inodes < len(files) + 5:
        die(
            f"--inodes {args.inodes} is too small for {len(files)} files and 3 device nodes "
            f"(need at least {len(files) + 5})"
        )

    if args.fs_out:
        if args.fs_out.exists() and not args.force:
            die(f"{args.fs_out} already exists; pass --force to overwrite")
        blocks = args.blocks if args.blocks is not None else MAX_BLOCKS
        if blocks < 100 or blocks > MAX_BLOCKS:
            die(f"--blocks must be 100..{MAX_BLOCKS}")
        build_fs(args.mkfs, files, args.fs_out, blocks, args.inodes)
        print(
            f"wrote {args.fs_out} ({blocks} KiB blocks = {blocks * BLOCK_SIZE // (1024*1024)} MiB, "
            f"{args.inodes} inodes, {len(files)} files)"
        )
        print("target geometry assumed: MBR partition 2 at LBA 262145, 768 MiB (official Duo image)")
        return

    _, p2_start, p2_sectors = read_mbr(args.base)
    if args.base.stat().st_size < (p2_start + p2_sectors) * SECTOR_SIZE:
        die(f"{args.base}: image is shorter than its partition 2")
    max_part_blocks = p2_sectors // 2
    blocks = args.blocks if args.blocks is not None else min(max_part_blocks, MAX_BLOCKS)
    if blocks < 100 or blocks > MAX_BLOCKS:
        die(f"--blocks must be 100..{MAX_BLOCKS}")
    if blocks > max_part_blocks:
        die(f"--blocks {blocks} exceeds partition 2 capacity ({max_part_blocks} blocks)")

    tmp_parent = args.out.parent if args.out.parent.exists() else Path(".")
    fd, fs_tmp_name = tempfile.mkstemp(prefix=".vela-fs-", dir=str(tmp_parent))
    os.close(fd)
    fs_tmp = Path(fs_tmp_name)
    try:
        build_fs(args.mkfs, files, fs_tmp, blocks, args.inodes)
        patch_base(args.base, args.out, fs_tmp, p2_start, p2_sectors, args.force)
    finally:
        if fs_tmp.exists():
            fs_tmp.unlink()

    print(
        f"wrote {args.out}: p2 at LBA {p2_start} now holds a persistent Vela FS "
        f"({blocks} KiB blocks, {args.inodes} inodes, {len(files)} files)"
    )
    print("MBR and p1 (fip.bin / boot.sd) were not modified; flash this image normally.")


if __name__ == "__main__":
    main()
