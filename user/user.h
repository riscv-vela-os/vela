#include "include/types.h"

struct stat;

// system calls
int fork(void);
int exit(int) __attribute__((noreturn));
int wait(int *);
int pipe(int *);
int write(int, const void *, int);
int read(int, void *, int);
int close(int);
int kill(int);
int exec(const char *, char **);
int open(const char *, int);
int mknod(const char *, short, short);
int unlink(const char *);
int fstat(int fd, struct stat *);
int link(const char *, const char *);
int mkdir(const char *);
int chdir(const char *);
int dup(int);
int getpid(void);
char *sbrk(int);
int sleep(int);
int uptime(void);
int socket(int, int, int);
int bind(int, unsigned short);
int listen(int, int);
int accept(int);
struct pollfd {
  int fd;
  unsigned short events;
  unsigned short revents;
};
int poll(struct pollfd *, int, int);

// system information (see kernel/sys/sysinfo.zig)
struct meminfo {
  unsigned long total_pages;
  unsigned long free_pages;
  unsigned long uptime_ticks;
  unsigned int ncpu;
  unsigned int nproc;
  unsigned int pad;
};
struct procinfo {
  int pid;
  int ppid;
  int state;
  int pad;
  unsigned long size;
  unsigned long cpu_ticks;
  char name[16];
};
struct fsinfo {
  unsigned long total_blocks;
  unsigned long free_blocks;
  unsigned long block_size;
  unsigned int total_inodes;
  unsigned int free_inodes;
  unsigned int flags; /* bit 0: persistent SD root, 0: RAM disk */
};
#define PS_UNUSED 0
#define PS_USED 1
#define PS_SLEEPING 2
#define PS_RUNNABLE 3
#define PS_RUNNING 4
#define PS_ZOMBIE 5
int meminfo(struct meminfo *);
int procinfo(struct procinfo *, int max);
int fsinfo(struct fsinfo *);
int pty(int *fds);
int ioctl(int fd, unsigned int request, void *arg);
int connect(int fd, unsigned int ip, unsigned short port);
int rename(const char *oldpath, const char *newpath);
int lseek(int fd, int offset, int whence);
int shutdown(int fd, int how);

// ulib.c
int stat(const char *, struct stat *);
char *strcpy(char *, const char *);
void *memmove(void *, const void *, int);
char *strchr(const char *, char c);
int strcmp(const char *, const char *);
void fprintf(int, const char *, ...) __attribute__((format(printf, 2, 3)));
void printf(const char *, ...) __attribute__((format(printf, 1, 2)));
char *gets(char *, int max);
uint strlen(const char *);
void *memset(void *, int, uint);
int atoi(const char *);
int memcmp(const void *, const void *, uint);
void *memcpy(void *, const void *, uint);

// umalloc.c
void *malloc(uint);
void free(void *);
