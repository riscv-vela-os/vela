// top: periodic process/memory overview for xv6-zig.
// Usage: top [-n count]   (count=0 refreshes until killed; default 5)
#include "include/types.h"
#include "user/user.h"

#define MAXPROC 64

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

static void fmt_uptime(unsigned long ticks, char *out) {
  unsigned long secs = ticks / 100;
  unsigned long h = secs / 3600;
  unsigned long m = (secs / 60) % 60;
  unsigned long s = secs % 60;
  int i = 0;
  char tmp[12];
  int n = 0;
  // hours (no leading zero)
  if (h == 0) {
    out[i++] = '0';
  } else {
    while (h > 0) { tmp[n++] = '0' + (h % 10); h /= 10; }
    while (n > 0) out[i++] = tmp[--n];
  }
  out[i++] = ':';
  out[i++] = '0' + (m / 10);
  out[i++] = '0' + (m % 10);
  out[i++] = ':';
  out[i++] = '0' + (s / 10);
  out[i++] = '0' + (s % 10);
  out[i] = 0;
}

static int find_prev(struct procinfo *prev, int nprev, int pid) {
  int i;
  for (i = 0; i < nprev; i++)
    if (prev[i].pid == pid)
      return i;
  return -1;
}

int main(int argc, char **argv) {
  int count = 5;
  int argi = 1;

  if (argi < argc && strcmp(argv[argi], "-n") == 0) {
    if (argi + 1 >= argc) {
      printf("usage: top [-n count]\n");
      exit(1);
    }
    count = atoi(argv[argi + 1]);
    if (count < 0) count = 0;
    argi += 2;
  } else if (argi < argc) {
    printf("usage: top [-n count]\n");
    exit(1);
  }

  struct procinfo prev[MAXPROC];
  int nprev = 0;
  unsigned long prev_uptime = 0;
  int frame = 0;

  for (;;) {
    struct procinfo cur[MAXPROC];
    int ncur, i, j;
    struct meminfo mem;
    unsigned long now = uptime();
    unsigned long dt = now > prev_uptime ? now - prev_uptime : 1;
    unsigned long total_cpu = 0;
    unsigned long busy_x10 = 0;
    unsigned long busy_all = 0;
    int nshown;
    char upbuf[24];

    if (meminfo(&mem) < 0) {
      printf("top: meminfo failed\n");
      exit(1);
    }
    ncur = procinfo(cur, MAXPROC);
    if (ncur < 0) {
      printf("top: procinfo failed\n");
      exit(1);
    }
    if (ncur > MAXPROC) ncur = MAXPROC;

    // Per-process CPU% (in tenths of a percent of one CPU) during this interval.
    for (i = 0; i < ncur; i++) {
      int pi = (frame == 0) ? -1 : find_prev(prev, nprev, cur[i].pid);
      unsigned long before = (pi >= 0) ? prev[pi].cpu_ticks : cur[i].cpu_ticks;
      unsigned long delta = cur[i].cpu_ticks >= before ? cur[i].cpu_ticks - before : 0;
      if (frame == 0) {
        // First frame: average since boot (approximately; scale by ncpu later).
        busy_x10 = 0;
      } else {
        busy_x10 = (delta * 1000) / dt;
      }
      // Stash percentage tenths in pad (reuse unused field).
      cur[i].pad = (int)busy_x10;
      total_cpu += delta;
      j = i;
      (void)j;
    }

    // Sort by CPU% (pad) descending, then PID ascending.
    for (i = 0; i < ncur; i++) {
      for (j = i + 1; j < ncur; j++) {
        if (cur[j].pad > cur[i].pad ||
            (cur[j].pad == cur[i].pad && cur[j].pid < cur[i].pid)) {
          struct procinfo t = cur[i];
          cur[i] = cur[j];
          cur[j] = t;
        }
      }
    }

    if (frame == 0) {
      unsigned long cap = now * (mem.ncpu ? mem.ncpu : 1);
      for (i = 0; i < ncur; i++) total_cpu += 0;
      // Sum all cpu_ticks for a since-boot aggregate.
      busy_all = 0;
      for (i = 0; i < ncur; i++) busy_all += cur[i].cpu_ticks;
      busy_x10 = cap ? (busy_all * 1000) / cap : 0;
    } else {
      unsigned long cap = dt * (mem.ncpu ? mem.ncpu : 1);
      busy_all = total_cpu;
      busy_x10 = cap ? (busy_all * 1000) / cap : 0;
    }
    if (busy_x10 > (unsigned long)(mem.ncpu ? mem.ncpu : 1) * 1000)
      busy_x10 = (unsigned long)(mem.ncpu ? mem.ncpu : 1) * 1000;

    fmt_uptime(now, upbuf);
    nshown = ncur < 16 ? ncur : 16;

    write(1, "\033[H\033[2J", 7);
    printf("xv6-zig top - up %s, %u CPU%s, %u process%s, tick 10 ms\n",
           upbuf, mem.ncpu, mem.ncpu == 1 ? "" : "s", mem.nproc, mem.nproc == 1 ? "" : "es");
    printf("Mem: %luK total, %luK used, %luK free (%lu pages)\n",
           mem.total_pages * 4, (mem.total_pages - mem.free_pages) * 4,
           mem.free_pages * 4, mem.free_pages);
    printf("CPU: %lu.%lu%% busy (all CPUs)\n\n", busy_x10 / 10, busy_x10 % 10);
    printf("  PID  PPID STATE     CPU%%   TIME+  MEM(K) COMMAND\n");
    for (i = 0; i < nshown; i++) {
      unsigned long cs = cur[i].cpu_ticks % 100;
      unsigned long sec = cur[i].cpu_ticks / 100;
      if (frame == 0)
        cur[i].pad = 0;
      printf("%5d %5d %-7s %4d.%d %3lu:%02lu.%02lu %6d %s\n",
             cur[i].pid, cur[i].ppid, state_name(cur[i].state),
             cur[i].pad / 10, cur[i].pad % 10,
             sec / 60, sec % 60, cs,
             (int)((cur[i].size + 1023) / 1024), cur[i].name);
    }
    if (ncur > nshown)
      printf("... %d more processes\n", ncur - nshown);

    for (i = 0; i < ncur; i++) prev[i] = cur[i];
    nprev = ncur;
    prev_uptime = now;
    frame++;
    if (count != 0 && frame >= count)
      break;
    sleep(100); // 1 s (100 ticks of 10 ms)
  }
  exit(0);
}
