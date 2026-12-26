// Small libc bridge for the native SSH protocol test harness.
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

int host_set_nonblock(int fd) {
  int fl = fcntl(fd, F_GETFL, 0);
  if (fl < 0) return -1;
  return fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

int host_file_open(const char *path, int flags) {
  int f = 0;
  if ((flags & 1) && (flags & 2)) f |= O_RDWR;
  else if (flags & 2) f |= O_WRONLY;
  else f |= O_RDONLY;
  if (flags & 4) f |= O_CREAT;
  if (flags & 8) f |= O_TRUNC;
  if (flags & 16) f |= O_EXCL;
  return open(path, f, 0644);
}
int host_file_read(int fd, void *buf, size_t len) {
  ssize_t n;
  do { n = read(fd, buf, len); } while (n < 0 && errno == EINTR);
  return n < 0 ? -1 : (int)n;
}
int host_file_write(int fd, const void *buf, size_t len) {
  ssize_t n;
  do { n = write(fd, buf, len); } while (n < 0 && errno == EINTR);
  return n < 0 ? -1 : (int)n;
}
long long host_file_seek(int fd, unsigned long long off, int whence) {
  off_t r = lseek(fd, (off_t)off, whence);
  return r < 0 ? -1 : (long long)r;
}
int host_file_fstat(int fd, unsigned long long *size, unsigned int *ino,
                    int *isdir, int *isreg, unsigned int *nlink) {
  struct stat st;
  if (fstat(fd, &st) != 0) return -1;
  *size = (unsigned long long)st.st_size;
  *ino = (unsigned int)st.st_ino;
  *isdir = S_ISDIR(st.st_mode) ? 1 : 0;
  *isreg = S_ISREG(st.st_mode) ? 1 : 0;
  *nlink = (unsigned int)st.st_nlink;
  return 0;
}
int host_file_stat(const char *path, unsigned long long *size, unsigned int *ino,
                   int *isdir, int *isreg, unsigned int *nlink) {
  struct stat st;
  if (stat(path, &st) != 0) return -1;
  *size = (unsigned long long)st.st_size;
  *ino = (unsigned int)st.st_ino;
  *isdir = S_ISDIR(st.st_mode) ? 1 : 0;
  *isreg = S_ISREG(st.st_mode) ? 1 : 0;
  *nlink = (unsigned int)st.st_nlink;
  return 0;
}
int host_file_unlink(const char *path) { return unlink(path); }
int host_file_mkdir(const char *path) { return mkdir(path, 0755); }
int host_file_rmdir(const char *path) { return rmdir(path); }
int host_file_rename(const char *a, const char *b) { return rename(a, b); }

int host_tcp_connect(unsigned char a, unsigned char b, unsigned char c, unsigned char d,
                     unsigned int port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  struct sockaddr_in sa;
  memset(&sa, 0, sizeof sa);
  sa.sin_family = AF_INET;
  sa.sin_port = htons((uint16_t)port);
  uint32_t ip = ((uint32_t)a << 24) | ((uint32_t)b << 16) | ((uint32_t)c << 8) | d;
  sa.sin_addr.s_addr = htonl(ip);
  if (connect(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
    close(fd);
    return -1;
  }
  return fd;
}
int host_tcp_listen(unsigned int port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in sa;
  memset(&sa, 0, sizeof sa);
  sa.sin_family = AF_INET;
  sa.sin_port = htons((uint16_t)port);
  sa.sin_addr.s_addr = htonl(INADDR_ANY);
  if (bind(fd, (struct sockaddr *)&sa, sizeof sa) != 0 || listen(fd, 4) != 0) {
    close(fd);
    return -1;
  }
  return fd;
}
int host_tcp_accept(int fd) {
  for (;;) {
    int c = accept(fd, NULL, NULL);
    if (c < 0 && errno == EINTR) continue;
    return c;
  }
}
void host_tcp_close(int fd) { if (fd >= 0) close(fd); }
void host_tcp_shutdown_write(int fd) { if (fd >= 0) shutdown(fd, SHUT_WR); }
