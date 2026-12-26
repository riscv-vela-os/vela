#include "include/types.h"
#include "user/user.h"

int main(int argc, char **argv) {
  struct fsinfo f;
  unsigned long used, avail, pct;
  char *source;
  (void)argc;
  (void)argv;

  if (fsinfo(&f) < 0) {
    printf("df: fsinfo failed\n");
    exit(1);
  }
  used = f.total_blocks - f.free_blocks;
  avail = f.free_blocks;
  pct = f.total_blocks ? (used * 100 + f.total_blocks - 1) / f.total_blocks : 0;
  source = (f.flags & 1) ? "sd0" : "ramfs";
  printf("Filesystem     1K-blocks    Used Available Use%% Mounted on\n");
  printf("%-15s %10lu %7lu %9lu  %lu%% /\n", source,
         f.total_blocks * (f.block_size / 1024), used, avail, pct);
  printf("Inodes:         %10u %7u %9u   (total/used/free)\n",
         f.total_inodes, f.total_inodes - f.free_inodes, f.free_inodes);
  exit(0);
}
