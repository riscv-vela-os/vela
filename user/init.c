// init: The initial user-level program

#include "include/fcntl.h"
#include "include/file.h"
#include "include/stat.h"
#include "include/types.h"
#include "user/user.h"

char *sh_argv[] = {"sh", 0};
char *sshd_argv[] = {"sshd", 0};

static int start_sshd(void) {
  int pid = fork();
  if (pid == 0) {
    exec("sshd", sshd_argv);
    printf("init: exec sshd failed\n");
    exit(1);
  }
  if (pid < 0)
    printf("init: fork sshd failed\n");
  return pid;
}

int main(void) {
  int pid, wpid, sshd_pid;

  if (open("console", O_RDWR) < 0) {
    mknod("console", CONSOLE, 0);
    open("console", O_RDWR);
  }
  dup(0); // stdout
  dup(0); // stderr

  // Expose /dev/null as major 2 (convenience for shell redirections/tools).
  mkdir("dev");
  mknod("dev/null", 2, 0);

  sshd_pid = start_sshd();

  for (;;) {
    printf("init: starting sh\n");
    pid = fork();
    if (pid < 0) {
      printf("init: fork failed\n");
      exit(1);
    }
    if (pid == 0) {
      exec("sh", sh_argv);
      printf("init: exec sh failed\n");
      exit(1);
    }

    for (;;) {
      // wait() returns when any child exits.  Restart the interactive shell
      // when it exits; restart sshd if it ever dies; silently reap orphaned
      // grandchildren that were re-parented to init.
      wpid = wait((int *)0);
      if (wpid == pid) {
        break; // shell exited; restart it
      } else if (wpid == sshd_pid) {
        printf("init: restarting sshd\n");
        // Expose /dev/null as major 2 (convenience for shell redirections/tools).
  mkdir("dev");
  mknod("dev/null", 2, 0);

  sshd_pid = start_sshd();
      } else if (wpid < 0) {
        // No children at all (should not happen while sh runs): restart loop.
        break;
      }
    }
  }
}
