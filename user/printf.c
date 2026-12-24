#include "include/stat.h"
#include "include/types.h"
#include "user/user.h"

#include <stdarg.h>

static char digits[] = "0123456789ABCDEF";

static void putc(int fd, char c) { write(fd, &c, 1); }

static void put_pad(int fd, char c, int n) {
  while (n-- > 0)
    putc(fd, c);
}

static void print_uint(int fd, uint64 x, int base, int upper, int neg,
                       int width, int zero, int left, int prec, int alt_hex,
                       int plus) {
  char buf[32];
  int n = 0, i;
  const char *dig = upper ? "0123456789ABCDEF" : "0123456789abcdef";
  char sign = 0;
  char prefix[2];
  int plen = 0;

  if (neg)
    sign = '-';
  else if (plus)
    sign = '+';
  if (sign)
    prefix[plen++] = sign;
  if (alt_hex && x != 0) {
    prefix[plen++] = '0';
    prefix[plen++] = upper ? 'X' : 'x';
  }

  do {
    buf[n++] = dig[x % base];
    x /= base;
  } while (x != 0);

  int has_prec = prec >= 0;
  if (!has_prec)
    prec = 0;
  int zeros = (prec > n) ? prec - n : 0;
  if (zero && !left && !has_prec && width > plen + n + zeros)
    zeros = width - plen - n;
  int total = plen + zeros + n;

  if (!left && !(zero && !has_prec))
    put_pad(fd, ' ', width - total);
  for (i = 0; i < plen; i++)
    putc(fd, prefix[i]);
  put_pad(fd, '0', zeros);
  for (i = n - 1; i >= 0; i--)
    putc(fd, buf[i]);
  if (left)
    put_pad(fd, ' ', width - total);
}

static void print_ptr(int fd, uint64 x) {
  int i;
  putc(fd, '0');
  putc(fd, 'x');
  for (i = 0; i < 16; i++)
    putc(fd, digits[(x >> (60 - i * 4)) & 0xf]);
}

// Print to the given fd. Supports flags "-0+ #", field width, precision
// (for strings and integer minimum digits), length modifiers l/ll/z and
// conversions d i u x X o p c s %.
void vprintf(int fd, const char *fmt, va_list ap) {
  const char *p;

  for (p = fmt; *p; p++) {
    if (*p != '%') {
      putc(fd, *p);
      continue;
    }
    p++;
    if (*p == '%') {
      putc(fd, '%');
      continue;
    }

    int left = 0, zero = 0, plus = 0, space = 0, alt = 0;
    for (;; p++) {
      if (*p == '-') left = 1;
      else if (*p == '0') zero = 1;
      else if (*p == '+') plus = 1;
      else if (*p == ' ') space = 1;
      else if (*p == '#') alt = 1;
      else break;
    }
    int width = 0;
    while (*p >= '0' && *p <= '9') {
      width = width * 10 + (*p - '0');
      p++;
    }
    int prec = -1;
    if (*p == '.') {
      p++;
      prec = 0;
      while (*p >= '0' && *p <= '9') {
        prec = prec * 10 + (*p - '0');
        p++;
      }
    }
    int lng = 0;
    while (*p == 'l' || *p == 'z') {
      if (*p == 'l')
        lng++;
      else
        lng = 1;
      p++;
    }
    char conv = *p;
    if (!conv)
      break;

    if (conv == 'd' || conv == 'i') {
      long long v;
      if (lng >= 2)
        v = va_arg(ap, long long);
      else if (lng == 1)
        v = va_arg(ap, long);
      else
        v = va_arg(ap, int);
      int neg = v < 0;
      uint64 mag = neg ? (uint64)(-(v + 1)) + 1 : (uint64)v;
      print_uint(fd, mag, 10, 0, neg, width, zero, left, prec, 0,
                 plus || space);
    } else if (conv == 'u' || conv == 'x' || conv == 'X' || conv == 'o') {
      uint64 v;
      if (lng >= 2)
        v = va_arg(ap, unsigned long long);
      else if (lng == 1)
        v = va_arg(ap, unsigned long);
      else
        v = va_arg(ap, unsigned int);
      int base = (conv == 'o') ? 8 : ((conv == 'u') ? 10 : 16);
      print_uint(fd, v, base, conv == 'X', 0, width, zero, left, prec,
                 (conv == 'x' || conv == 'X') && alt, 0);
    } else if (conv == 'p') {
      print_ptr(fd, va_arg(ap, uint64));
    } else if (conv == 'c') {
      char c = (char)va_arg(ap, int);
      int pad = width > 1 ? width - 1 : 0;
      if (!left)
        put_pad(fd, ' ', pad);
      putc(fd, c);
      if (left)
        put_pad(fd, ' ', pad);
    } else if (conv == 's') {
      char *s = va_arg(ap, char *);
      int len, i;
      if (s == 0)
        s = "(null)";
      len = strlen(s);
      if (prec >= 0 && prec < len)
        len = prec;
      if (!left)
        put_pad(fd, ' ', width - len);
      for (i = 0; i < len; i++)
        putc(fd, s[i]);
      if (left)
        put_pad(fd, ' ', width - len);
    } else {
      // Unknown % sequence: print it literally.
      putc(fd, '%');
      putc(fd, conv);
    }
  }
}

void fprintf(int fd, const char *fmt, ...) {
  va_list ap;

  va_start(ap, fmt);
  vprintf(fd, fmt, ap);
}

void printf(const char *fmt, ...) {
  va_list ap;

  va_start(ap, fmt);
  vprintf(1, fmt, ap);
}
