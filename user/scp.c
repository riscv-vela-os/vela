// Legacy SCP protocol implementation (scp -t / scp -f).
//
// Modern OpenSSH scp defaults to the SFTP subsystem, which sshd implements
// directly.  `scp -O` still invokes the historical remote command protocol;
// this binary provides the server side (and can be used inside Vela):
//   scp -t [-r] [-p] [-d] TARGET...   receive files
//   scp -f [-r] [-p] SOURCE...        send files
//
// The SCP wire protocol is a sequence of ack bytes (0 = ok, 1 + message =
// error) and newline-terminated control lines:
//   T<mtime> <usec> <atime> <usec>\n
//   C<mode-octal> <size> <name>\n  followed by <size> data bytes and '\0'
//   D<mode-octal> 0 <name>\n       (recursive directory; terminated by E\n)
//   E\n
// Every control line and completed file is acknowledged by the receiver.
// All names are reduced to single path components and rejected if they
// contain '/', are "." / "..", or exceed the filesystem component limit;
// the directory depth is bounded so a hostile peer cannot exhaust the small
// user stack with recursive D records.

#include "include/fcntl.h"
#include "include/fs.h"
#include "include/stat.h"
#include "include/types.h"
#include "user/user.h"

#define PATH_MAX 128
#define IO_MAX 4096
#define MAX_DEPTH 8

static char line_buf[512];
static char io_buf[IO_MAX];
static int send_preserve = 0;
static int send_recursive_mode = 0;

static void puterr(const char *msg) {
  write(2, msg, strlen(msg));
  write(2, "\n", 1);
}

static int write_all(int fd, const void *data, int len) {
  const char *p = data;
  int done = 0;
  while (done < len) {
    int n = write(fd, p + done, len - done);
    if (n <= 0)
      return -1;
    done += n;
  }
  return 0;
}

static int read_exact(int fd, void *data, int len) {
  char *p = data;
  int done = 0;
  while (done < len) {
    int n = read(fd, p + done, len - done);
    if (n <= 0)
      return -1;
    done += n;
  }
  return 0;
}

static int read_line(int fd, char *buf, int max) {
  int i = 0;
  while (i < max - 1) {
    char c;
    int n = read(fd, &c, 1);
    if (n <= 0)
      return -1;
    buf[i++] = c;
    if (c == '\n')
      break;
  }
  buf[i] = 0;
  if (i == 0 || buf[i - 1] != '\n')
    return -1;
  return i;
}

static int ack_ok(void) {
  char z = 0;
  return write_all(1, &z, 1);
}

static int send_error(const char *msg) {
  char code = 1;
  if (write_all(1, &code, 1) < 0)
    return -1;
  if (write_all(1, "scp: ", 5) < 0 ||
      write_all(1, msg, strlen(msg)) < 0 ||
      write_all(1, "\n", 1) < 0)
    return -1;
  return -1;
}

// Read a one-byte acknowledgement from the remote peer.  On error, read the
// peer's error line and print it locally.
static int response(void) {
  char c;
  if (read_exact(0, &c, 1) < 0)
    return -1;
  if (c == 0)
    return 0;
  char msg[256];
  int i = 0;
  while (i < (int)sizeof(msg) - 1) {
    char ch;
    if (read_exact(0, &ch, 1) < 0)
      break;
    if (ch == '\n')
      break;
    msg[i++] = ch;
  }
  msg[i] = 0;
  if (i > 0) {
    puterr(msg);
  }
  if (c == 2)
    exit(1);
  return -1;
}

static void make_error_line(char *out, int max, const char *msg) {
  int n = 0;
  const char *p = "scp: ";
  while (*p && n < max - 2)
    out[n++] = *p++;
  while (*msg && n < max - 2)
    out[n++] = *msg++;
  out[n++] = '\n';
  out[n] = 0;
}

static int valid_name(const char *name) {
  int n;
  if (name[0] == 0 || strcmp(name, ".") == 0 || strcmp(name, "..") == 0)
    return 0;
  n = strlen(name);
  if (n > DIRSIZ)
    return 0;
  for (int i = 0; i < n; i++) {
    if (name[i] == '/' || name[i] == 0)
      return 0;
  }
  return 1;
}

static int join_path(char *out, int max, const char *dir, const char *name) {
  int dl = strlen(dir);
  int nl = strlen(name);
  int need = dl + (dl > 0 && dir[dl - 1] != '/' ? 1 : 0) + nl;
  if (need >= max)
    return -1;
  memmove(out, dir, dl);
  int off = dl;
  if (dl > 0 && dir[dl - 1] != '/')
    out[off++] = '/';
  memmove(out + off, name, nl);
  out[off + nl] = 0;
  return 0;
}

static int path_is_dir(const char *path) {
  struct stat st;
  if (stat(path, &st) < 0)
    return 0;
  return st.type == T_DIR;
}

// --- sink (receive) -------------------------------------------------------

static void sink(int depth, const char *target) {
  char target_dir = 0;
  if (depth > MAX_DEPTH) {
    puterr("scp: directory nesting too deep");
    exit(1);
  }
  if (path_is_dir(target))
    target_dir = 1;
  if (target_dir) {
    // Fine.
  }

  // Every sink invocation (top-level and each D recursion) announces
  // readiness with a zero-byte acknowledgement.
  if (ack_ok() < 0)
    exit(1);

  for (;;) {
    int n = read_line(0, line_buf, sizeof(line_buf));
    if (n < 0) {
      return; // EOF / connection closed
    }
    // Strip trailing newline.
    if (n > 0 && line_buf[n - 1] == '\n')
      line_buf[n - 1] = 0;

    if (line_buf[0] == 1 || line_buf[0] == 2) {
      puterr(line_buf + 1);
      if (line_buf[0] == 2)
        exit(1);
      return;
    }
    if (line_buf[0] == 'T') {
      if (ack_ok() < 0)
        exit(1);
      continue;
    }
    if (line_buf[0] == 'E') {
      if (ack_ok() < 0)
        exit(1);
      return;
    }
    if (line_buf[0] != 'C' && line_buf[0] != 'D') {
      puterr("scp: protocol error: expected C/D/T/E");
      exit(1);
    }

    char type = line_buf[0];
    char *p = line_buf + 1;
    unsigned int mode = 0;
    int digits = 0;
    while (*p >= '0' && *p <= '7' && digits < 8) {
      mode = (mode << 3) | (unsigned int)(*p - '0');
      p++;
      digits++;
    }
    if (digits == 0 || *p != ' ') {
      puterr("scp: protocol error: bad mode");
      exit(1);
    }
    p++;
    unsigned long long size = 0;
    int sdigits = 0;
    while (*p >= '0' && *p <= '9' && sdigits < 20) {
      size = size * 10 + (unsigned long long)(*p - '0');
      p++;
      sdigits++;
    }
    if (sdigits == 0 || *p != ' ') {
      puterr("scp: protocol error: bad size");
      exit(1);
    }
    p++;
    char *name = p;
    if (!valid_name(name)) {
      char msg[192];
      make_error_line(msg, sizeof(msg), "invalid filename");
      send_error(msg);
      exit(1);
    }
    if (type == 'D' && size != 0) {
      puterr("scp: protocol error: directory size");
      exit(1);
    }
    if (size > 0xffffffffULL) {
      puterr("scp: protocol error: file too large");
      exit(1);
    }

    char np[PATH_MAX];
    if (target_dir) {
      if (join_path(np, sizeof(np), target, name) < 0) {
        char msg[192];
        make_error_line(msg, sizeof(msg), "path too long");
        send_error(msg);
        exit(1);
      }
    } else {
      int tl = strlen(target);
      if (tl == 0 || tl >= PATH_MAX) {
        puterr("scp: protocol error: bad target");
        exit(1);
      }
      memmove(np, target, tl + 1);
    }

    if (type == 'D') {
      char msg[192];
      if (path_is_dir(np)) {
        // Existing directory: descend.
      } else {
        struct stat st;
        if (stat(np, &st) == 0) {
          make_error_line(msg, sizeof(msg), "not a directory");
          send_error(msg);
          exit(1);
        }
        if (mkdir(np) < 0) {
          puterr("scp: mkdir failed");
          exit(1);
        }
      }
      sink(depth + 1, np);
      continue;
    }

    // Regular file: acknowledge header, receive body and trailing NUL.
    if (ack_ok() < 0)
      exit(1);
    int fd = open(np, O_WRONLY | O_CREATE | O_TRUNC);
    if (fd < 0) {
      char msg[192];
      make_error_line(msg, sizeof(msg), "open failed");
      send_error(msg);
      // Drain the body so the stream stays in sync? We cannot know if the
      // peer will stop after the error; exit cleanly to avoid desync.
      exit(1);
    }
    unsigned long long left = size;
    int bad = 0;
    while (left > 0) {
      unsigned int chunk = (left > IO_MAX) ? IO_MAX : (unsigned int)left;
      if (read_exact(0, io_buf, (int)chunk) < 0) {
        bad = 1;
        break;
      }
      if (write_all(fd, io_buf, (int)chunk) < 0) {
        bad = 1;
        // Keep draining remaining data to preserve protocol sync.
      }
      left -= chunk;
    }
    char nul;
    if (!bad) {
      if (read_exact(0, &nul, 1) < 0 || nul != 0)
        bad = 1;
    }
    close(fd);
    if (bad) {
      puterr("scp: transfer failed");
      exit(1);
    }
    if (ack_ok() < 0)
      exit(1);
    (void)mode;
  }
}

// --- source (send) --------------------------------------------------------

static const char *base_name(const char *path) {
  const char *slash = 0;
  for (const char *p = path; *p; p++) {
    if (*p == '/')
      slash = p;
  }
  return slash ? slash + 1 : path;
}

static void send_times(void) {
  const char *t = "T0 0 0 0\n";
  if (write_all(1, t, strlen(t)) < 0 || response() < 0)
    exit(1);
}

static void source(int depth, const char *path) {
  struct stat st;
  if (depth > MAX_DEPTH) {
    puterr("scp: directory nesting too deep");
    exit(1);
  }
  if (stat(path, &st) < 0) {
    char msg[160];
    make_error_line(msg, sizeof(msg), "no such file");
    send_error(msg);
    return;
  }
  if (st.type == T_DIR) {
    if (!send_recursive_mode) {
      char msg[160];
      make_error_line(msg, sizeof(msg), "not a regular file");
      send_error(msg);
      return;
    }
    if (send_preserve)
      send_times();
    char dline[192];
    const char *name = base_name(path);
    if (!valid_name(name)) {
      puterr("scp: invalid directory name");
      exit(1);
    }
    // Header format: D<mode> 0 <name>\n
    int dl = 0;
    const char *pre = "D0755 0 ";
    while (*pre)
      dline[dl++] = *pre++;
    for (const char *q = name; *q; q++)
      dline[dl++] = *q;
    dline[dl++] = '\n';
    dline[dl] = 0;
    if (write_all(1, dline, dl) < 0 || response() < 0)
      exit(1);

    int fd = open(path, O_RDONLY);
    if (fd < 0)
      exit(1);
    struct dirent de;
    while (read(fd, &de, sizeof(de)) == sizeof(de)) {
      if (de.inum == 0)
        continue;
      char ename[DIRSIZ + 1];
      int el = 0;
      while (el < DIRSIZ && de.name[el])
        el++;
      for (int i = 0; i < el; i++)
        ename[i] = de.name[i];
      ename[el] = 0;
      if (ename[0] == 0 || strcmp(ename, ".") == 0 || strcmp(ename, "..") == 0)
        continue;
      if (!valid_name(ename)) {
        puterr("scp: invalid entry name");
        continue;
      }
      char child[PATH_MAX];
      if (join_path(child, sizeof(child), path, ename) < 0) {
        puterr("scp: path too long");
        continue;
      }
      source(depth + 1, child);
    }
    close(fd);
    if (write_all(1, "E\n", 2) < 0 || response() < 0)
      exit(1);
    return;
  }
  if (st.type != T_FILE) {
    char msg[160];
    make_error_line(msg, sizeof(msg), "not a regular file");
    send_error(msg);
    return;
  }
  if (send_preserve)
    send_times();
  const char *name = base_name(path);
  if (!valid_name(name)) {
    puterr("scp: invalid filename");
    exit(1);
  }
  char cline[192];
  int cl = 0;
  // Build C0644 <size> <name>\n with a small integer formatter (no printf
  // dependency needed beyond the existing syscalls).
  const char *pre = "C0644 ";
  while (*pre)
    cline[cl++] = *pre++;
  char num[24];
  int nl = 0;
  unsigned int sz = (unsigned int)st.size;
  if (sz == 0)
    num[nl++] = '0';
  else {
    char tmp[24];
    int tl = 0;
    unsigned int v = sz;
    while (v > 0) {
      tmp[tl++] = '0' + (char)(v % 10);
      v /= 10;
    }
    while (tl > 0)
      num[nl++] = tmp[--tl];
  }
  for (int i = 0; i < nl; i++)
    cline[cl++] = num[i];
  cline[cl++] = ' ';
  for (const char *q = name; *q; q++)
    cline[cl++] = *q;
  cline[cl++] = '\n';
  cline[cl] = 0;
  if (write_all(1, cline, cl) < 0 || response() < 0)
    exit(1);

  int fd = open(path, O_RDONLY);
  if (fd < 0) {
    char msg[160];
    make_error_line(msg, sizeof(msg), "open failed");
    send_error(msg);
    // The receiver already acknowledged our C header and expects data; we
    // cannot send an error cleanly now, so abort the transfer.
    exit(1);
  }
  unsigned int left = sz;
  while (left > 0) {
    unsigned int chunk = left > IO_MAX ? IO_MAX : left;
    if (read_exact(fd, io_buf, (int)chunk) < 0) {
      close(fd);
      puterr("scp: read failed");
      exit(1);
    }
    if (write_all(1, io_buf, (int)chunk) < 0) {
      close(fd);
      exit(1);
    }
    left -= chunk;
  }
  close(fd);
  char z = 0;
  if (write_all(1, &z, 1) < 0 || response() < 0)
    exit(1);
}

int main(int argc, char **argv) {
  int tflag = 0, fflag = 0, dflag = 0;
  int npaths = 0;
  char *paths[32];

  for (int i = 1; i < argc; i++) {
    char *a = argv[i];
    if (a[0] == '-' && a[1] != 0) {
      for (int j = 1; a[j]; j++) {
        switch (a[j]) {
        case 't': tflag = 1; break;
        case 'f': fflag = 1; break;
        case 'r': send_recursive_mode = 1; break;
        case 'p': send_preserve = 1; break;
        case 'd': dflag = 1; break;
        case 'q': case 'v': case 'T': break;
        case 'O': break;
        default:
          puterr("scp: unsupported option");
          exit(1);
        }
      }
    } else {
      if (npaths >= (int)(sizeof(paths) / sizeof(paths[0]))) {
        puterr("scp: too many paths");
        exit(1);
      }
      paths[npaths++] = a;
    }
  }
  if (tflag == fflag) {
    puterr("scp: must specify exactly one of -t or -f");
    exit(1);
  }
  if (npaths == 0) {
    puterr("scp: missing path");
    exit(1);
  }
  if (npaths > 1)
    dflag = 1;

  if (tflag) {
    if (npaths != 1) {
      puterr("scp: sink expects one target");
      exit(1);
    }
    if (dflag && !path_is_dir(paths[0])) {
      puterr("scp: target is not a directory");
      exit(1);
    }
    sink(0, paths[0]);
    exit(0);
  }

  // fflag: wait for the sink's initial acknowledgement before sending.
  if (response() < 0)
    exit(1);
  for (int i = 0; i < npaths; i++)
    source(0, paths[i]);
  exit(0);
}
