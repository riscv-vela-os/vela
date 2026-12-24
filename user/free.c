#include "include/types.h"
#include "user/user.h"

int main(int argc, char **argv) {
  struct meminfo m;
  unsigned long used;
  (void)argc;
  (void)argv;

  if (meminfo(&m) < 0) {
    printf("free: meminfo failed\n");
    exit(1);
  }
  used = m.total_pages - m.free_pages;
  printf("              total        used        free\n");
  printf("Mem:    %10luK %10luK %10luK\n", m.total_pages * 4,
         used * 4, m.free_pages * 4);
  printf("Pages:  %10lu %10lu %10lu   (4 KiB pages)\n",
         m.total_pages, used, m.free_pages);
  printf("Procs:  %10u   CPUs: %u   Tick: %lu ms\n",
         m.nproc, m.ncpu, (unsigned long)10);
  exit(0);
}
