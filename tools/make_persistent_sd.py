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
embedded RAM disk because the kernel validates a Vela superblock before using
the card.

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
BPB = BLOCK_SIZE * 8
MAX_BLOCKS = 786432  # 768 MiB, official p2 size
DEFAULT_INODES = 4096
P2_OFFSET = 446 + 16  # second primary MBR entry


def die(msg: str) -> "None":
    print(f"error: {msg}", file=sys.stderr)
    raise SystemExit(1)


def read_mbr(path: Path) -> tuple[int, int, int]:
    with path.open("rb") as f:
        mbr = f.read(512)
    if len(mbr) < 512 or mbr[510] != 0x55 or mbr[511] != 0xAA:
        die(f"{path}: missing MBR signature")
    off = P2_OFFSET
    ptype = mbr[off + 4]
    start, sectors = struct.unpack_from("<II", mbr, off + 8)
    if ptype == 0 or start == 0 or sectors == 0:
        die(f"{path}: partition 2 is missing")
    return ptype, start, sectors


def validate_superblock(path: Path, blocks: int, inodes: int) -> None:
    if path.stat().st_size != blocks * BLOCK_SIZE:
        die("mkfs produced an unexpected image size")
    with path.open("rb") as f:
        f.seek(BLOCK_SIZE)
        sb = f.read(32)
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


def collect_userland(repo: Path, user_dir: Path) -> list[Path]:
    required = ["_init", "_sh", "_sshd"]
    files: list[Path] = []
    readme = repo / "misc" / "README"
    if not readme.is_file():
        die(f"missing {readme}")
    files.append(readme)

    missing = [name for name in required if not (user_dir / name).is_file()]
    if missing:
        die(f"{user_dir}: missing {', '.join(missing)}; run 'zig build mkfs user' first")

    seen = {"README"}
    for path in sorted(user_dir.iterdir()):
        if not path.is_file() or not path.name.startswith("_"):
            continue
        name = path.name[1:]
        if not name or len(name) > 14:
            die(f"user binary name too long for xv6 DIRSIZ: {path.name}")
        if name in seen:
            die(f"duplicate on-disk file name: {name}")
        seen.add(name)
        files.append(path)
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
        validate_superblock(tmp, blocks, inodes)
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
            dst.flush()
            os.fsync(dst.fileno())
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
    max_part_blocks = p2_sectors // 2
    blocks = args.blocks if args.blocks is not None else min(max_part_blocks, MAX_BLOCKS)
    if blocks < 100 or blocks > MAX_BLOCKS:
        die(f"--blocks must be 100..{MAX_BLOCKS}")
    if blocks > max_part_blocks:
        die(f"--blocks {blocks} exceeds partition 2 capacity ({max_part_blocks} blocks)")

    fd, fs_tmp_name = tempfile.mkstemp(prefix=".vela-fs-", dir=str(args.out.parent if args.out.parent.exists() else "."))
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
