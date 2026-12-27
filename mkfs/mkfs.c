#include <assert.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define stat xv6_stat // avoid clash with host struct stat
#include "include/fs.h"
#include "include/param.h"
#include "include/stat.h"
#include "include/types.h"

#ifndef static_assert
#define static_assert(a, b)                                                    \
  do {                                                                         \
    switch (0)                                                                 \
    case 0:                                                                    \
    case (a):;                                                                 \
  } while (0)
#endif

#define NINODES 200

// Disk layout:
// [ boot block | sb block | log | inode blocks | free bit map | data blocks ]
//
// The default image geometry is the 4 MiB embedded RAM disk (FSSIZE blocks).
// For optional persistent SD-card filesystems, VELA_MKFS_SIZE and
// VELA_MKFS_INODES can override the block count and inode count without
// changing the normal build path.  The upper bound (768 MiB) matches the
// official p2 partition and keeps every bitmap block of one file within a
// single journal transaction (see param.log_size / sdprobe.zig).

int fssize = FSSIZE;
int ninodes = NINODES;
int devtmp = 0;
int nbitmap;
int ninodeblocks;
int nlog = LOGSIZE;
int nmeta;   // Number of meta blocks (boot, sb, nlog, inode, bitmap)
int nblocks; // Number of data blocks

int fsfd;
struct superblock sb;
char zeroes[BSIZE];
uint freeinode = 1;
uint freeblock;

void balloc(int);
uint allocblock(void);
void wsect(uint, void *);
void winode(uint, struct dinode *);
void rinode(uint inum, struct dinode *ip);
void rsect(uint sec, void *buf);
uint ialloc(ushort type);
void iappend(uint inum, void *p, int n);
void add_deventry(uint inum, const char *name, uint target);
uint add_devnode(uint parent, const char *name, ushort major, ushort minor);
uint add_devdir(uint parent, const char *name);
void die(const char *);

// convert to riscv byte order
ushort xshort(ushort x) {
  ushort y;
  uchar *a = (uchar *)&y;
  a[0] = x;
  a[1] = x >> 8;
  return y;
}

uint xint(uint x) {
  uint y;
  uchar *a = (uchar *)&y;
  a[0] = x;
  a[1] = x >> 8;
  a[2] = x >> 16;
  a[3] = x >> 24;
  return y;
}

int main(int argc, char *argv[]) {
  int i, cc, fd;
  uint rootino, inum, off;
  struct dirent de;
  char buf[BSIZE];
  struct dinode din;

  static_assert(sizeof(int) == 4, "Integers must be 4 bytes!");

  if (argc < 2) {
    fprintf(stderr, "Usage: mkfs fs.img files...\n");
    exit(1);
  }

  {
    char *env = getenv("VELA_MKFS_SIZE");
    if (env != 0 && *env != 0)
      fssize = atoi(env);
    env = getenv("VELA_MKFS_INODES");
    if (env != 0 && *env != 0)
      ninodes = atoi(env);
    env = getenv("VELA_MKFS_DEVTMP");
    if (env != 0 && *env != 0)
      devtmp = atoi(env) != 0;
    if (fssize < 100 || fssize > 786432)
      die("invalid VELA_MKFS_SIZE (must be 100..786432 blocks)");
    if (ninodes < 20 || ninodes > 60000)
      die("invalid VELA_MKFS_INODES");
    nbitmap = fssize / BPB + 1;
    ninodeblocks = ninodes / IPB + 1;
  }

  // sizeof(struct dinode) == 68 on 64-bit hosts as well as on riscv64;
  // IPB == 15 with 4 bytes of tail padding per inode block.
  assert(sizeof(struct dinode) == 68);
  assert(IPB == 15);
  assert((BSIZE % sizeof(struct dirent)) == 0);

  fsfd = open(argv[1], O_RDWR | O_CREAT | O_TRUNC, 0666);
  if (fsfd < 0)
    die(argv[1]);

  // 1 fs block = 1 disk sector
  nmeta = 2 + nlog + ninodeblocks + nbitmap;
  if (nmeta + 10 > fssize)
    die("filesystem size too small for metadata");
  nblocks = fssize - nmeta;

  sb.magic = FSMAGIC;
  sb.size = xint(fssize);
  sb.nblocks = xint(nblocks);
  sb.ninodes = xint(ninodes);
  sb.nlog = xint(nlog);
  sb.logstart = xint(2);
  sb.inodestart = xint(2 + nlog);
  sb.bmapstart = xint(2 + nlog + ninodeblocks);

  printf("nmeta %d (boot, super, log blocks %u inode blocks %u, bitmap blocks "
         "%u) blocks %d total %d\n",
         nmeta, nlog, ninodeblocks, nbitmap, nblocks, fssize);

  freeblock = nmeta; // the first free block that we can allocate

  for (i = 0; i < fssize; i++)
    wsect(i, zeroes);

  memset(buf, 0, sizeof(buf));
  memmove(buf, &sb, sizeof(sb));
  wsect(1, buf);

  rootino = ialloc(T_DIR);
  assert(rootino == ROOTINO);

  bzero(&de, sizeof(de));
  de.inum = xshort(rootino);
  strcpy(de.name, ".");
  iappend(rootino, &de, sizeof(de));

  bzero(&de, sizeof(de));
  de.inum = xshort(rootino);
  strcpy(de.name, "..");
  iappend(rootino, &de, sizeof(de));

  for (i = 2; i < argc; i++) {
    char *shortname;
    // Files may be passed with arbitrary directory prefixes (for example
    // Zig build cache paths); the on-disk name is always the basename.
    char *slash = strrchr(argv[i], '/');
    shortname = slash ? slash + 1 : argv[i];

    assert(index(shortname, '/') == 0);

    if ((fd = open(argv[i], 0)) < 0)
      die(argv[i]);

    // Skip leading _ in name when writing to file system.
    // The binaries are named _rm, _cat, etc. to keep the
    // build operating system from trying to execute them
    // in place of system binaries like rm and cat.
    if (shortname[0] == '_')
      shortname += 1;

    assert(strlen(shortname) <= DIRSIZ);

    inum = ialloc(T_FILE);

    bzero(&de, sizeof(de));
    de.inum = xshort(inum);
    strncpy(de.name, shortname, DIRSIZ);
    iappend(rootino, &de, sizeof(de));

    while ((cc = read(fd, buf, sizeof(buf))) > 0)
      iappend(inum, buf, cc);

    close(fd);
  }

  // Optionally pre-create /console, /dev, /dev/null so a persistent root
  // does not need to modify the card on its very first boot.
  if (devtmp) {
    add_devnode(rootino, "console", 1, 0);
    uint devino = add_devdir(rootino, "dev");
    add_devnode(devino, "null", 2, 0);
    // Match mkdir()'s parent link count update.
    rinode(rootino, &din);
    din.nlink = xshort(xint(din.nlink) + 1);
    winode(rootino, &din);
  }

  // fix size of root inode dir
  rinode(rootino, &din);
  off = xint(din.size);
  off = ((off / BSIZE) + 1) * BSIZE;
  din.size = xint(off);
  winode(rootino, &din);

  balloc(freeblock);

  exit(0);
}

void wsect(uint sec, void *buf) {
  if (lseek(fsfd, sec * BSIZE, 0) != sec * BSIZE)
    die("lseek");
  if (write(fsfd, buf, BSIZE) != BSIZE)
    die("write");
}

void winode(uint inum, struct dinode *ip) {
  char buf[BSIZE];
  uint bn;
  struct dinode *dip;

  bn = IBLOCK(inum, sb);
  rsect(bn, buf);
  dip = ((struct dinode *)buf) + (inum % IPB);
  *dip = *ip;
  wsect(bn, buf);
}

void rinode(uint inum, struct dinode *ip) {
  char buf[BSIZE];
  uint bn;
  struct dinode *dip;

  bn = IBLOCK(inum, sb);
  rsect(bn, buf);
  dip = ((struct dinode *)buf) + (inum % IPB);
  *ip = *dip;
}

void rsect(uint sec, void *buf) {
  if (lseek(fsfd, sec * BSIZE, 0) != sec * BSIZE)
    die("lseek");
  if (read(fsfd, buf, BSIZE) != BSIZE)
    die("read");
}

uint allocblock(void) {
  if (freeblock >= (uint)fssize)
    die("mkfs: out of data blocks");
  return freeblock++;
}

uint ialloc(ushort type) {
  if (freeinode >= (uint)ninodes)
    die("mkfs: out of inodes");
  uint inum = freeinode++;
  struct dinode din;

  bzero(&din, sizeof(din));
  din.type = xshort(type);
  din.nlink = xshort(1);
  din.size = xint(0);
  winode(inum, &din);
  return inum;
}

void balloc(int used) {
  uchar buf[BSIZE];
  int base, i, n;

  printf("balloc: first %d blocks have been allocated\n", used);
  for (base = 0; base < used; base += BPB) {
    n = used - base;
    if (n > BPB)
      n = BPB;
    bzero(buf, BSIZE);
    for (i = 0; i < n; i++) {
      buf[i / 8] = buf[i / 8] | (0x1 << (i % 8));
    }
    wsect(sb.bmapstart + base / BPB, buf);
  }
  printf("balloc: write bitmap block at sector %d\n", sb.bmapstart);
}

#define min(a, b) ((a) < (b) ? (a) : (b))

void iappend(uint inum, void *xp, int n) {
  char *p = (char *)xp;
  uint fbn, off, n1;
  struct dinode din;
  char buf[BSIZE];
  uint indirect[NINDIRECT];
  uint indirect2[NINDIRECT];
  uint x;

  rinode(inum, &din);
  off = xint(din.size);
  // printf("append inum %d at off %d sz %d\n", inum, off, n);
  while (n > 0) {
    fbn = off / BSIZE;
    assert(fbn < MAXFILE);
    if (fbn < NDIRECT) {
      if (xint(din.addrs[fbn]) == 0) {
        din.addrs[fbn] = xint(allocblock());
      }
      x = xint(din.addrs[fbn]);
    } else if (fbn < NDIRECT + NINDIRECT) {
      if (xint(din.addrs[NDIRECT]) == 0) {
        din.addrs[NDIRECT] = xint(allocblock());
      }
      rsect(xint(din.addrs[NDIRECT]), (char *)indirect);
      if (indirect[fbn - NDIRECT] == 0) {
        indirect[fbn - NDIRECT] = xint(allocblock());
        wsect(xint(din.addrs[NDIRECT]), (char *)indirect);
      }
      x = xint(indirect[fbn - NDIRECT]);
    } else {
      uint idx = fbn - NDIRECT - NINDIRECT;
      uint outer = idx / NINDIRECT;
      uint inner = idx % NINDIRECT;
      uint root, leaf;

      if (xint(din.addrs[NDIRECT + 1]) == 0) {
        din.addrs[NDIRECT + 1] = xint(allocblock());
      }
      root = xint(din.addrs[NDIRECT + 1]);
      rsect(root, (char *)indirect2);
      if (indirect2[outer] == 0) {
        indirect2[outer] = xint(allocblock());
        wsect(root, (char *)indirect2);
      }
      leaf = xint(indirect2[outer]);
      rsect(leaf, (char *)indirect);
      if (indirect[inner] == 0) {
        indirect[inner] = xint(allocblock());
        wsect(leaf, (char *)indirect);
      }
      x = xint(indirect[inner]);
    }
    n1 = min(n, (fbn + 1) * BSIZE - off);
    rsect(x, buf);
    bcopy(p, buf + off - (fbn * BSIZE), n1);
    wsect(x, buf);
    n -= n1;
    off += n1;
    p += n1;
  }
  din.size = xint(off);
  winode(inum, &din);
}

void add_deventry(uint inum, const char *name, uint target) {
  struct dirent de;
  bzero(&de, sizeof(de));
  de.inum = xshort(target);
  strncpy(de.name, name, DIRSIZ);
  iappend(inum, &de, sizeof(de));
}

uint add_devnode(uint parent, const char *name, ushort major, ushort minor) {
  uint inum = ialloc(T_DEVICE);
  struct dinode din;
  rinode(inum, &din);
  din.major = xshort(major);
  din.minor = xshort(minor);
  winode(inum, &din);
  add_deventry(parent, name, inum);
  return inum;
}

uint add_devdir(uint parent, const char *name) {
  uint inum = ialloc(T_DIR);
  add_deventry(inum, ".", inum);
  add_deventry(inum, "..", parent);
  add_deventry(parent, name, inum);
  return inum;
}

void die(const char *s) {
  perror(s);
  exit(1);
}
