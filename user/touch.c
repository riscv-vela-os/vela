#include "include/fcntl.h"
#include "include/types.h"
#include "user/user.h"

int main(int argc, char **argv) {
  int i, fd;
  if (argc < 2) {
    printf("usage: touch file...\n");
    exit(1);
  }
  for (i = 1; i < argc; i++) {
    fd = open(argv[i], O_CREATE | O_RDWR);
    if (fd < 0) {
      printf("touch: cannot create %s\n", argv[i]);
      exit(1);
    }
    close(fd);
  }
  exit(0);
}
