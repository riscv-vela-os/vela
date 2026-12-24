#include "include/types.h"
#include "user/user.h"

int main(int argc, char **argv) {
  int i, total = 0;
  if (argc < 2) {
    printf("usage: sleep seconds...\n");
    exit(1);
  }
  for (i = 1; i < argc; i++) {
    int v = atoi(argv[i]);
    if (v < 0) {
      printf("sleep: invalid number %s\n", argv[i]);
      exit(1);
    }
    total += v;
  }
  // One kernel tick is 10 ms.
  if (total > 0)
    sleep(total * 100);
  exit(0);
}
