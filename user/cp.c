#include "include/fcntl.h"
#include "include/types.h"
#include "user/user.h"

static char buf[512];

int main(int argc, char **argv) {
  int src, dst, n;
  if (argc != 3) {
    printf("usage: cp source dest\n");
    exit(1);
  }
  src = open(argv[1], O_RDONLY);
  if (src < 0) {
    printf("cp: cannot open %s\n", argv[1]);
    exit(1);
  }
  dst = open(argv[2], O_CREATE | O_WRONLY | O_TRUNC);
  if (dst < 0) {
    printf("cp: cannot create %s\n", argv[2]);
    close(src);
    exit(1);
  }
  while ((n = read(src, buf, sizeof(buf))) > 0) {
    if (write(dst, buf, n) != n) {
      printf("cp: write error\n");
      close(src);
      close(dst);
      exit(1);
    }
  }
  if (n < 0) {
    printf("cp: read error\n");
    close(src);
    close(dst);
    exit(1);
  }
  close(src);
  close(dst);
  exit(0);
}
