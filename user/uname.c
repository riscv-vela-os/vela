#include "include/types.h"
#include "user/user.h"

int main(int argc, char **argv) {
  int i;
  int show_s = 0, show_n = 0, show_r = 0, show_m = 0, show_a = 0;

  if (argc == 1)
    show_s = 1;
  for (i = 1; i < argc; i++) {
    if (strcmp(argv[i], "-a") == 0) show_a = 1;
    else if (strcmp(argv[i], "-s") == 0) show_s = 1;
    else if (strcmp(argv[i], "-n") == 0) show_n = 1;
    else if (strcmp(argv[i], "-r") == 0) show_r = 1;
    else if (strcmp(argv[i], "-m") == 0) show_m = 1;
    else {
      printf("uname: unknown option %s\n", argv[i]);
      exit(1);
    }
  }
  if (show_a) { show_s = show_n = show_r = show_m = 1; }
  int first = 1;
  if (show_s) { printf("xv6-zig"); first = 0; }
  if (show_n) { if (!first) printf(" "); printf("xv6-zig"); first = 0; }
  if (show_r) { if (!first) printf(" "); printf("1.0"); first = 0; }
  if (show_m) { if (!first) printf(" "); printf("riscv64"); first = 0; }
  printf("\n");
  exit(0);
}
