#include "include/types.h"
#include "user/user.h"

int main(int argc, char **argv) {
  unsigned long ticks, secs, mins, hours;
  (void)argc;
  (void)argv;
  ticks = uptime();
  secs = ticks / 100; // 10 ms tick
  mins = secs / 60;
  hours = mins / 60;
  printf("up %lu:%02lu:%02lu (%lu.%02lu s, %lu ticks)\n",
         hours, mins % 60, secs % 60, secs, ticks % 100, ticks);
  exit(0);
}
