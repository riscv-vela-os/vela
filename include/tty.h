#ifndef VELA_TTY_H
#define VELA_TTY_H

// Linux asm-generic ioctl numbers and the subset of termios/ioctl used by
// Vela's PTYs.  Kept numerically compatible with Linux for the ported tools.
#define TCGETS      0x5401
#define TCSETS      0x5402
#define TCSETSW     0x5403
#define TCSETSF     0x5404
#define TIOCGPGRP   0x540f
#define TIOCSPGRP   0x5410
#define TIOCGWINSZ  0x5413
#define TIOCSWINSZ  0x5414

#define ICANON      0x0002
#define ECHO        0x0008
#define ISIG        0x0001

struct vela_winsize {
  unsigned short ws_row;
  unsigned short ws_col;
  unsigned short ws_xpixel;
  unsigned short ws_ypixel;
};

struct vela_termios {
  unsigned int c_iflag;
  unsigned int c_oflag;
  unsigned int c_cflag;
  unsigned int c_lflag;
  unsigned char c_line;
  unsigned char c_cc[19];
};

#endif
