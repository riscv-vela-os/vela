# vela-ed (Vela OS native build)

The editor model, buffer, undo history, input decoder, Unicode helpers,
syntax highlighter, renderer and screen modules are vendored from the
`riscv-vela-os/vela-ed` repository (version 0.1.0, MIT License; see LICENSE).

Vela-specific additions replace the libc/Linux layers:

* `file.zig` implements loading and atomic save-then-rename through Vela
  syscalls (no libc, no `statx`/`fsync` in the kernel; rename is regular-file
  atomic).
* `terminal.zig` implements raw-mode PTY control, alternate screen, window
  size queries and poll-based input with Vela syscalls.
* `vela_sys.zig` / `vela_alloc.zig` provide the syscall ABI and an
  sbrk-backed allocator; the vendored renderer's token/match scratch buffers
  are module globals to fit the 3-page user stack.
* `main.zig` is the freestanding Vela entry point (software floating-point).
