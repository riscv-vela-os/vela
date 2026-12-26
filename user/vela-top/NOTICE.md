# vela-top (Vela OS native build)

The UI, data model, layout, formatter, history ring and graph modules are
vendored from the `riscv-vela-os/vela-top` repository (version 0.1.0, MIT
License; see LICENSE).

Vela-specific additions replace the Linux `/proc` and libc layers:

* `backend.zig` collects metrics through the kernel `meminfo`, `procinfo` and
  `fsinfo` syscalls.
* `terminal.zig` implements raw-mode PTY I/O with Vela's `ioctl`, `poll`,
  `read` and `write` syscalls.
* `vela_sys.zig` / `vela_alloc.zig` provide the syscall ABI and an
  sbrk-backed allocator (software floating-point, 3-page user stack).
* `main.zig` is the freestanding Vela entry point.
