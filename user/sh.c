// Vela interactive shell.
//
// Bash-style line editing over a PTY (raw mode + ANSI cursor control), a
// small POSIX-like parser (quotes, escapes, $VAR/${VAR}/$?/$$ expansion,
// &&/||/;/|/&, redirections including 2> and 2>&1), pipelines, subshells,
// background jobs, history (history expansion !! / !N), tab completion,
// aliases and shell builtins.  On the serial console and for `sh -c` the
// terminal stays in canonical mode and input is read a line at a time.

#include "include/fcntl.h"
#include "include/fs.h"
#include "include/stat.h"
#include "include/tty.h"
#include "include/types.h"
#include "user/user.h"

#define LINE_MAX 512
#define HIST_MAX 32
#define MAX_TOKENS 160
#define MAX_ARGS 32
#define MAX_REDS 8
#define MAX_VARS 32
#define MAX_ALIASES 16
#define MAX_DEPTH 12
#define MAX_MATCHES 48
#define MATCH_MAX 128
#define ARENA_SIZE 32768

// ---------------------------------------------------------------------------
// Static buffers (the user stack is intentionally tiny: 3 pages)
// ---------------------------------------------------------------------------

static char cwd[128] = "/";
static char prev_cwd[128] = "/";
static char line_buf[LINE_MAX];
static char prompt_buf[200];
static char exp_buf[LINE_MAX];
static char hist_storage[HIST_MAX][LINE_MAX];
static int hist_count = 0;
static int last_status = 0;
static int shell_pid_val = 0;

static unsigned char arena[ARENA_SIZE];
static int arena_used = 0;

struct Var {
  char name[24];
  char value[128];
  unsigned char used;
  unsigned char exported;
};
static struct Var vars[MAX_VARS];

struct Alias {
  char name[24];
  char value[LINE_MAX];
  unsigned char used;
};
static struct Alias aliases[MAX_ALIASES];

// Terminal state
static int have_tty = 0;
static int tty_raw_active = 0;
static struct vela_termios orig_termios;
static int tty_cols = 80;

// Completion state
static char comp_matches[MAX_MATCHES][MATCH_MAX];
static int comp_count = 0;

// ---------------------------------------------------------------------------
// Small utilities
// ---------------------------------------------------------------------------

static int str_len(const char *s) {
  int n = 0;
  while (s[n])
    n++;
  return n;
}

static void str_copy(char *dst, const char *src, int max) {
  int i = 0;
  if (max <= 0)
    return;
  while (src[i] && i < max - 1) {
    dst[i] = src[i];
    i++;
  }
  dst[i] = 0;
}

static int str_eq(const char *a, const char *b) {
  while (*a && *a == *b) {
    a++;
    b++;
  }
  return *a == 0 && *b == 0;
}

static int is_space_ch(char c) {
  return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

static int is_meta_ch(char c) {
  return c == ';' || c == '&' || c == '|' || c == '<' || c == '>' ||
         c == '(' || c == ')';
}

static int is_digit_ch(char c) {
  return c >= '0' && c <= '9';
}

static int is_alpha_ch(char c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
}

static int is_alnum_ch(char c) {
  return is_alpha_ch(c) || is_digit_ch(c);
}

static void out_str(int fd, const char *s) {
  write(fd, s, str_len(s));
}

static void out_nl_err(const char *msg) {
  out_str(2, "sh: ");
  out_str(2, msg);
  out_str(2, "\n");
}

static int parse_int(const char *s, int *ok) {
  int n = 0;
  int any = 0;
  int neg = 0;
  if (*s == '-') {
    neg = 1;
    s++;
  }
  while (is_digit_ch(*s)) {
    n = n * 10 + (*s - '0');
    any = 1;
    s++;
  }
  if (*s != 0 || !any) {
    *ok = 0;
    return 0;
  }
  *ok = 1;
  return neg ? -n : n;
}

// ---------------------------------------------------------------------------
// Path normalization (handles ., .., repeated /)
// ---------------------------------------------------------------------------

static void path_resolve(const char *base, const char *path, char *out, int outmax) {
  char work[256];
  int n = 0, i = 0, j, olen = 0;

  if (path[0] == '/') {
    str_copy(work, path, sizeof(work));
  } else {
    j = 0;
    while (base[j] && n < (int)sizeof(work) - 2)
      work[n++] = base[j++];
    if (n == 0 || work[n - 1] != '/')
      work[n++] = '/';
    i = 0;
    while (path[i] && n < (int)sizeof(work) - 1)
      work[n++] = path[i++];
    work[n] = 0;
  }

  if (outmax > 1) {
    out[0] = '/';
    out[1] = 0;
    olen = 1;
  }
  i = 0;
  while (work[i]) {
    while (work[i] == '/')
      i++;
    if (!work[i])
      break;
    int start = i;
    while (work[i] && work[i] != '/')
      i++;
    int clen = i - start;
    if (clen == 1 && work[start] == '.')
      continue;
    if (clen == 2 && work[start] == '.' && work[start + 1] == '.') {
      if (olen > 1) {
        olen--;
        while (olen > 1 && out[olen - 1] != '/')
          olen--;
        if (olen > 1)
          olen--;
        out[olen] = 0;
      }
      continue;
    }
    if (olen > 1 && out[olen - 1] != '/' && olen < outmax - 1)
      out[olen++] = '/';
    for (j = 0; j < clen && olen < outmax - 1; j++)
      out[olen++] = work[start + j];
    out[olen] = 0;
  }
  if (olen == 0 && outmax > 1) {
    out[0] = '/';
    out[1] = 0;
  }
}

// ---------------------------------------------------------------------------
// Variables and aliases
// ---------------------------------------------------------------------------

static struct Var *var_find(const char *name) {
  for (int i = 0; i < MAX_VARS; i++) {
    if (vars[i].used && str_eq(vars[i].name, name))
      return &vars[i];
  }
  return 0;
}

static struct Var *var_set(const char *name, const char *value, int exported) {
  struct Var *v = var_find(name);
  if (!v) {
    for (int i = 0; i < MAX_VARS; i++) {
      if (!vars[i].used) {
        v = &vars[i];
        break;
      }
    }
    if (!v)
      return 0;
    v->used = 1;
    v->exported = 0;
    str_copy(v->name, name, sizeof(v->name));
  }
  str_copy(v->value, value, sizeof(v->value));
  if (exported)
    v->exported = 1;
  return v;
}

static int valid_var_name(const char *s) {
  if (!is_alpha_ch(*s))
    return 0;
  s++;
  while (*s) {
    if (!is_alnum_ch(*s))
      return 0;
    s++;
  }
  return 1;
}

static const char *var_get(const char *name) {
  struct Var *v = var_find(name);
  return v ? v->value : "";
}

static struct Alias *alias_find(const char *name) {
  for (int i = 0; i < MAX_ALIASES; i++) {
    if (aliases[i].used && str_eq(aliases[i].name, name))
      return &aliases[i];
  }
  return 0;
}

static void init_vars(void) {
  memset(vars, 0, sizeof(vars));
  memset(aliases, 0, sizeof(aliases));
  var_set("HOME", "/", 1);
  var_set("PATH", "/", 1);
  var_set("USER", "root", 1);
  var_set("SHELL", "/sh", 1);
  var_set("PWD", "/", 1);
}

// Expand aliases at command positions.  Operates on line_buf, bounded.
static int alias_expand_line(void) {
  for (int iter = 0; iter < 12; iter++) {
    int n = str_len(line_buf);
    int at_cmd = 1;
    int i = 0;
    int replaced = 0;
    while (i < n) {
      char ch = line_buf[i];
      if (ch == '\'') {
        i++;
        while (i < n && line_buf[i] != '\'')
          i++;
        if (i < n)
          i++;
        at_cmd = 0;
        continue;
      }
      if (ch == '"') {
        i++;
        while (i < n && line_buf[i] != '"') {
          if (line_buf[i] == '\\' && i + 1 < n)
            i += 2;
          else
            i++;
        }
        if (i < n)
          i++;
        at_cmd = 0;
        continue;
      }
      if (ch == '\\' && i + 1 < n) {
        i += 2;
        at_cmd = 0;
        continue;
      }
      if (is_space_ch(ch)) {
        i++;
        continue;
      }
      if (ch == ';' || ch == '&' || ch == '|' || ch == '(') {
        at_cmd = 1;
        if (i + 1 < n && (line_buf[i + 1] == ch || line_buf[i + 1] == '&'))
          i += 2;
        else if (ch == '&' && i + 1 < n && line_buf[i + 1] == '>')
          i += 2;
        else
          i++;
        continue;
      }
      if (ch == ')' || ch == '<' || ch == '>') {
        at_cmd = 0;
        i++;
        continue;
      }
      if (!at_cmd) {
        i++;
        continue;
      }
      // At a command word: collect a plain alias name candidate.
      int start = i;
      if (is_digit_ch(ch)) {
        // Possibly IO_NUMBER before a redirection; not an alias command.
        while (i < n && is_digit_ch(line_buf[i]))
          i++;
        if (i < n && (line_buf[i] == '<' || line_buf[i] == '>')) {
          at_cmd = 1;
          continue;
        }
        i = start;
      }
      if (!is_alnum_ch(ch) && ch != '-' && ch != '_' && ch != '.') {
        i++;
        at_cmd = 0;
        continue;
      }
      int end = i;
      while (end < n && line_buf[end] && !is_space_ch(line_buf[end]) &&
             !is_meta_ch(line_buf[end]) && line_buf[end] != '\'' &&
             line_buf[end] != '"' && line_buf[end] != '\\')
        end++;
      char name[24];
      int nl = end - start;
      if (nl <= 0 || nl >= (int)sizeof(name)) {
        at_cmd = 0;
        i = end > i ? end : i + 1;
        continue;
      }
      for (int k = 0; k < nl; k++)
        name[k] = line_buf[start + k];
      name[nl] = 0;
      struct Alias *al = alias_find(name);
      if (al) {
        int vlen = str_len(al->value);
        int rest = n - end;
        if (vlen + rest >= LINE_MAX - 1) {
          out_nl_err("alias expansion too long");
          return -1;
        }
        memmove(line_buf + start + vlen, line_buf + end, rest + 1);
        memmove(line_buf + start, al->value, vlen);
        line_buf[vlen + rest + start] = 0;
        replaced = 1;
        break;
      }
      at_cmd = 0;
      i = end;
    }
    if (!replaced)
      break;
  }
  return 0;
}

// ---------------------------------------------------------------------------
// History
// ---------------------------------------------------------------------------

static void history_add(const char *line) {
  int n = str_len(line);
  while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r'))
    n--;
  if (n == 0)
    return;
  if (n >= LINE_MAX)
    n = LINE_MAX - 1;
  if (hist_count == HIST_MAX) {
    for (int i = 1; i < HIST_MAX; i++)
      str_copy(hist_storage[i - 1], hist_storage[i], LINE_MAX);
    hist_count = HIST_MAX - 1;
  }
  for (int i = 0; i < n; i++)
    hist_storage[hist_count][i] = line[i];
  hist_storage[hist_count][n] = 0;
  hist_count++;
}

static void print_history(void) {
  for (int i = 0; i < hist_count; i++) {
    char num[16];
    int v = i + 1;
    int p = 0;
    char tmp[16];
    int tl = 0;
    if (v == 0)
      tmp[tl++] = '0';
    while (v > 0) {
      tmp[tl++] = '0' + (char)(v % 10);
      v /= 10;
    }
    while (tl > 0)
      num[p++] = tmp[--tl];
    num[p] = 0;
    // Right-align in three columns, matching the historical shell output.
    for (int k = p; k < 3; k++)
      write(1, " ", 1);
    write(1, num, p);
    write(1, "  ", 2);
    write(1, hist_storage[i], str_len(hist_storage[i]));
    write(1, "\n", 1);
  }
}

// Returns 1 if expanded, 0 if not applicable, -1 on history error.
static int history_expand(void) {
  char *p = line_buf;
  while (*p == ' ' || *p == '\t')
    p++;
  if (p[0] != '!')
    return 0;
  if (p[1] == '!') {
    if (hist_count == 0) {
      out_nl_err("!!: event not found");
      return -1;
    }
    char rest[LINE_MAX];
    str_copy(rest, p + 2, sizeof(rest));
    int hl = str_len(hist_storage[hist_count - 1]);
    if (hl + str_len(rest) >= LINE_MAX - 1) {
      out_nl_err("history expansion too long");
      return -1;
    }
    int off = (int)(p - line_buf);
    memmove(line_buf + off, hist_storage[hist_count - 1], hl);
    memmove(line_buf + off + hl, rest, str_len(rest) + 1);
    return 1;
  }
  if (is_digit_ch(p[1])) {
    int idx = 0;
    char *q = p + 1;
    while (is_digit_ch(*q)) {
      idx = idx * 10 + (*q - '0');
      if (idx > 100000)
        break;
      q++;
    }
    if (idx < 1 || idx > hist_count) {
      out_nl_err("history: event not found");
      return -1;
    }
    char rest[LINE_MAX];
    str_copy(rest, q, sizeof(rest));
    int hl = str_len(hist_storage[idx - 1]);
    if (hl + str_len(rest) >= LINE_MAX - 1) {
      out_nl_err("history expansion too long");
      return -1;
    }
    int off = (int)(p - line_buf);
    memmove(line_buf + off, hist_storage[idx - 1], hl);
    memmove(line_buf + off + hl, rest, str_len(rest) + 1);
    return 1;
  }
  return 0;
}

// ---------------------------------------------------------------------------
// Terminal helpers
// ---------------------------------------------------------------------------

static void build_prompt(char *buf, int max) {
  const char *prefix = "root@vela:";
  const char *suffix = "# ";
  int n = 0;
  int i = 0;
  while (prefix[i] && n < max - 1)
    buf[n++] = prefix[i++];
  i = 0;
  while (cwd[i] && n < max - 1)
    buf[n++] = cwd[i++];
  i = 0;
  while (suffix[i] && n < max - 1)
    buf[n++] = suffix[i++];
  buf[n] = 0;
}

static void print_prompt(void) {
  build_prompt(prompt_buf, sizeof(prompt_buf));
  out_str(2, prompt_buf);
}

static void tty_enter_raw(void) {
  if (!have_tty)
    return;
  struct vela_termios t = orig_termios;
  t.c_lflag &= ~(ICANON | ECHO | ISIG);
  ioctl(0, TCSETS, &t);
  tty_raw_active = 1;
}

static void tty_restore_mode(void) {
  if (!have_tty)
    return;
  ioctl(0, TCSETS, &orig_termios);
  tty_raw_active = 0;
}

static void tty_set_fg(int pid) {
  if (!have_tty)
    return;
  int p = pid;
  ioctl(0, TIOCSPGRP, &p);
}

static int is_main_shell(void) {
  return getpid() == shell_pid_val;
}

static void tty_before_child(int child_pid) {
  if (!have_tty)
    return;
  if (is_main_shell() && tty_raw_active)
    tty_restore_mode();
  if (child_pid > 0)
    tty_set_fg(child_pid);
}

static void tty_after_child(void) {
  if (!have_tty)
    return;
  if (is_main_shell() && !tty_raw_active)
    tty_enter_raw();
}

// ---------------------------------------------------------------------------
// Line editor (PTY raw mode)
// ---------------------------------------------------------------------------

static void line_redraw(int len, int cursor) {
  write(2, "\r", 1);
  print_prompt();
  if (len > 0)
    write(2, line_buf, len);
  write(2, "\033[K", 3);
  int back = len - cursor;
  if (back > 0) {
    char seq[24];
    seq[0] = 27;
    seq[1] = '[';
    int p = 2;
    char tmp[12];
    int tl = 0;
    int v = back;
    while (v > 0) {
      tmp[tl++] = '0' + (char)(v % 10);
      v /= 10;
    }
    while (tl > 0)
      seq[p++] = tmp[--tl];
    seq[p++] = 'D';
    write(2, seq, p);
  }
}

static void delete_range(int *len, int *cursor, int from, int to) {
  if (from < 0)
    from = 0;
  if (to > *len)
    to = *len;
  if (from >= to)
    return;
  memmove(line_buf + from, line_buf + to, *len - to);
  *len -= to - from;
  *cursor -= to - from;
  line_buf[*len] = 0;
}

static int utf8_prev(int len, int pos) {
  if (pos <= 0)
    return 0;
  pos--;
  while (pos > 0 && ((unsigned char)line_buf[pos] & 0xc0) == 0x80)
    pos--;
  if (pos < 0 || pos >= len)
    return 0;
  return pos;
}

static int utf8_next(int len, int pos) {
  if (pos >= len)
    return len;
  pos++;
  while (pos < len && ((unsigned char)line_buf[pos] & 0xc0) == 0x80)
    pos++;
  return pos;
}

// --- tab completion --------------------------------------------------------

static void comp_reset(void) {
  comp_count = 0;
}

static void comp_add(const char *s) {
  if (comp_count >= MAX_MATCHES)
    return;
  int n = str_len(s);
  if (n >= MATCH_MAX)
    return;
  for (int i = 0; i < comp_count; i++) {
    if (str_eq(comp_matches[i], s))
      return;
  }
  str_copy(comp_matches[comp_count], s, MATCH_MAX);
  comp_count++;
}

static void comp_scan_dir(const char *dirpath, const char *prefix, const char *display_dir) {
  int fd = open(dirpath, O_RDONLY);
  if (fd < 0)
    return;
  struct dirent de;
  int plen = str_len(prefix);
  while (read(fd, &de, sizeof(de)) == sizeof(de)) {
    if (de.inum == 0)
      continue;
    char name[DIRSIZ + 1];
    int n = 0;
    while (n < DIRSIZ && de.name[n])
      n++;
    if (n == 0)
      continue;
    for (int i = 0; i < n; i++)
      name[i] = de.name[i];
    name[n] = 0;
    if (name[0] == '.' && prefix[0] != '.')
      continue;
    // Prefix check
    int match = 1;
    for (int i = 0; i < plen; i++) {
      if (name[i] == 0 || name[i] != prefix[i]) {
        match = 0;
        break;
      }
    }
    if (!match)
      continue;
    // Build full path to stat
    char full[256];
    int dl = str_len(dirpath);
    if (dl == 1 && dirpath[0] == '/') {
      full[0] = '/';
      str_copy(full + 1, name, sizeof(full) - 1);
    } else {
      str_copy(full, dirpath, sizeof(full));
      int fl = str_len(full);
      if (fl + 1 + n < (int)sizeof(full)) {
        if (fl > 0 && full[fl - 1] != '/')
          full[fl++] = '/';
        str_copy(full + fl, name, sizeof(full) - fl);
      }
    }
    struct stat st;
    int is_dir = 0;
    if (stat(full, &st) == 0 && st.type == T_DIR)
      is_dir = 1;
    char cand[MATCH_MAX];
    int cl = 0;
    int ddl = str_len(display_dir);
    if (ddl + n + 2 >= (int)sizeof(cand))
      continue;
    for (int i = 0; i < ddl; i++)
      cand[cl++] = display_dir[i];
    for (int i = 0; i < n; i++)
      cand[cl++] = name[i];
    if (is_dir)
      cand[cl++] = '/';
    cand[cl] = 0;
    comp_add(cand);
  }
  close(fd);
}

static int word_start(int len, int cursor) {
  (void)len;
  int i = cursor;
  while (i > 0) {
    char c = line_buf[i - 1];
    if (is_space_ch(c) || is_meta_ch(c))
      break;
    i--;
  }
  return i;
}

static int is_first_word(int ws) {
  int i = ws - 1;
  while (i >= 0 && is_space_ch(line_buf[i]))
    i--;
  if (i < 0)
    return 1;
  char c = line_buf[i];
  return c == ';' || c == '&' || c == '|' || c == '(';
}

static void do_completion(int *len, int *cursor) {
  int ws = word_start(*len, *cursor);
  char word[128];
  int wl = *cursor - ws;
  if (wl <= 0 || wl >= (int)sizeof(word)) {
    write(2, "\a", 1);
    return;
  }
  for (int i = 0; i < wl; i++)
    word[i] = line_buf[ws + i];
  word[wl] = 0;

  comp_reset();
  int first = is_first_word(ws);
  const char *slash = 0;
  for (int i = wl - 1; i >= 0; i--) {
    if (word[i] == '/') {
      slash = word + i;
      break;
    }
  }
  char dpart[128];
  const char *base = word;
  if (slash) {
    int dplen = (int)(slash - word) + 1;
    if (dplen >= (int)sizeof(dpart)) {
      write(2, "\a", 1);
      return;
    }
    for (int i = 0; i < dplen; i++)
      dpart[i] = word[i];
    dpart[dplen] = 0;
    base = slash + 1;
    comp_scan_dir(dpart, base, dpart);
  } else {
    str_copy(dpart, "", sizeof(dpart));
    // Current directory entries.
    comp_scan_dir(".", base, "");
    if (first) {
      // Root executables.
      comp_scan_dir("/", base, "");
      // Builtins.
      static const char *builtins[] = {
          "cd", "pwd", "exit", "logout", "clear", "history", "help",
          "true", "false", "echo", "export", "unset", "env", "set",
          "alias", "unalias", "wait", 0};
      int blen = str_len(base);
      for (int i = 0; builtins[i]; i++) {
        int match = 1;
        for (int k = 0; k < blen; k++) {
          if (builtins[i][k] == 0 || builtins[i][k] != base[k]) {
            match = 0;
            break;
          }
        }
        if (match)
          comp_add(builtins[i]);
      }
    }
  }

  if (comp_count == 0) {
    write(2, "\a", 1);
    return;
  }
  if (comp_count == 1) {
    const char *m = comp_matches[0];
    int ml = str_len(m);
    int add_space = 1;
    if (ml > 0 && m[ml - 1] == '/')
      add_space = 0;
    int new_len = ws + ml + (add_space ? 1 : 0);
    if (new_len >= LINE_MAX - 1) {
      write(2, "\a", 1);
      return;
    }
    memmove(line_buf + ws + ml, line_buf + *cursor, *len - *cursor);
    for (int i = 0; i < ml; i++)
      line_buf[ws + i] = m[i];
    int pos = ws + ml;
    if (add_space)
      line_buf[pos++] = ' ';
    *len = *len - *cursor + pos;
    *cursor = pos;
    line_buf[*len] = 0;
    line_redraw(*len, *cursor);
    return;
  }
  // Multiple matches: compute longest common prefix.
  int common = str_len(comp_matches[0]);
  for (int i = 1; i < comp_count; i++) {
    int j = 0;
    while (j < common && comp_matches[0][j] == comp_matches[i][j] &&
           comp_matches[i][j])
      j++;
    common = j;
  }
  if (common > wl) {
    if (ws + common < LINE_MAX - 1) {
      memmove(line_buf + ws + common, line_buf + *cursor, *len - *cursor);
      for (int i = 0; i < common; i++)
        line_buf[ws + i] = comp_matches[0][i];
      *len = *len - *cursor + ws + common;
      *cursor = ws + common;
      line_buf[*len] = 0;
      line_redraw(*len, *cursor);
    }
  } else {
    write(2, "\r\n", 2);
    for (int i = 0; i < comp_count; i++) {
      out_str(2, comp_matches[i]);
      out_str(2, "  ");
      if ((i + 1) % 4 == 0)
        out_str(2, "\r\n");
    }
    if (comp_count % 4 != 0)
      out_str(2, "\r\n");
    line_redraw(*len, *cursor);
  }
}

static void history_replace(int *len, int *cursor, int idx) {
  int n = str_len(hist_storage[idx]);
  if (n >= LINE_MAX)
    n = LINE_MAX - 1;
  for (int i = 0; i < n; i++)
    line_buf[i] = hist_storage[idx][i];
  line_buf[n] = 0;
  *len = n;
  *cursor = n;
}

// Read one line with editing.  Returns length (>=0), or -1 on EOF/Ctrl-D
// on an empty line.
static int read_line_raw(void) {
  int len = 0;
  int cursor = 0;
  int hist_pos = hist_count;
  char saved[LINE_MAX];
  saved[0] = 0;
  int saved_valid = 0;

  line_buf[0] = 0;
  print_prompt();
  for (;;) {
    char c;
    int r = read(0, &c, 1);
    if (r <= 0)
      return -1;
    if (c == '\r' || c == '\n') {
      out_str(2, "\r\n");
      line_buf[len] = 0;
      return len;
    }
    if (c == 3) { // Ctrl-C
      out_str(2, "^C\r\n");
      line_buf[0] = 0;
      return 0;
    }
    if (c == 4) { // Ctrl-D
      if (len == 0) {
        out_str(2, "\r\n");
        return -1;
      }
      if (cursor < len) {
        int next = utf8_next(len, cursor);
        delete_range(&len, &cursor, cursor, next);
        line_redraw(len, cursor);
      }
      continue;
    }
    if (c == 0x7f || c == 8) {
      if (cursor > 0) {
        int prev = utf8_prev(len, cursor);
        if (cursor == len) {
          len = prev;
          cursor = prev;
          out_str(2, "\b \b");
        } else {
          delete_range(&len, &cursor, prev, cursor);
          line_redraw(len, cursor);
        }
      }
      continue;
    }
    if (c == 1) { // Ctrl-A
      cursor = 0;
      line_redraw(len, cursor);
      continue;
    }
    if (c == 5) { // Ctrl-E
      cursor = len;
      line_redraw(len, cursor);
      continue;
    }
    if (c == 2) { // Ctrl-B
      if (cursor > 0)
        cursor = utf8_prev(len, cursor);
      line_redraw(len, cursor);
      continue;
    }
    if (c == 6) { // Ctrl-F
      if (cursor < len)
        cursor = utf8_next(len, cursor);
      line_redraw(len, cursor);
      continue;
    }
    if (c == 11) { // Ctrl-K
      delete_range(&len, &cursor, cursor, len);
      line_redraw(len, cursor);
      continue;
    }
    if (c == 21) { // Ctrl-U
      delete_range(&len, &cursor, 0, cursor);
      line_redraw(len, cursor);
      continue;
    }
    if (c == 23) { // Ctrl-W
      int p = cursor;
      while (p > 0 && is_space_ch(line_buf[p - 1]))
        p--;
      while (p > 0 && !is_space_ch(line_buf[p - 1]) && !is_meta_ch(line_buf[p - 1]))
        p--;
      delete_range(&len, &cursor, p, cursor);
      line_redraw(len, cursor);
      continue;
    }
    if (c == 12) { // Ctrl-L
      out_str(2, "\033[2J\033[H");
      line_redraw(len, cursor);
      continue;
    }
    if (c == 9) { // Tab
      do_completion(&len, &cursor);
      continue;
    }
    if (c == 16 || c == 14) { // Ctrl-P / Ctrl-N history
      if (c == 16 && hist_count > 0) {
        if (!saved_valid) {
          for (int i = 0; i < len; i++)
            saved[i] = line_buf[i];
          saved[len] = 0;
          saved_valid = 1;
        }
        if (hist_pos > 0)
          hist_pos--;
        history_replace(&len, &cursor, hist_pos);
        line_redraw(len, cursor);
      } else if (c == 14) {
        if (hist_pos < hist_count - 1) {
          hist_pos++;
          history_replace(&len, &cursor, hist_pos);
        } else if (hist_pos >= hist_count - 1) {
          hist_pos = hist_count;
          int sl = saved_valid ? str_len(saved) : 0;
          memmove(line_buf, saved, sl);
          line_buf[sl] = 0;
          len = sl;
          cursor = sl;
        }
        line_redraw(len, cursor);
      }
      continue;
    }
    if (c == 27) { // Escape sequence
      char c1, c2;
      if (read(0, &c1, 1) <= 0)
        continue;
      if (c1 == '[' || c1 == 'O') {
        char final = 0;
        char params[8];
        int pl = 0;
        for (int k = 0; k < 8; k++) {
          if (read(0, &c2, 1) <= 0)
            break;
          if (c2 >= 0x40 && c2 <= 0x7e) {
            final = c2;
            break;
          }
          params[pl++] = c2;
        }
        params[pl] = 0;
        if (final == 'D') { // left
          if (cursor > 0)
            cursor = utf8_prev(len, cursor);
          line_redraw(len, cursor);
        } else if (final == 'C') { // right
          if (cursor < len)
            cursor = utf8_next(len, cursor);
          line_redraw(len, cursor);
        } else if (final == 'A') { // up history
          if (hist_count > 0) {
            if (!saved_valid) {
              for (int i = 0; i < len; i++)
                saved[i] = line_buf[i];
              saved[len] = 0;
              saved_valid = 1;
            }
            if (hist_pos > 0)
              hist_pos--;
            history_replace(&len, &cursor, hist_pos);
            line_redraw(len, cursor);
          }
        } else if (final == 'B') { // down history
          if (hist_pos < hist_count - 1) {
            hist_pos++;
            history_replace(&len, &cursor, hist_pos);
          } else {
            hist_pos = hist_count;
            int sl = saved_valid ? str_len(saved) : 0;
            memmove(line_buf, saved, sl);
            line_buf[sl] = 0;
            len = sl;
            cursor = sl;
          }
          line_redraw(len, cursor);
        } else if (final == 'H') { // home
          cursor = 0;
          line_redraw(len, cursor);
        } else if (final == 'F') { // end
          cursor = len;
          line_redraw(len, cursor);
        } else if (final == '~') {
          int pv = 0;
          int ok = 1;
          if (pl == 0) {
            ok = 0;
          } else {
            for (int i = 0; i < pl; i++)
              pv = pv * 10 + (params[i] - '0');
          }
          if (ok && pv == 1) {
            cursor = 0;
            line_redraw(len, cursor);
          } else if (ok && pv == 3) {
            if (cursor < len) {
              int next = utf8_next(len, cursor);
              delete_range(&len, &cursor, cursor, next);
              line_redraw(len, cursor);
            }
          } else if (ok && pv == 4) {
            cursor = len;
            line_redraw(len, cursor);
          }
        }
      }
      continue;
    }
    if ((unsigned char)c < 32)
      continue; // ignore other control bytes
    if (len >= LINE_MAX - 1) {
      write(2, "\a", 1);
      continue;
    }
    if (cursor == len) {
      line_buf[len++] = c;
      line_buf[len] = 0;
      cursor = len;
      write(2, &c, 1);
    } else {
      memmove(line_buf + cursor + 1, line_buf + cursor, len - cursor);
      line_buf[cursor] = c;
      len++;
      cursor++;
      line_buf[len] = 0;
      line_redraw(len, cursor);
    }
  }
}

// Line-mode fallback for console / pipes / scripts.
static int read_line_plain(void) {
  print_prompt();
  memset(line_buf, 0, sizeof(line_buf));
  gets(line_buf, sizeof(line_buf));
  if (line_buf[0] == 0)
    return -1;
  int n = str_len(line_buf);
  while (n > 0 && (line_buf[n - 1] == '\n' || line_buf[n - 1] == '\r'))
    line_buf[--n] = 0;
  return n;
}

// ---------------------------------------------------------------------------
// Tokenizer, word expansion, parser
// ---------------------------------------------------------------------------

enum {
  T_EOF = 0,
  T_WORD,
  T_IO_NUMBER,
  T_SEMI,
  T_AMP,
  T_AND,
  T_OR,
  T_PIPE,
  T_LT,
  T_GT,
  T_DGT,
  T_GTAMP,
  T_LPAREN,
  T_RPAREN,
};

struct Token {
  int type;
  int start;
  int len;
};

static struct Token tokens[MAX_TOKENS];
static int ntokens = 0;

static int parse_error_flag = 0;
static const char *parse_error_msg = "";

static void set_parse_error(const char *msg) {
  parse_error_flag = 1;
  parse_error_msg = msg;
}

static int tokenize_line(const char *s) {
  ntokens = 0;
  int i = 0;
  while (s[i]) {
    while (s[i] == ' ' || s[i] == '\t')
      i++;
    if (!s[i])
      break;
    if (s[i] == '#')
      break;
    if (ntokens >= MAX_TOKENS - 1) {
      set_parse_error("too many tokens");
      return -1;
    }
    int start = i;
    char c = s[i];
    if (c == '\n' || c == '\r') {
      i++;
      continue;
    }
    // IO_NUMBER: digits immediately followed by < or >
    if (is_digit_ch(c)) {
      int j = i;
      while (is_digit_ch(s[j]))
        j++;
      if (s[j] == '<' || s[j] == '>') {
        tokens[ntokens].type = T_IO_NUMBER;
        tokens[ntokens].start = i;
        tokens[ntokens].len = j - i;
        ntokens++;
        i = j;
        continue;
      }
    }
    int ttype = -1;
    int oplen = 1;
    switch (c) {
    case ';': ttype = T_SEMI; break;
    case '(': ttype = T_LPAREN; break;
    case ')': ttype = T_RPAREN; break;
    case '|':
      if (s[i + 1] == '|') {
        ttype = T_OR;
        oplen = 2;
      } else {
        ttype = T_PIPE;
      }
      break;
    case '&':
      if (s[i + 1] == '&') {
        ttype = T_AND;
        oplen = 2;
      } else {
        ttype = T_AMP;
      }
      break;
    case '<': ttype = T_LT; break;
    case '>':
      if (s[i + 1] == '>') {
        ttype = T_DGT;
        oplen = 2;
      } else if (s[i + 1] == '&') {
        ttype = T_GTAMP;
        oplen = 2;
      } else {
        ttype = T_GT;
      }
      break;
    default: break;
    }
    if (ttype >= 0) {
      tokens[ntokens].type = ttype;
      tokens[ntokens].start = i;
      tokens[ntokens].len = oplen;
      ntokens++;
      i += oplen;
      continue;
    }
    // Word: scan respecting quotes and escapes.
    int wstart = i;
    while (s[i]) {
      char ch = s[i];
      if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r')
        break;
      if (is_meta_ch(ch))
        break;
      if (ch == '\'') {
        i++;
        while (s[i] && s[i] != '\'')
          i++;
        if (!s[i]) {
          set_parse_error("unterminated single quote");
          return -1;
        }
        i++;
        continue;
      }
      if (ch == '"') {
        i++;
        while (s[i] && s[i] != '"') {
          if (s[i] == '\\' && s[i + 1])
            i += 2;
          else
            i++;
        }
        if (!s[i]) {
          set_parse_error("unterminated double quote");
          return -1;
        }
        i++;
        continue;
      }
      if (ch == '\\') {
        if (!s[i + 1]) {
          set_parse_error("trailing backslash");
          return -1;
        }
        i += 2;
        continue;
      }
      i++;
    }
    if (i == wstart) {
      set_parse_error("unexpected character");
      return -1;
    }
    tokens[ntokens].type = T_WORD;
    tokens[ntokens].start = wstart;
    tokens[ntokens].len = i - wstart;
    ntokens++;
    (void)start;
  }
  tokens[ntokens].type = T_EOF;
  tokens[ntokens].start = 0;
  tokens[ntokens].len = 0;
  return 0;
}

// --- runtime word expansion ------------------------------------------------

static int exp_len = 0;
static int exp_started = 0;
static int exp_overflow = 0;
static int exp_split = 0;
static int exp_count = 0;
static char *exp_args[MAX_ARGS];
static int exp_max_args = 0;
static char rt_arg_store[8192];
static int rt_arg_used = 0;
static char *rt_argv[MAX_ARGS];
static int rt_argc = 0;
static char rt_redir_path[128];

static void *arena_alloc(int n) {
  int aligned = (n + 7) & ~7;
  if (arena_used + aligned > (int)sizeof(arena))
    return 0;
  void *p = &arena[arena_used];
  arena_used += aligned;
  return p;
}

static char *arena_copy(const char *src, int len) {
  char *dst = arena_alloc(len + 1);
  if (!dst)
    return 0;
  for (int i = 0; i < len; i++)
    dst[i] = src[i];
  dst[len] = 0;
  return dst;
}

static void exp_reset(int split, int max_args) {
  exp_len = 0;
  exp_started = 0;
  exp_overflow = 0;
  exp_split = split;
  exp_count = 0;
  exp_max_args = max_args;
}

static void exp_finish_arg(void) {
  if (!exp_started)
    return;
  exp_buf[exp_len] = 0;
  if (exp_count < exp_max_args &&
      rt_arg_used + exp_len + 1 <= (int)sizeof(rt_arg_store)) {
    char *dst = &rt_arg_store[rt_arg_used];
    for (int i = 0; i <= exp_len; i++)
      dst[i] = exp_buf[i];
    rt_arg_used += exp_len + 1;
    exp_args[exp_count++] = dst;
  } else {
    exp_overflow = 1;
  }
  exp_len = 0;
  exp_started = 0;
}

static void exp_put(int c) {
  if (exp_len >= LINE_MAX - 1) {
    exp_overflow = 1;
    return;
  }
  exp_buf[exp_len++] = (char)c;
  exp_started = 1;
}

static void exp_put_value(const char *val, int split_ok) {
  for (int i = 0; val[i]; i++) {
    char c = val[i];
    if (split_ok && (c == ' ' || c == '\t' || c == '\n')) {
      if (exp_started)
        exp_finish_arg();
    } else {
      exp_put(c);
    }
  }
}

static void exp_put_int(int v) {
  char tmp[16];
  int tl = 0;
  int neg = 0;
  if (v < 0) {
    neg = 1;
    v = -v;
  }
  if (v == 0)
    tmp[tl++] = '0';
  while (v > 0) {
    tmp[tl++] = '0' + (char)(v % 10);
    v /= 10;
  }
  if (neg)
    exp_put('-');
  while (tl > 0)
    exp_put(tmp[--tl]);
}

static int expand_dollar(const char *raw, int rawlen, int pos, int quoted) {
  int split_ok = !quoted && exp_split;
  int i = pos + 1;
  if (i >= rawlen) {
    exp_put('$');
    return i;
  }
  char c = raw[i];
  if (c == '?') {
    exp_put_int(last_status);
    return i + 1;
  }
  if (c == '$') {
    exp_put_int(getpid());
    return i + 1;
  }
  if (c == '#') {
    exp_put('0');
    return i + 1;
  }
  if (c == '0') {
    const char *name = "sh";
    for (int k = 0; name[k]; k++)
      exp_put(name[k]);
    return i + 1;
  }
  if (c == '{') {
    i++;
    int start = i;
    while (i < rawlen && raw[i] != '}')
      i++;
    if (i >= rawlen) {
      exp_overflow = 1;
      return -1;
    }
    char name[24];
    int nl = i - start;
    if (nl <= 0 || nl >= (int)sizeof(name)) {
      exp_overflow = 1;
      return -1;
    }
    for (int k = 0; k < nl; k++)
      name[k] = raw[start + k];
    name[nl] = 0;
    if (!valid_var_name(name)) {
      exp_overflow = 1;
      return -1;
    }
    const char *val = var_get(name);
    if (split_ok)
      exp_put_value(val, 1);
    else {
      for (int k = 0; val[k]; k++)
        exp_put(val[k]);
    }
    return i + 1;
  }
  if (is_alpha_ch(c)) {
    int start = i;
    while (i < rawlen && is_alnum_ch(raw[i]))
      i++;
    char name[24];
    int nl = i - start;
    if (nl >= (int)sizeof(name))
      nl = (int)sizeof(name) - 1;
    for (int k = 0; k < nl; k++)
      name[k] = raw[start + k];
    name[nl] = 0;
    const char *val = var_get(name);
    if (split_ok)
      exp_put_value(val, 1);
    else {
      for (int k = 0; val[k]; k++)
        exp_put(val[k]);
    }
    return i;
  }
  if (is_digit_ch(c)) {
    i++;
    while (i < rawlen && is_digit_ch(raw[i]))
      i++;
    return i;
  }
  exp_put('$');
  return i;
}

// Expand raw word text (quotes/escapes still present).  Returns count written
// into exp_args, or -1 on a syntax/overflow failure.
static int expand_raw(const char *raw, int len, int split, int max_args) {
  exp_reset(split, max_args);
  int i = 0;
  while (i < len) {
    char c = raw[i];
    if (c == '\'') {
      exp_started = 1;
      i++;
      while (i < len && raw[i] != '\'')
        exp_put(raw[i++]);
      if (i >= len) {
        exp_overflow = 1;
        return -1;
      }
      i++;
      continue;
    }
    if (c == '"') {
      exp_started = 1;
      i++;
      while (i < len && raw[i] != '"') {
        if (raw[i] == '\\' && i + 1 < len &&
            (raw[i + 1] == '$' || raw[i + 1] == '"' || raw[i + 1] == '\\' ||
             raw[i + 1] == '`')) {
          exp_put(raw[i + 1]);
          i += 2;
        } else if (raw[i] == '$') {
          int ni = expand_dollar(raw, len, i, 1);
          if (ni < 0)
            return -1;
          i = ni;
        } else {
          exp_put(raw[i++]);
        }
      }
      if (i >= len) {
        exp_overflow = 1;
        return -1;
      }
      i++;
      continue;
    }
    if (c == '\\') {
      if (i + 1 >= len) {
        exp_overflow = 1;
        return -1;
      }
      exp_put(raw[i + 1]);
      i += 2;
      continue;
    }
    if (c == '$') {
      int ni = expand_dollar(raw, len, i, 0);
      if (ni < 0)
        return -1;
      i = ni;
      continue;
    }
    if (c == '~' && i == 0 && !exp_started && (len == 1 || raw[1] == '/')) {
      const char *home = var_get("HOME");
      if (!home[0])
        home = "/";
      for (int k = 0; home[k]; k++)
        exp_put(home[k]);
      i++;
      continue;
    }
    exp_put(c);
    i++;
  }
  if (split) {
    if (exp_started)
      exp_finish_arg();
  } else {
    exp_started = 1;
    exp_finish_arg();
  }
  if (exp_overflow)
    return -1;
  return exp_count;
}

// --- AST -------------------------------------------------------------------

enum {
  N_EXEC = 1,
  N_REDIR,
  N_PIPE,
  N_LIST,
  N_BACK,
  N_SUBSHELL,
};

enum { OP_SEMI = 1, OP_AND, OP_OR };
enum { R_IN = 1, R_OUT, R_APPEND, R_DUP };

typedef struct Node Node;
struct Node {
  int type;
};

struct ExecNode {
  int type;
  int nraw;
  char *raw_argv[MAX_ARGS];
};

struct RedirNode {
  int type;
  Node *cmd;
  int fd;
  int kind;
  int src_fd;
  char *raw_file;
};

struct PipeNode {
  int type;
  Node *left;
  Node *right;
};

struct ListNode {
  int type;
  Node *left;
  Node *right;
  int op;
};

struct BackNode {
  int type;
  Node *cmd;
};

struct SubshellNode {
  int type;
  Node *cmd;
};

static Node *new_exec(void) {
  struct ExecNode *e = arena_alloc(sizeof(struct ExecNode));
  if (!e)
    return 0;
  memset(e, 0, sizeof(*e));
  e->type = N_EXEC;
  return (Node *)e;
}

static Node *new_redir(Node *cmd, int fd, int kind, int src_fd, const char *raw_file) {
  struct RedirNode *r = arena_alloc(sizeof(struct RedirNode));
  if (!r)
    return 0;
  memset(r, 0, sizeof(*r));
  r->type = N_REDIR;
  r->cmd = cmd;
  r->fd = fd;
  r->kind = kind;
  r->src_fd = src_fd;
  if (raw_file) {
    int n = str_len(raw_file);
    char *copy = arena_alloc(n + 1);
    if (!copy)
      return 0;
    for (int i = 0; i <= n; i++)
      copy[i] = raw_file[i];
    r->raw_file = copy;
  }
  return (Node *)r;
}

static Node *new_pipe(Node *left, Node *right) {
  struct PipeNode *p = arena_alloc(sizeof(struct PipeNode));
  if (!p)
    return 0;
  p->type = N_PIPE;
  p->left = left;
  p->right = right;
  return (Node *)p;
}

static Node *new_list(Node *left, Node *right, int op) {
  struct ListNode *l = arena_alloc(sizeof(struct ListNode));
  if (!l)
    return 0;
  l->type = N_LIST;
  l->left = left;
  l->right = right;
  l->op = op;
  return (Node *)l;
}

static Node *new_back(Node *cmd) {
  struct BackNode *b = arena_alloc(sizeof(struct BackNode));
  if (!b)
    return 0;
  b->type = N_BACK;
  b->cmd = cmd;
  return (Node *)b;
}

static Node *new_subshell(Node *cmd) {
  struct SubshellNode *s = arena_alloc(sizeof(struct SubshellNode));
  if (!s)
    return 0;
  s->type = N_SUBSHELL;
  s->cmd = cmd;
  return (Node *)s;
}

// Parser state
static int parse_pos = 0;

static int tok_type(void) {
  return tokens[parse_pos].type;
}

static void tok_advance(void) {
  if (parse_pos < ntokens)
    parse_pos++;
}

static Node *parse_list(int depth);
static Node *parse_andor(int depth);
static Node *parse_pipe(int depth);
static Node *parse_simple(int depth);

static int is_cmd_end(int t) {
  return t == T_EOF || t == T_SEMI || t == T_AMP || t == T_PIPE ||
         t == T_AND || t == T_OR || t == T_RPAREN;
}

static Node *parse_redirections(Node *node, int depth) {
  // We parse redirections in the simple-command loop; this helper handles
  // redirections following a subshell.
  if (depth > MAX_DEPTH) {
    set_parse_error("too deeply nested");
    return 0;
  }
  struct {
    int fd;
    int kind;
    int src_fd;
  } specs[MAX_REDS];
  char *files[MAX_REDS];
  int ns = 0;
  while (tok_type() == T_IO_NUMBER || tok_type() == T_LT ||
         tok_type() == T_GT || tok_type() == T_DGT || tok_type() == T_GTAMP) {
    int fd = -1;
    if (tok_type() == T_IO_NUMBER) {
      struct Token t = tokens[parse_pos];
      int v = 0;
      for (int i = 0; i < t.len; i++)
        v = v * 10 + (line_buf[t.start + i] - '0');
      if (v < 0 || v > 15) {
        set_parse_error("bad file descriptor");
        return 0;
      }
      fd = v;
      tok_advance();
    }
    int t = tok_type();
    int kind = 0;
    if (t == T_LT) {
      if (fd < 0)
        fd = 0;
      kind = R_IN;
    } else if (t == T_GT) {
      if (fd < 0)
        fd = 1;
      kind = R_OUT;
    } else if (t == T_DGT) {
      if (fd < 0)
        fd = 1;
      kind = R_APPEND;
    } else if (t == T_GTAMP) {
      if (fd < 0)
        fd = 1;
      kind = R_DUP;
    } else {
      set_parse_error("missing redirection operator");
      return 0;
    }
    tok_advance();
    if (tok_type() != T_WORD) {
      set_parse_error("missing redirection target");
      return 0;
    }
    if (ns >= MAX_REDS) {
      set_parse_error("too many redirections");
      return 0;
    }
    {
      struct Token wt = tokens[parse_pos];
      files[ns] = arena_copy(line_buf + wt.start, wt.len);
      if (!files[ns]) {
        set_parse_error("out of parse memory");
        return 0;
      }
    }
    tok_advance();
    specs[ns].fd = fd;
    specs[ns].kind = kind;
    specs[ns].src_fd = -1;
    ns++;
  }
  for (int i = ns - 1; i >= 0; i--) {
    node = new_redir(node, specs[i].fd, specs[i].kind, specs[i].src_fd, files[i]);
    if (!node) {
      set_parse_error("out of parse memory");
      return 0;
    }
  }
  return node;
}

static Node *parse_simple(int depth) {
  if (depth > MAX_DEPTH) {
    set_parse_error("too deeply nested");
    return 0;
  }
  if (tok_type() == T_LPAREN) {
    tok_advance();
    Node *inner = parse_list(depth + 1);
    if (!inner)
      return 0;
    if (tok_type() != T_RPAREN) {
      set_parse_error("missing )");
      return 0;
    }
    tok_advance();
    Node *sub = new_subshell(inner);
    if (!sub) {
      set_parse_error("out of parse memory");
      return 0;
    }
    return parse_redirections(sub, depth + 1);
  }

  Node *exec = new_exec();
  if (!exec) {
    set_parse_error("out of parse memory");
    return 0;
  }
  struct ExecNode *ec = (struct ExecNode *)exec;

  struct {
    int fd;
    int kind;
    int src_fd;
  } specs[MAX_REDS];
  char *files[MAX_REDS];
  int ns = 0;

  while (!is_cmd_end(tok_type())) {
    if (tok_type() == T_LPAREN) {
      set_parse_error("unexpected (");
      return 0;
    }
    if (tok_type() == T_IO_NUMBER || tok_type() == T_LT || tok_type() == T_GT ||
        tok_type() == T_DGT || tok_type() == T_GTAMP) {
      int fd = -1;
      if (tok_type() == T_IO_NUMBER) {
        struct Token t = tokens[parse_pos];
        int v = 0;
        for (int i = 0; i < t.len; i++)
          v = v * 10 + (line_buf[t.start + i] - '0');
        if (v < 0 || v > 15) {
          set_parse_error("bad file descriptor");
          return 0;
        }
        fd = v;
        tok_advance();
      }
      int t = tok_type();
      int kind = 0;
      if (t == T_LT) {
        if (fd < 0)
          fd = 0;
        kind = R_IN;
      } else if (t == T_GT) {
        if (fd < 0)
          fd = 1;
        kind = R_OUT;
      } else if (t == T_DGT) {
        if (fd < 0)
          fd = 1;
        kind = R_APPEND;
      } else if (t == T_GTAMP) {
        if (fd < 0)
          fd = 1;
        kind = R_DUP;
      } else {
        set_parse_error("missing redirection operator");
        return 0;
      }
      tok_advance();
      if (tok_type() != T_WORD) {
        set_parse_error("missing redirection target");
        return 0;
      }
      {
        if (ns >= MAX_REDS) {
          set_parse_error("too many redirections");
          return 0;
        }
        struct Token wt = tokens[parse_pos];
        files[ns] = arena_copy(line_buf + wt.start, wt.len);
        if (!files[ns]) {
          set_parse_error("out of parse memory");
          return 0;
        }
      }
      tok_advance();
      specs[ns].fd = fd;
      specs[ns].kind = kind;
      specs[ns].src_fd = -1;
      ns++;
      continue;
    }
    if (tok_type() != T_WORD) {
      set_parse_error("unexpected operator");
      return 0;
    }
    if (ec->nraw >= MAX_ARGS) {
      set_parse_error("too many arguments");
      return 0;
    }
    {
      struct Token wt = tokens[parse_pos];
      ec->raw_argv[ec->nraw] = arena_copy(line_buf + wt.start, wt.len);
      if (!ec->raw_argv[ec->nraw]) {
        set_parse_error("out of parse memory");
        return 0;
      }
      ec->nraw++;
    }
    tok_advance();
  }
  Node *node = exec;
  for (int i = ns - 1; i >= 0; i--) {
    node = new_redir(node, specs[i].fd, specs[i].kind, specs[i].src_fd, files[i]);
    if (!node) {
      set_parse_error("out of parse memory");
      return 0;
    }
  }
  return node;
}

static Node *parse_pipe(int depth) {
  if (depth > MAX_DEPTH) {
    set_parse_error("too deeply nested");
    return 0;
  }
  Node *left = parse_simple(depth + 1);
  if (!left)
    return 0;
  while (tok_type() == T_PIPE) {
    tok_advance();
    if (is_cmd_end(tok_type())) {
      set_parse_error("missing command after |");
      return 0;
    }
    Node *right = parse_simple(depth + 1);
    if (!right)
      return 0;
    left = new_pipe(left, right);
    if (!left) {
      set_parse_error("out of parse memory");
      return 0;
    }
  }
  return left;
}

static Node *parse_andor(int depth) {
  if (depth > MAX_DEPTH) {
    set_parse_error("too deeply nested");
    return 0;
  }
  Node *left = parse_pipe(depth + 1);
  if (!left)
    return 0;
  while (tok_type() == T_AND || tok_type() == T_OR) {
    int op = tok_type() == T_AND ? OP_AND : OP_OR;
    tok_advance();
    if (is_cmd_end(tok_type())) {
      set_parse_error("missing command after logical operator");
      return 0;
    }
    Node *right = parse_pipe(depth + 1);
    if (!right)
      return 0;
    left = new_list(left, right, op);
    if (!left) {
      set_parse_error("out of parse memory");
      return 0;
    }
  }
  return left;
}

static Node *parse_list(int depth) {
  if (depth > MAX_DEPTH) {
    set_parse_error("too deeply nested");
    return 0;
  }
  Node *node = parse_andor(depth + 1);
  if (!node)
    return 0;
  for (;;) {
    int t = tok_type();
    if (t != T_SEMI && t != T_AMP)
      break;
    tok_advance();
    if (t == T_AMP) {
      node = new_back(node);
      if (!node) {
        set_parse_error("out of parse memory");
        return 0;
      }
    }
    if (tok_type() == T_EOF || tok_type() == T_RPAREN)
      break;
    if (tok_type() == T_SEMI || tok_type() == T_AMP) {
      set_parse_error("unexpected ; or &");
      return 0;
    }
    Node *right = parse_andor(depth + 1);
    if (!right)
      return 0;
    node = new_list(node, right, OP_SEMI);
    if (!node) {
      set_parse_error("out of parse memory");
      return 0;
    }
  }
  return node;
}

// ---------------------------------------------------------------------------
// Execution
// ---------------------------------------------------------------------------

static int eval_node(Node *node);
static int eval(Node *node);

static int dup_to(int oldfd, int newfd) {
  if (oldfd < 0 || newfd < 0 || newfd >= 16)
    return -1;
  if (oldfd == newfd)
    return newfd;
  close(newfd);
  for (int guard = 0; guard < 32; guard++) {
    int d = dup(oldfd);
    if (d < 0)
      return -1;
    if (d == newfd)
      return d;
    if (d > newfd) {
      close(d);
      return -1;
    }
    // Keep d open so the next dup() advances toward newfd.
  }
  return -1;
}

static int wait_for_pid(int target) {
  int st = 0;
  for (;;) {
    int w = wait(&st);
    if (w < 0)
      return 127;
    if (w == target) {
      if (st == -1)
        return 130;
      if (st < 0)
        return 128;
      return st & 0xff;
    }
  }
}

static int run_builtin(int argc, char **argv);

static int is_builtin_name(const char *s) {
  static const char *names[] = {
      "cd", "pwd", "exit", "logout", "clear", "history", "help",
      "true", "false", "echo", "export", "unset", "env", "set",
      "alias", "unalias", "wait", 0};
  for (int i = 0; names[i]; i++) {
    if (str_eq(names[i], s))
      return 1;
  }
  return 0;
}

static void exec_external(char **argv) {
  // Bash-like PATH: Vela binaries live in the root directory.
  const char *cmd = argv[0];
  int has_slash = 0;
  for (const char *p = cmd; *p; p++) {
    if (*p == '/') {
      has_slash = 1;
      break;
    }
  }
  if (has_slash) {
    exec(cmd, argv);
    fprintf(2, "sh: %s: cannot execute\n", cmd);
    exit(126);
  }
  char path[128];
  int n = str_len(cmd);
  if (n + 2 < (int)sizeof(path)) {
    path[0] = '/';
    for (int i = 0; i <= n; i++)
      path[i + 1] = cmd[i];
    exec(path, argv);
  }
  // Compatibility fallback: command in the current directory.
  exec(cmd, argv);
  fprintf(2, "sh: %s: not found\n", cmd);
  exit(127);
}

static int apply_one_redir(struct RedirNode *r, const char *path, int *saved_out) {
  int fd = r->fd;
  if (fd < 0 || fd >= 16) {
    out_nl_err("bad file descriptor");
    return -1;
  }
  int saved = dup(fd);
  if (saved < 0 && (fd == 0 || fd == 1 || fd == 2)) {
    // fd was closed; dup fails.  Mark saved as -1 and continue.
  }
  *saved_out = saved;
  if (r->kind == R_DUP) {
    if (dup_to(r->src_fd, fd) < 0) {
      out_nl_err("bad fd duplication");
      return -1;
    }
    return 0;
  }
  int flags = 0;
  if (r->kind == R_IN) {
    flags = O_RDONLY;
  } else if (r->kind == R_OUT) {
    flags = O_WRONLY | O_CREATE | O_TRUNC;
  } else {
    flags = O_WRONLY | O_CREATE;
  }
  int nfd = open(path, flags);
  if (nfd < 0) {
    out_str(2, "sh: ");
    out_str(2, path);
    out_str(2, ": cannot open\n");
    return -1;
  }
  if (r->kind == R_APPEND) {
    lseek(nfd, 0, 2);
  }
  if (nfd != fd) {
    if (dup_to(nfd, fd) < 0) {
      close(nfd);
      out_nl_err("redirection failed");
      return -1;
    }
    close(nfd);
  }
  return 0;
}

static void restore_one_redir(int fd, int saved) {
  close(fd);
  if (saved >= 0) {
    dup_to(saved, fd);
    close(saved);
  }
}

static int eval_node(Node *node) {
  if (!node)
    return 1;
  switch (node->type) {
  case N_EXEC: {
    struct ExecNode *e = (struct ExecNode *)node;
    rt_arg_used = 0;
    rt_argc = 0;
    for (int w = 0; w < e->nraw; w++) {
      const char *raw = e->raw_argv[w];
      int got = expand_raw(raw, str_len(raw), 1, (MAX_ARGS - 1) - rt_argc);
      if (got < 0) {
        out_nl_err("expansion failed");
        return 1;
      }
      for (int i = 0; i < got; i++) {
        if (rt_argc >= MAX_ARGS - 1) {
          out_nl_err("too many arguments");
          return 1;
        }
        rt_argv[rt_argc++] = exp_args[i];
      }
    }
    rt_argv[rt_argc] = 0;
    if (rt_argc == 0)
      return 0;
    // Standalone variable assignments (NAME=value [NAME2=value2 ...]).
    {
      int all_assign = 1;
      for (int i = 0; i < rt_argc; i++) {
        char *eq = strchr(rt_argv[i], '=');
        if (eq == 0 || eq == rt_argv[i]) {
          all_assign = 0;
          break;
        }
        char name[24];
        int nl = (int)(eq - rt_argv[i]);
        if (nl >= (int)sizeof(name)) {
          all_assign = 0;
          break;
        }
        for (int k = 0; k < nl; k++)
          name[k] = rt_argv[i][k];
        name[nl] = 0;
        if (!valid_var_name(name)) {
          all_assign = 0;
          break;
        }
      }
      if (all_assign) {
        for (int i = 0; i < rt_argc; i++) {
          char *eq = strchr(rt_argv[i], '=');
          char name[24];
          int nl = (int)(eq - rt_argv[i]);
          for (int k = 0; k < nl; k++)
            name[k] = rt_argv[i][k];
          name[nl] = 0;
          if (!var_set(name, eq + 1, 0)) {
            out_nl_err("too many variables");
            return 1;
          }
        }
        return 0;
      }
    }
    if (is_builtin_name(rt_argv[0]))
      return run_builtin(rt_argc, rt_argv);
    tty_before_child(0);
    int pid = fork();
    if (pid < 0) {
      tty_after_child();
      out_nl_err("fork failed");
      return 1;
    }
    if (pid == 0) {
      exec_external(rt_argv);
    }
    if (have_tty && is_main_shell())
      tty_set_fg(pid);
    int st = wait_for_pid(pid);
    tty_after_child();
    return st;
  }
  case N_REDIR: {
    struct RedirNode *r = (struct RedirNode *)node;
    int saved = -1;
    if (r->kind == R_DUP) {
      const char *raw = r->raw_file ? r->raw_file : "";
      rt_arg_used = 0;
      int got = expand_raw(raw, str_len(raw), 0, 1);
      if (got != 1) {
        out_nl_err("bad fd duplication");
        return 1;
      }
      int ok = 0;
      int v = parse_int(exp_args[0], &ok);
      if (!ok || v < 0 || v > 15) {
        out_nl_err("bad fd duplication");
        return 1;
      }
      r->src_fd = v;
      // Temporarily substitute source fd and apply.
      if (apply_one_redir(r, "", &saved) < 0) {
        restore_one_redir(r->fd, saved);
        return 1;
      }
    } else {
      rt_arg_used = 0;
      const char *raw = r->raw_file ? r->raw_file : "";
      int got = expand_raw(raw, str_len(raw), 0, 1);
      if (got != 1) {
        out_nl_err("bad redirection target");
        return 1;
      }
      int plen = str_len(exp_args[0]);
      if (plen >= (int)sizeof(rt_redir_path)) {
        out_nl_err("redirection path too long");
        return 1;
      }
      for (int i = 0; i <= plen; i++)
        rt_redir_path[i] = exp_args[0][i];
      if (apply_one_redir(r, rt_redir_path, &saved) < 0) {
        restore_one_redir(r->fd, saved);
        return 1;
      }
    }
    int st = eval(r->cmd);
    restore_one_redir(r->fd, saved);
    return st;
  }
  case N_PIPE: {
    struct PipeNode *p = (struct PipeNode *)node;
    int fds[2];
    if (pipe(fds) < 0) {
      out_nl_err("pipe failed");
      return 1;
    }
    int was_main = have_tty && is_main_shell();
    if (was_main)
      tty_restore_mode();
    int lpid = fork();
    if (lpid == 0) {
      close(fds[0]);
      dup_to(fds[1], 1);
      close(fds[1]);
      int st = eval(p->left);
      exit(st);
    }
    int rpid = fork();
    if (rpid == 0) {
      close(fds[1]);
      dup_to(fds[0], 0);
      close(fds[0]);
      int st = eval(p->right);
      exit(st);
    }
    close(fds[0]);
    close(fds[1]);
    if (lpid < 0 || rpid < 0) {
      if (lpid > 0)
        wait_for_pid(lpid);
      if (rpid > 0)
        wait_for_pid(rpid);
      if (was_main)
        tty_after_child();
      out_nl_err("fork failed");
      return 1;
    }
    if (was_main)
      tty_set_fg(rpid);
    int lst = 0;
    int rst = 0;
    for (int i = 0; i < 2; i++) {
      int st = 0;
      int w = wait(&st);
      if (w == lpid)
        lst = st;
      else if (w == rpid)
        rst = st;
    }
    (void)lst;
    if (was_main)
      tty_after_child();
    if (rst == -1)
      return 130;
    if (rst < 0)
      return 128;
    return rst & 0xff;
  }
  case N_LIST: {
    struct ListNode *l = (struct ListNode *)node;
    int st = eval(l->left);
    if (l->op == OP_AND) {
      if (st == 0)
        return eval(l->right);
      return st;
    }
    if (l->op == OP_OR) {
      if (st != 0)
        return eval(l->right);
      return st;
    }
    return eval(l->right);
  }
  case N_BACK: {
    struct BackNode *b = (struct BackNode *)node;
    int pid = fork();
    if (pid < 0) {
      out_nl_err("fork failed");
      return 1;
    }
    if (pid == 0) {
      int st = eval(b->cmd);
      exit(st);
    }
    return 0;
  }
  case N_SUBSHELL: {
    struct SubshellNode *s = (struct SubshellNode *)node;
    int was_main = have_tty && is_main_shell();
    if (was_main)
      tty_restore_mode();
    int pid = fork();
    if (pid < 0) {
      if (was_main)
        tty_after_child();
      out_nl_err("fork failed");
      return 1;
    }
    if (pid == 0) {
      int st = eval(s->cmd);
      exit(st);
    }
    if (was_main)
      tty_set_fg(pid);
    int st = wait_for_pid(pid);
    if (was_main)
      tty_after_child();
    return st;
  }
  default:
    return 1;
  }
}

static int eval(Node *node) {
  int st = eval_node(node);
  last_status = st;
  return st;
}

// --- builtins --------------------------------------------------------------

static int set_var_builtin(int argc, char **argv, int is_unset) {
  if (is_unset) {
    if (argc < 2) {
      out_nl_err("unset: missing name");
      return 1;
    }
    int rc = 0;
    for (int i = 1; i < argc; i++) {
      if (!valid_var_name(argv[i])) {
        out_nl_err("unset: invalid name");
        rc = 1;
        continue;
      }
      struct Var *v = var_find(argv[i]);
      if (v)
        v->used = 0;
    }
    return rc;
  }
  if (argc < 2) {
    for (int i = 0; i < MAX_VARS; i++) {
      if (vars[i].used && vars[i].exported) {
        out_str(1, vars[i].name);
        out_str(1, "=");
        out_str(1, vars[i].value);
        out_str(1, "\n");
      }
    }
    return 0;
  }
  int rc = 0;
  for (int i = 1; i < argc; i++) {
    char *a = argv[i];
    char name[24];
    int n = 0;
    while (a[n] && a[n] != '=' && n < (int)sizeof(name) - 1) {
      name[n] = a[n];
      n++;
    }
    name[n] = 0;
    if (!valid_var_name(name)) {
      out_nl_err("export: invalid variable name");
      rc = 1;
      continue;
    }
    if (a[n] == '=') {
      if (!var_set(name, a + n + 1, 1)) {
        out_nl_err("export: too many variables");
        rc = 1;
      }
    } else {
      struct Var *v = var_find(name);
      if (v)
        v->exported = 1;
      else if (!var_set(name, "", 1)) {
        out_nl_err("export: too many variables");
        rc = 1;
      }
    }
  }
  return rc;
}

static int alias_builtin(int argc, char **argv) {
  if (argc < 2) {
    for (int i = 0; i < MAX_ALIASES; i++) {
      if (aliases[i].used) {
        out_str(1, aliases[i].name);
        out_str(1, "='");
        out_str(1, aliases[i].value);
        out_str(1, "'\n");
      }
    }
    return 0;
  }
  int rc = 0;
  for (int i = 1; i < argc; i++) {
    char *a = argv[i];
    int n = 0;
    while (a[n] && a[n] != '=' && n < (int)sizeof(aliases[0].name) - 1) {
      n++;
    }
    if (a[n] == '=') {
      char name[24];
      for (int k = 0; k < n; k++)
        name[k] = a[k];
      name[n] = 0;
      if (!valid_var_name(name)) {
        out_nl_err("alias: invalid name");
        rc = 1;
        continue;
      }
      struct Alias *al = alias_find(name);
      if (!al) {
        for (int k = 0; k < MAX_ALIASES; k++) {
          if (!aliases[k].used) {
            al = &aliases[k];
            break;
          }
        }
      }
      if (!al) {
        out_nl_err("alias: table full");
        rc = 1;
        continue;
      }
      al->used = 1;
      str_copy(al->name, name, sizeof(al->name));
      str_copy(al->value, a + n + 1, sizeof(al->value));
    } else {
      struct Alias *al = alias_find(a);
      if (!al) {
        out_str(2, "sh: alias: ");
        out_str(2, a);
        out_str(2, ": not found\n");
        rc = 1;
      } else {
        out_str(1, al->name);
        out_str(1, "='");
        out_str(1, al->value);
        out_str(1, "'\n");
      }
    }
  }
  return rc;
}

static int unalias_builtin(int argc, char **argv) {
  if (argc < 2) {
    out_nl_err("unalias: missing name");
    return 1;
  }
  if (str_eq(argv[1], "-a")) {
    for (int i = 0; i < MAX_ALIASES; i++)
      aliases[i].used = 0;
    return 0;
  }
  int rc = 0;
  for (int i = 1; i < argc; i++) {
    struct Alias *al = alias_find(argv[i]);
    if (al)
      al->used = 0;
    else {
      out_str(2, "sh: unalias: ");
      out_str(2, argv[i]);
      out_str(2, ": not found\n");
      rc = 1;
    }
  }
  return rc;
}

static int run_builtin(int argc, char **argv) {
  const char *cmd = argv[0];
  if (str_eq(cmd, "exit") || str_eq(cmd, "logout")) {
    int code = 0;
    if (argc > 1) {
      int ok = 0;
      code = parse_int(argv[1], &ok);
      if (!ok) {
        out_nl_err("exit: numeric argument required");
        code = 2;
      }
    }
    if (is_main_shell() && tty_raw_active)
      tty_restore_mode();
    exit(code & 0xff);
  }
  if (str_eq(cmd, "cd")) {
    char target_path[128];
    char resolved[128];
    int show = 0;
    if (argc > 2) {
      out_nl_err("cd: too many arguments");
      return 1;
    }
    if (argc == 1) {
      str_copy(target_path, var_get("HOME"), sizeof(target_path));
      if (!target_path[0])
        str_copy(target_path, "/", sizeof(target_path));
      show = 1;
    } else if (str_eq(argv[1], "-")) {
      str_copy(target_path, prev_cwd, sizeof(target_path));
      show = 1;
    } else {
      str_copy(target_path, argv[1], sizeof(target_path));
    }
    path_resolve(cwd, target_path, resolved, sizeof(resolved));
    if (chdir(resolved) < 0) {
      out_str(2, "cd: ");
      out_str(2, target_path);
      out_str(2, ": no such directory\n");
      return 1;
    }
    str_copy(prev_cwd, cwd, sizeof(prev_cwd));
    str_copy(cwd, resolved, sizeof(cwd));
    var_set("PWD", cwd, 1);
    if (show) {
      out_str(1, cwd);
      out_str(1, "\n");
    }
    return 0;
  }
  if (str_eq(cmd, "pwd")) {
    out_str(1, cwd);
    out_str(1, "\n");
    return 0;
  }
  if (str_eq(cmd, "clear")) {
    out_str(1, "\033[2J\033[H");
    return 0;
  }
  if (str_eq(cmd, "history")) {
    if (argc > 1 && str_eq(argv[1], "-c")) {
      hist_count = 0;
      return 0;
    }
    print_history();
    return 0;
  }
  if (str_eq(cmd, "help")) {
    out_str(1, "vela shell\n");
    out_str(1, "builtins: cd [dir|-]  pwd  exit [n]  clear  history [-c]  help  true  false\n");
    out_str(1, "          echo [-n]  export NAME[=value]  unset NAME  env  set\n");
    out_str(1, "          alias [name[=value]]  unalias [-a|name]  wait [pid]\n");
    out_str(1, "syntax: quotes '...' \"...\" \\  $VAR ${VAR} $? $$  && || ; | & ( )\n");
    out_str(1, "        redirections < > >> 2> 2>> 2>&1  history: !! !N (Up/Down)\n");
    out_str(1, "editing: Left/Right/Home/End, Ctrl-A/E/B/F/U/K/W/L, Tab completion\n");
    out_str(1, "commands: ls cat cp touch mkdir rm ln grep wc echo)\n");
    out_str(1, "          ps top free df uptime uname sleep kill hostname whoami\n");
    out_str(1, "          scp sshd vela-top vela-ed\n");
    return 0;
  }
  if (str_eq(cmd, "true"))
    return 0;
  if (str_eq(cmd, "false"))
    return 1;
  if (str_eq(cmd, "echo")) {
    int i = 1;
    int newline = 1;
    if (i < argc && str_eq(argv[i], "-n")) {
      newline = 0;
      i++;
    }
    for (int k = i; k < argc; k++) {
      if (k > i)
        write(1, " ", 1);
      out_str(1, argv[k]);
    }
    if (newline)
      write(1, "\n", 1);
    return 0;
  }
  if (str_eq(cmd, "export"))
    return set_var_builtin(argc, argv, 0);
  if (str_eq(cmd, "unset"))
    return set_var_builtin(argc, argv, 1);
  if (str_eq(cmd, "env")) {
    for (int i = 0; i < MAX_VARS; i++) {
      if (vars[i].used && vars[i].exported) {
        out_str(1, vars[i].name);
        out_str(1, "=");
        out_str(1, vars[i].value);
        out_str(1, "\n");
      }
    }
    return 0;
  }
  if (str_eq(cmd, "set")) {
    for (int i = 0; i < MAX_VARS; i++) {
      if (vars[i].used) {
        out_str(1, vars[i].name);
        out_str(1, "=");
        out_str(1, vars[i].value);
        out_str(1, "\n");
      }
    }
    return 0;
  }
  if (str_eq(cmd, "alias"))
    return alias_builtin(argc, argv);
  if (str_eq(cmd, "unalias"))
    return unalias_builtin(argc, argv);
  if (str_eq(cmd, "wait")) {
    int target = -1;
    if (argc > 1) {
      int ok = 0;
      target = parse_int(argv[1], &ok);
      if (!ok || target <= 0) {
        out_nl_err("wait: invalid pid");
        return 1;
      }
    }
    int last = 0;
    for (;;) {
      int st = 0;
      int w = wait(&st);
      if (w < 0)
        break;
      if (target > 0) {
        if (w == target) {
          if (st == -1)
            return 130;
          return st >= 0 ? (st & 0xff) : 128;
        }
      } else {
        last = st;
      }
    }
    if (target > 0)
      return 127;
    if (last == -1)
      return 130;
    return last >= 0 ? (last & 0xff) : 128;
  }
  out_nl_err("unknown builtin");
  return 1;
}

// ---------------------------------------------------------------------------
// Line execution and main loop
// ---------------------------------------------------------------------------

static int run_shell_line(int add_history) {
  // Trim trailing newline/CR.
  int n = str_len(line_buf);
  while (n > 0 && (line_buf[n - 1] == '\n' || line_buf[n - 1] == '\r'))
    line_buf[--n] = 0;
  // Leading empty line.
  int all_space = 1;
  for (int i = 0; i < n; i++) {
    if (!is_space_ch(line_buf[i])) {
      all_space = 0;
      break;
    }
  }
  if (all_space)
    return last_status;

  if (add_history) {
    int he = history_expand();
    if (he < 0) {
      last_status = 1;
      return last_status;
    }
    if (he == 1) {
      // Show the expanded command on interactive terminals.
      if (have_tty && tty_raw_active) {
        write(2, line_buf, str_len(line_buf));
        write(2, "\n", 1);
      }
    }
    history_add(line_buf);
  }
  if (alias_expand_line() < 0) {
    last_status = 1;
    return last_status;
  }
  arena_used = 0;
  parse_error_flag = 0;
  parse_error_msg = "";
  if (tokenize_line(line_buf) < 0) {
    out_str(2, "sh: syntax error: ");
    out_str(2, parse_error_msg);
    out_str(2, "\n");
    last_status = 2;
    return last_status;
  }
  parse_pos = 0;
  Node *root = parse_list(0);
  if (!root || parse_error_flag) {
    out_str(2, "sh: syntax error: ");
    out_str(2, parse_error_msg[0] ? parse_error_msg : "near unexpected token");
    out_str(2, "\n");
    last_status = 2;
    return last_status;
  }
  if (tok_type() != T_EOF) {
    out_str(2, "sh: syntax error: unexpected token\n");
    last_status = 2;
    return last_status;
  }
  int st = eval(root);
  return st;
}

int main(int argc, char **argv) {
  shell_pid_val = getpid();
  init_vars();

  // Ensure standard descriptors are occupied in the standalone console case.
  for (int fd = open("console", O_RDWR); fd >= 0;) {
    if (fd >= 3) {
      close(fd);
      break;
    }
    fd = open("console", O_RDWR);
  }

  if (argc >= 3 && str_eq(argv[1], "-c")) {
    // Non-interactive command string.
    if (ioctl(0, TCGETS, &orig_termios) == 0)
      have_tty = 1;
    str_copy(line_buf, argv[2], sizeof(line_buf));
    int st = run_shell_line(0);
    if (have_tty && tty_raw_active)
      tty_restore_mode();
    exit(st & 0xff);
  }

  if (ioctl(0, TCGETS, &orig_termios) == 0) {
    have_tty = 1;
    struct vela_winsize ws;
    if (ioctl(0, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0)
      tty_cols = ws.ws_col;
    // Set the shell as the terminal foreground process for canonical
    // children; while editing input ISIG is off and Ctrl-C is handled by the
    // editor itself.
    tty_set_fg(shell_pid_val);
    tty_enter_raw();
  }

  for (;;) {
    int n;
    if (have_tty && tty_raw_active)
      n = read_line_raw();
    else
      n = read_line_plain();
    if (n < 0)
      break;
    if (n == 0)
      continue;
    (void)run_shell_line(1);
  }

  if (have_tty && tty_raw_active)
    tty_restore_mode();
  exit(last_status & 0xff);
}
