#include "include/types.h"
#include "user/user.h"

static char *state_name(int s) {
  switch (s) {
  case PS_SLEEPING: return "SLEEP";
  case PS_RUNNABLE: return "READY";
  case PS_RUNNING:  return "RUN";
  case PS_ZOMBIE:   return "ZOMBIE";
  case PS_USED:     return "USED";
  default:          return "UNUSED";
  }
}

int main(int argc, char **argv) {
  struct procinfo p[64];
  int n, i;
  (void)argc;
  (void)argv;

  printf("  PID  PPID STATE     VSZ(KB)  CPU  COMMAND\n");
  n = procinfo(p, 64);
  if (n < 0) {
    printf("ps: procinfo failed\n");
    exit(1);
  }
  if (n > 64)
    n = 64;
  for (i = 0; i < n; i++) {
    int kb = (int)((p[i].size + 1023) / 1024);
    int cs = (int)(p[i].cpu_ticks % 100);
    int sec = (int)(p[i].cpu_ticks / 100);
    printf("%5d %5d %-8s %8d %3d.%02d %s\n", p[i].pid, p[i].ppid,
           state_name(p[i].state), kb, sec, cs, p[i].name);
  }
  exit(0);
}
