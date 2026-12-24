// Shell.

#include "include/fcntl.h"
#include "include/types.h"
#include "user/user.h"

// Parsed command representation
#define EXEC 1
#define REDIR 2
#define PIPE 3
#define LIST 4
#define BACK 5

#define MAXARGS 10

struct cmd {
  int type;
};

struct execcmd {
  int type;
  char *argv[MAXARGS];
  char *eargv[MAXARGS];
};

struct redircmd {
  int type;
  struct cmd *cmd;
  char *file;
  char *efile;
  int mode;
  int fd;
};

struct pipecmd {
  int type;
  struct cmd *left;
  struct cmd *right;
};

struct listcmd {
  int type;
  struct cmd *left;
  struct cmd *right;
};

struct backcmd {
  int type;
  struct cmd *cmd;
};

int fork1(void); // Fork but panics on failure.
void panic(char *);
struct cmd *parsecmd(char *);
void runcmd(struct cmd *) __attribute__((noreturn));

// Execute cmd.  Never returns.
void runcmd(struct cmd *cmd) {
  int p[2];
  struct backcmd *bcmd;
  struct execcmd *ecmd;
  struct listcmd *lcmd;
  struct pipecmd *pcmd;
  struct redircmd *rcmd;

  if (cmd == 0)
    exit(1);

  switch (cmd->type) {
  default:
    panic("runcmd");

  case EXEC:
    ecmd = (struct execcmd *)cmd;
    if (ecmd->argv[0] == 0)
      exit(1);
    exec(ecmd->argv[0], ecmd->argv);
    // PATH-like fallback: all system binaries live in "/", so commands remain
    // usable after "cd" into another directory.
    if (strchr(ecmd->argv[0], '/') == 0) {
      char path[128];
      int k = 0;
      path[k++] = '/';
      while (ecmd->argv[0][k - 1] && k < (int)sizeof(path) - 1) {
        path[k] = ecmd->argv[0][k - 1];
        k++;
      }
      path[k] = 0;
      exec(path, ecmd->argv);
    }
    fprintf(2, "sh: %s: not found\n", ecmd->argv[0]);
    exit(127);
    break;

  case REDIR:
    rcmd = (struct redircmd *)cmd;
    close(rcmd->fd);
    if (open(rcmd->file, rcmd->mode) < 0) {
      fprintf(2, "open %s failed\n", rcmd->file);
      exit(1);
    }
    runcmd(rcmd->cmd);
    break;

  case LIST:
    lcmd = (struct listcmd *)cmd;
    if (fork1() == 0)
      runcmd(lcmd->left);
    wait(0);
    runcmd(lcmd->right);
    break;

  case PIPE:
    pcmd = (struct pipecmd *)cmd;
    if (pipe(p) < 0)
      panic("pipe");
    if (fork1() == 0) {
      close(1);
      dup(p[1]);
      close(p[0]);
      close(p[1]);
      runcmd(pcmd->left);
    }
    if (fork1() == 0) {
      close(0);
      dup(p[0]);
      close(p[0]);
      close(p[1]);
      runcmd(pcmd->right);
    }
    close(p[0]);
    close(p[1]);
    wait(0);
    wait(0);
    break;

  case BACK:
    bcmd = (struct backcmd *)cmd;
    if (fork1() == 0)
      runcmd(bcmd->cmd);
    break;
  }
  exit(0);
}

#define HIST_MAX 16
#define LINE_MAX 256

static char cwd[128] = "/";
static char prev_cwd[128] = "/";
static char history[HIST_MAX][LINE_MAX];
static int hist_count = 0;

static void str_copy_n(char *dst, const char *src, int max) {
  int i = 0;
  if (max <= 0)
    return;
  while (src[i] && i < max - 1) {
    dst[i] = src[i];
    i++;
  }
  dst[i] = 0;
}

// Resolve base + path into a normalized absolute path (handles "." and "..").
static void path_resolve(const char *base, const char *path, char *out, int outmax) {
  char work[256];
  int n = 0, i = 0, j, olen = 0;

  if (path[0] == '/') {
    str_copy_n(work, path, sizeof(work));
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

static void history_add(const char *line) {
  int n = strlen(line);
  int i;
  while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r'))
    n--;
  if (n == 0)
    return;
  if (hist_count == HIST_MAX) {
    for (i = 1; i < HIST_MAX; i++)
      str_copy_n(history[i - 1], history[i], LINE_MAX);
    hist_count--;
  }
  if (n >= LINE_MAX)
    n = LINE_MAX - 1;
  for (i = 0; i < n; i++)
    history[hist_count][i] = line[i];
  history[hist_count][n] = 0;
  hist_count++;
}

static void print_history(void) {
  int i;
  for (i = 0; i < hist_count; i++)
    printf("%3d  %s\n", i + 1, history[i]);
}

static void print_help(void) {
  printf("xv6-zig shell\n");
  printf("builtins: cd [dir|-]  pwd  exit  clear  history  help  true  false\n");
  printf("commands: ls cat cp touch mkdir rm ln grep wc echo\n");
  printf("          ps top free df uptime uname sleep kill hostname whoami\n");
  printf("syntax: cmd1 ; cmd2 | pipe > file >> file < file & (background)\n");
  printf("history expansion: !! (last command), !N (history entry N)\n");
}

static char *skip_spaces(char *p) {
  while (*p == ' ' || *p == '\t')
    p++;
  return p;
}

static int is_word_char(char c) {
  return c && c != ' ' && c != '\t' && c != '\n' && c != '\r' && c != ';' &&
         c != '|' && c != '&' && c != '<' && c != '>' && c != '(' && c != ')';
}

// Handle shell builtins that must run in the shell process itself.
// Returns 1 if the line was consumed.
static int builtin(char *line) {
  char *p = skip_spaces(line);
  char cmd[24];
  int n = 0, i;
  while (is_word_char(p[n]) && n < (int)sizeof(cmd) - 1) {
    cmd[n] = p[n];
    n++;
  }
  cmd[n] = 0;

  // Only treat as builtin if the command word is not followed by shell
  // metacharacters that would turn it into a compound command.
  char *rest = skip_spaces(p + n);
  int is_simple = (*rest == 0 || *rest == '\n' || *rest == '\r');
  if (*rest && !is_simple) {
    // Allow builtins with arguments; reject if metacharacters appear after args.
    char *scan = rest;
    while (*scan && *scan != '\n' && *scan != '\r') {
      if (*scan == ';' || *scan == '|' || *scan == '&' || *scan == '<' || *scan == '>' ||
          *scan == '(' || *scan == ')')
        return 0;
      scan++;
    }
  }

  if (strcmp(cmd, "exit") == 0 || strcmp(cmd, "logout") == 0) {
    exit(0);
  }
  if (strcmp(cmd, "pwd") == 0) {
    printf("%s\n", cwd);
    return 1;
  }
  if (strcmp(cmd, "clear") == 0) {
    write(1, "\033[2J\033[H", 7);
    return 1;
  }
  if (strcmp(cmd, "history") == 0) {
    print_history();
    return 1;
  }
  if (strcmp(cmd, "help") == 0) {
    print_help();
    return 1;
  }
  if (strcmp(cmd, "true") == 0 || strcmp(cmd, "false") == 0) {
    return 1;
  }
  if (strcmp(cmd, "cd") == 0) {
    char arg[128];
    char target[128];
    int k = 0;
    char *a = rest;
    int show = 0;
    if (*a == 0 || *a == '\n' || *a == '\r') {
      str_copy_n(arg, "/", sizeof(arg));
      show = 1;
    } else {
      while (*a && *a != ' ' && *a != '\t' && *a != '\n' && *a != '\r' && k < (int)sizeof(arg) - 1)
        arg[k++] = *a++;
      arg[k] = 0;
      if (strcmp(arg, "-") == 0) {
        str_copy_n(arg, prev_cwd, sizeof(arg));
        show = 1;
      }
    }
    path_resolve(cwd, arg, target, sizeof(target));
    if (chdir(target) < 0) {
      printf("cd: %s: no such directory\n", arg);
      return 1;
    }
    str_copy_n(prev_cwd, cwd, sizeof(prev_cwd));
    str_copy_n(cwd, target, sizeof(cwd));
    if (show)
      printf("%s\n", cwd);
    return 1;
  }
  // Avoid unused warnings for variables only used in some branches.
  (void)i;
  return 0;
}

int getcmd(char *buf, int nbuf) {
  char prompt[200];
  int n = 0, i = 0;
  const char *prefix = "root@xv6:";
  const char *suffix = "# ";
  while (prefix[n] && n < (int)sizeof(prompt) - 1) {
    prompt[n] = prefix[n];
    n++;
  }
  while (cwd[i] && n < (int)sizeof(prompt) - 1) {
    prompt[n++] = cwd[i++];
  }
  i = 0;
  while (suffix[i] && n < (int)sizeof(prompt) - 1) {
    prompt[n++] = suffix[i++];
  }
  prompt[n] = 0;
  write(2, prompt, n);

  memset(buf, 0, nbuf);
  gets(buf, nbuf);
  if (buf[0] == 0) // EOF
    return -1;
  return 0;
}

int main(int argc, char **argv) {
  static char buf[LINE_MAX];
  int fd, n;

  // Non-interactive mode for sshd "exec" requests: sh -c "command".
  if (argc >= 3 && strcmp(argv[1], "-c") == 0) {
    if (builtin(argv[2]))
      exit(0);
    if (fork1() == 0)
      runcmd(parsecmd(argv[2]));
    wait(0);
    exit(0);
  }

  // Ensure that three file descriptors are open.
  while ((fd = open("console", O_RDWR)) >= 0) {
    if (fd >= 3) {
      close(fd);
      break;
    }
  }

  // Interactive shell loop.
  while (getcmd(buf, sizeof(buf)) >= 0) {
    char *line = skip_spaces(buf);

    // Ignore blank lines.
    if (*line == 0 || *line == '\n' || *line == '\r')
      continue;

    // History expansion: "!!" or "!N".
    if (line[0] == '!' && line[1] == '!' &&
        (line[2] == 0 || line[2] == '\n' || line[2] == '\r' || line[2] == ' ')) {
      if (hist_count == 0) {
        printf("sh: no previous command\n");
        continue;
      }
      memset(buf, 0, sizeof(buf));
      str_copy_n(buf, history[hist_count - 1], sizeof(buf));
      n = strlen(buf);
      if (n < (int)sizeof(buf) - 1) {
        buf[n++] = '\n';
        buf[n] = 0;
      }
      line = buf;
    } else if (line[0] == '!' && line[1] >= '0' && line[1] <= '9') {
      int idx = 0;
      char *q = line + 1;
      while (*q >= '0' && *q <= '9') {
        idx = idx * 10 + (*q - '0');
        q++;
      }
      if (idx < 1 || idx > hist_count) {
        printf("sh: !%d: event not found\n", idx);
        continue;
      }
      memset(buf, 0, sizeof(buf));
      str_copy_n(buf, history[idx - 1], sizeof(buf));
      n = strlen(buf);
      if (n < (int)sizeof(buf) - 1) {
        buf[n++] = '\n';
        buf[n] = 0;
      }
      line = buf;
    }

    history_add(line);
    if (builtin(line))
      continue;
    if (fork1() == 0)
      runcmd(parsecmd(line));
    wait(0);
  }
  exit(0);
}

void panic(char *s) {
  fprintf(2, "%s\n", s);
  exit(1);
}

int fork1(void) {
  int pid;

  pid = fork();
  if (pid == -1)
    panic("fork");
  return pid;
}

// PAGEBREAK!
//  Constructors

struct cmd *execcmd(void) {
  struct execcmd *cmd;

  cmd = malloc(sizeof(*cmd));
  memset(cmd, 0, sizeof(*cmd));
  cmd->type = EXEC;
  return (struct cmd *)cmd;
}

struct cmd *redircmd(struct cmd *subcmd, char *file, char *efile, int mode,
                     int fd) {
  struct redircmd *cmd;

  cmd = malloc(sizeof(*cmd));
  memset(cmd, 0, sizeof(*cmd));
  cmd->type = REDIR;
  cmd->cmd = subcmd;
  cmd->file = file;
  cmd->efile = efile;
  cmd->mode = mode;
  cmd->fd = fd;
  return (struct cmd *)cmd;
}

struct cmd *pipecmd(struct cmd *left, struct cmd *right) {
  struct pipecmd *cmd;

  cmd = malloc(sizeof(*cmd));
  memset(cmd, 0, sizeof(*cmd));
  cmd->type = PIPE;
  cmd->left = left;
  cmd->right = right;
  return (struct cmd *)cmd;
}

struct cmd *listcmd(struct cmd *left, struct cmd *right) {
  struct listcmd *cmd;

  cmd = malloc(sizeof(*cmd));
  memset(cmd, 0, sizeof(*cmd));
  cmd->type = LIST;
  cmd->left = left;
  cmd->right = right;
  return (struct cmd *)cmd;
}

struct cmd *backcmd(struct cmd *subcmd) {
  struct backcmd *cmd;

  cmd = malloc(sizeof(*cmd));
  memset(cmd, 0, sizeof(*cmd));
  cmd->type = BACK;
  cmd->cmd = subcmd;
  return (struct cmd *)cmd;
}
// PAGEBREAK!
//  Parsing

char whitespace[] = " \t\r\n\v";
char symbols[] = "<|>&;()";

int gettoken(char **ps, char *es, char **q, char **eq) {
  char *s;
  int ret;

  s = *ps;
  while (s < es && strchr(whitespace, *s))
    s++;
  if (q)
    *q = s;
  ret = *s;
  switch (*s) {
  case 0:
    break;
  case '|':
  case '(':
  case ')':
  case ';':
  case '&':
  case '<':
    s++;
    break;
  case '>':
    s++;
    if (*s == '>') {
      ret = '+';
      s++;
    }
    break;
  default:
    ret = 'a';
    while (s < es && !strchr(whitespace, *s) && !strchr(symbols, *s))
      s++;
    break;
  }
  if (eq)
    *eq = s;

  while (s < es && strchr(whitespace, *s))
    s++;
  *ps = s;
  return ret;
}

int peek(char **ps, char *es, char *toks) {
  char *s;

  s = *ps;
  while (s < es && strchr(whitespace, *s))
    s++;
  *ps = s;
  return *s && strchr(toks, *s);
}

struct cmd *parseline(char **, char *);
struct cmd *parsepipe(char **, char *);
struct cmd *parseexec(char **, char *);
struct cmd *nulterminate(struct cmd *);

struct cmd *parsecmd(char *s) {
  char *es;
  struct cmd *cmd;

  es = s + strlen(s);
  cmd = parseline(&s, es);
  peek(&s, es, "");
  if (s != es) {
    fprintf(2, "leftovers: %s\n", s);
    panic("syntax");
  }
  nulterminate(cmd);
  return cmd;
}

struct cmd *parseline(char **ps, char *es) {
  struct cmd *cmd;

  cmd = parsepipe(ps, es);
  while (peek(ps, es, "&")) {
    gettoken(ps, es, 0, 0);
    cmd = backcmd(cmd);
  }
  if (peek(ps, es, ";")) {
    gettoken(ps, es, 0, 0);
    cmd = listcmd(cmd, parseline(ps, es));
  }
  return cmd;
}

struct cmd *parsepipe(char **ps, char *es) {
  struct cmd *cmd;

  cmd = parseexec(ps, es);
  if (peek(ps, es, "|")) {
    gettoken(ps, es, 0, 0);
    cmd = pipecmd(cmd, parsepipe(ps, es));
  }
  return cmd;
}

struct cmd *parseredirs(struct cmd *cmd, char **ps, char *es) {
  int tok;
  char *q, *eq;

  while (peek(ps, es, "<>")) {
    tok = gettoken(ps, es, 0, 0);
    if (gettoken(ps, es, &q, &eq) != 'a')
      panic("missing file for redirection");
    switch (tok) {
    case '<':
      cmd = redircmd(cmd, q, eq, O_RDONLY, 0);
      break;
    case '>':
      cmd = redircmd(cmd, q, eq, O_WRONLY | O_CREATE | O_TRUNC, 1);
      break;
    case '+': // >>
      cmd = redircmd(cmd, q, eq, O_WRONLY | O_CREATE, 1);
      break;
    }
  }
  return cmd;
}

struct cmd *parseblock(char **ps, char *es) {
  struct cmd *cmd;

  if (!peek(ps, es, "("))
    panic("parseblock");
  gettoken(ps, es, 0, 0);
  cmd = parseline(ps, es);
  if (!peek(ps, es, ")"))
    panic("syntax - missing )");
  gettoken(ps, es, 0, 0);
  cmd = parseredirs(cmd, ps, es);
  return cmd;
}

struct cmd *parseexec(char **ps, char *es) {
  char *q, *eq;
  int tok, argc;
  struct execcmd *cmd;
  struct cmd *ret;

  if (peek(ps, es, "("))
    return parseblock(ps, es);

  ret = execcmd();
  cmd = (struct execcmd *)ret;

  argc = 0;
  ret = parseredirs(ret, ps, es);
  while (!peek(ps, es, "|)&;")) {
    if ((tok = gettoken(ps, es, &q, &eq)) == 0)
      break;
    if (tok != 'a')
      panic("syntax");
    cmd->argv[argc] = q;
    cmd->eargv[argc] = eq;
    argc++;
    if (argc >= MAXARGS)
      panic("too many args");
    ret = parseredirs(ret, ps, es);
  }
  cmd->argv[argc] = 0;
  cmd->eargv[argc] = 0;
  return ret;
}

// NUL-terminate all the counted strings.
struct cmd *nulterminate(struct cmd *cmd) {
  int i;
  struct backcmd *bcmd;
  struct execcmd *ecmd;
  struct listcmd *lcmd;
  struct pipecmd *pcmd;
  struct redircmd *rcmd;

  if (cmd == 0)
    return 0;

  switch (cmd->type) {
  case EXEC:
    ecmd = (struct execcmd *)cmd;
    for (i = 0; ecmd->argv[i]; i++)
      *ecmd->eargv[i] = 0;
    break;

  case REDIR:
    rcmd = (struct redircmd *)cmd;
    nulterminate(rcmd->cmd);
    *rcmd->efile = 0;
    break;

  case PIPE:
    pcmd = (struct pipecmd *)cmd;
    nulterminate(pcmd->left);
    nulterminate(pcmd->right);
    break;

  case LIST:
    lcmd = (struct listcmd *)cmd;
    nulterminate(lcmd->left);
    nulterminate(lcmd->right);
    break;

  case BACK:
    bcmd = (struct backcmd *)cmd;
    nulterminate(bcmd->cmd);
    break;
  }
  return cmd;
}
