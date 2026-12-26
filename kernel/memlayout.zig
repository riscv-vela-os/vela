//! Physical memory layout and platform constants.
//!
//! Board specific addresses come from `platform.zig`; the names below are kept
//! stable because the rest of the kernel imports them from here.
//!
//! QEMU virt layout:
//!   00001000 -- boot ROM
//!   02000000 -- CLINT
//!   0C000000 -- PLIC
//!   10000000 -- uart0
//!   10001000 -- virtio-mmio slot 0 (disk)
//!   10002000 -- virtio-mmio slot 1 (net)
//!   80000000 -- RAM (kernel loaded here in M-mode, or 0x80200000 after OpenSBI)
//!
//! Milk-V Duo (CV1800B, 64 MiB) and Duo 256M (SG2002, 256 MiB) layout:
//!   03000000 -- syscon / USB PHY (PHY control at +0x48)
//!   03002000 -- clock gates / bypass
//!   03003000 -- reset controller
//!   04140000 -- UART0 (DesignWare APB UART, 32-bit regs, stride 4)
//!   04310000 -- SDHCI0
//!   04340000 -- DWC2 USB OTG controller
//!   70000000 -- PLIC (T-Head variant)
//!   74000000 -- CLINT (timebase 25 MHz)
//!   80000000 -- DRAM (OpenSBI at 0x80000000, kernel linked at 0x80200000)
//!               Duo 64M: usable memory ends at 0x83f40000 (top 0xc0000 is
//!               C906L FreeRTOS); Duo 256M: usable memory ends at 0x8fe00000
//!               (top 2 MiB is RTOS fast_image).

const riscv = @import("riscv.zig");
const platform = @import("platform.zig");

// ---------------------------------------------------------------------------
// Board constants
// ---------------------------------------------------------------------------

pub const uart0 = platform.uart_base;
pub const uart0_irq = platform.uart_irq;

/// Legacy virtio-mmio slot 0 (disk on QEMU).
pub const virtio0 = platform.virtio_disk_base;
pub const virtio0_irq = platform.virtio_disk_irq;

/// Legacy virtio-mmio slot 1 (network on QEMU).
pub const virtio_net = platform.virtio_net_base;
pub const virtio_net_irq = platform.virtio_net_irq;

// CLINT.  Only used on the M-mode QEMU build; the S-mode builds use SBI TIME
// or Sstc and never touch CLINT directly.
pub const clint = platform.clint_base;
pub inline fn clintMtimecmp(hartid: u64) *u64 {
    return @ptrFromInt(clint + 0x4000 + 8 * hartid);
}
pub const clint_mtime: *u64 = @ptrFromInt(clint + 0xBFF8);

// Platform-level interrupt controller.  Layout below is the SiFive/QEMU one,
// used only when platform.use_plic is true.
pub const plic = platform.plic_base;
pub const plic_size = platform.plic_size;
pub const plic_priority = plic + 0x0;
pub const plic_pending = plic + 0x1000;
pub inline fn plicSEnable(hart: u64) u64 {
    return plic + 0x2080 + hart * 0x100;
}
pub inline fn plicSPriority(hart: u64) u64 {
    return plic +% 0x201000 +% (hart *% 0x2000);
}
pub inline fn plicSClaim(hart: u64) u64 {
    return plic +% 0x201004 +% (hart *% 0x2000);
}

// CV1800B/SG2002 USB OTG (DWC2), SDHCI host and USB PHY syscon.
pub const dwc2 = platform.dwc2_base;
pub const sdhci = platform.sdhci_base;
pub const usbphy_syscon = platform.usbphy_syscon;
pub const usbphy_offset = platform.usbphy_offset;

// CV1800B pinmux and GPIO port C (blue LED GPIOC24 / sysfs GPIO 440).
pub const pinmux = 0x03001000;
pub const gpioc = 0x03022000;

// Physical memory managed by the page allocator.
pub const kernel_base = platform.kernel_base;
pub const phy_stop = platform.phy_stop;

// Map the trampoline page to the highest address, in both user and kernel
// space.
pub const trampoline: u64 = riscv.max_va - @as(u64, riscv.pg_size);

// Map kernel stacks beneath the trampoline, each preceded by an invalid
// guard page.  Four pages per process: the SSH/network syscall paths use
// noticeably more kernel stack than stock xv6.
pub const kernel_stack_pages: u64 = 4;
pub inline fn kernelStack(proc_index: u64) u64 {
    return trampoline - (kernel_stack_pages + proc_index * (kernel_stack_pages + 1)) * riscv.pg_size;
}

// The user trapframe sits just below the trampoline (in the user page table
// only; kernel stacks start at the same virtual address in the kernel map).
pub const trap_frame: u64 = trampoline - riscv.pg_size;
