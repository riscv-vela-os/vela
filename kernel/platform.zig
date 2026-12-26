//! Compile-time platform description.
//!
//! Five targets are supported:
//!   * `qemu`       - QEMU `virt` machine, kernel entered in M-mode at 0x80000000
//!                    (used for fast regression tests).
//!   * `qemu-sbi`   - QEMU `virt` + OpenSBI, kernel entered in S-mode at
//!                    0x80200000.  Exercises the exact same boot path / timer
//!                    model as the Duo boards without needing real hardware.
//!   * `qemu-ramdisk` - QEMU `virt` + OpenSBI with the embedded root filesystem.
//!   * `duo64`      - Milk-V Duo (Sophgo CV1800B, 64 MiB DRAM, T-Head C906).
//!   * `duo256`     - Milk-V Duo 256M (Sophgo SG2002, 256 MiB DRAM, T-Head C906).
//!
//! Everything board specific that is needed at compile time lives here so the
//! rest of the kernel stays platform independent.

const std = @import("std");
const build_options = @import("build_options");

pub const Platform = enum {
    qemu,
    @"qemu-sbi",
    /// QEMU + OpenSBI with the root filesystem embedded in the kernel, like
    /// the Duo builds.  Used to test the ramdisk boot path without hardware.
    @"qemu-ramdisk",
    /// Milk-V Duo (CV1800B, 64 MiB DRAM).
    duo64,
    /// Milk-V Duo 256M (SG2002, 256 MiB DRAM).
    duo256,
};

pub const platform: Platform = std.meta.stringToEnum(Platform, build_options.platform) orelse
    @compileError("unknown platform '" ++ build_options.platform ++ "'");

pub const is_duo64 = platform == .duo64;
pub const is_duo256 = platform == .duo256;
pub const is_duo = is_duo64 or is_duo256;
pub const is_qemu = !is_duo;
pub const is_qemu_ramdisk = platform == .@"qemu-ramdisk";

/// On the Duo the vendor FSBL loads OpenSBI + U-Boot, and U-Boot starts the
/// kernel in S-mode.  The kernel therefore may not touch M-mode CSRs.
pub const boot_s_mode = platform != .qemu;

/// Use the SBI TIME extension instead of the Sstc `stimecmp` CSR.
pub const use_sbi_timer = boot_s_mode;

/// Use the PLIC for UART/virtio interrupts.  The CV1800B/SG2002 PLIC uses a
/// T-Head specific context layout and we do not need it: the periodic timer
/// poller services UART and USB instead (see trap.clockIntr).
pub const use_plic = platform == .qemu;

/// Build the root file system image into the kernel (the Duo boards have no
/// virtio block device and xv6 has no SDHCI driver).
pub const use_ramdisk = is_duo or platform == .@"qemu-ramdisk";

/// Load the root file system from a virtio-mmio block device (QEMU only).
pub const use_virtio_disk = !use_ramdisk;

/// QEMU's virt machine has a virtio-mmio net device.  On the Duo we use the
/// DWC2 USB gadget controller (CDC-NCM by default, RNDIS optional).
pub const use_virtio_net = !is_duo;

/// USB network function used by the DWC2 gadget.  Official Milk-V Duo images
/// since V1.1.2 use CDC-NCM; RNDIS remains available with
/// `-Dduo-usb-net=rndis` for hosts/drivers that prefer it.
pub const DuoUsbNet = enum { ncm, rndis };
pub const duo_usb_net: DuoUsbNet = std.meta.stringToEnum(DuoUsbNet, build_options.duo_usb_net) orelse .ncm;

/// DWC2 USB device controller + CDC-NCM/RNDIS gadget on CV1800B/SG2002.
pub const use_dwc2_rndis = is_duo;

/// Kernel link / load address.  On S-mode builds the kernel starts at
/// 0x80200000, right after OpenSBI.  The Duo boot image keeps that aligned
/// base and reserves the first 64 bytes for the RISC-V `Image` header, so
/// `_entry` is linked at 0x80200040 (see asm/image_header.S and
/// tools/mkimage_riscv.py).
pub const kernel_base: u64 = if (boot_s_mode) 0x80200000 else 0x80000000;

/// Entry offset of the kernel payload after the 64-byte Image header.
pub const image_header_size: u64 = 0x40;

/// Top of physical memory managed by the page allocator.
///
/// * QEMU is started with 128 MiB (0x80000000..0x88000000).
/// * Duo 256M (SG2002): the official device tree memory node is
///   `0x80000000..0x8fe00000` (254 MiB); the top 2 MiB
///   `0x8fe00000..0x90000000` is the RTOS `fast_image` region and must not
///   be touched.  The 64 MiB that used to be left unused is now available
///   to the page allocator (U-Boot is no longer needed after boot and the
///   kernel ignores the FDT; OpenSBI lives below our 0x80200000 link base).
/// * Duo 64M (CV1800B): the official device tree exposes `0x80000000` with
///   size `0x3f40000` (63.25 MiB); the top `0xc0000` at `0x83f40000` is the
///   C906L FreeRTOS `fast_image` region and MUST NOT be touched.
pub const phy_stop: u64 = switch (platform) {
    .duo64 => 0x83f40000,
    .duo256 => 0x8fe00000,
    else => 0x88000000,
};

/// First hart id / smp layout.  Both Duo boards expose a single Linux-capable
/// C906 hart (the CV1800B's second C906L runs the vendor RTOS separately).
pub const max_cpus: usize = if (is_duo) 1 else 8;

// ---------------------------------------------------------------------------
// UART
// ---------------------------------------------------------------------------

/// CV1800B/SG2002 UART0 is a Synopsys DesignWare APB UART (16550 compatible
/// register set, but 32-bit registers with a stride of 4 bytes).  QEMU's virt
/// machine has a plain byte-wide 16550A.
pub const uart_base: u64 = if (is_duo) 0x04140000 else 0x10000000;
pub const uart_irq: u32 = if (is_duo) 44 else 10;
pub const uart_reg_shift: u5 = if (is_duo) 2 else 0;
pub const uart_reg_width: u8 = if (is_duo) 4 else 1;

/// The CV1800B/SG2002 UART clock is configured by FSBL/U-Boot for 115200 8N1.
/// Reprogramming the divisor with the wrong input clock is a classic way to
/// brick the console, so on the Duo boards we leave it alone.
pub const uart_needs_init = !is_duo;

/// Console input/output is interrupt driven on QEMU and polled from the timer
/// tick on the Duo (and on qemu-sbi, so that code path is tested too).
pub const uart_interrupts = use_plic;

// ---------------------------------------------------------------------------
// Interrupt controllers / timers
// ---------------------------------------------------------------------------

pub const clint_base: u64 = if (is_duo) 0x74000000 else 0x02000000;

pub const plic_base: u64 = if (is_duo) 0x70000000 else 0x0c000000;
pub const plic_size: u64 = if (is_duo) 0x04000000 else 0x04000000;

/// QEMU virt timebase is 10 MHz; CV1800B and SG2002 are both 25 MHz.  A 10 ms
/// tick gives responsive networking/console polling without making timer
/// interrupts dominant.
pub const tick_cycles: u64 = if (is_duo) 250_000 else 100_000;

// ---------------------------------------------------------------------------
// virtio-mmio slots (QEMU)
// ---------------------------------------------------------------------------

pub const virtio_disk_base: u64 = 0x10001000;
pub const virtio_disk_irq: u32 = 1;
pub const virtio_net_base: u64 = 0x10002000;
pub const virtio_net_irq: u32 = 2;

// ---------------------------------------------------------------------------
// CV1800B / SG2002 USB gadget (DWC2)
// ---------------------------------------------------------------------------

pub const dwc2_base: u64 = 0x04340000;
pub const dwc2_irq: u32 = 30;
/// SDHCI host controller for the microSD slot (cv-sd@4310000).
pub const sdhci_base: u64 = 0x04310000;
/// syscon block holding the USB2 PHY control register.
pub const usbphy_syscon: u64 = 0x03000000;
pub const usbphy_offset: u64 = 0x48;
/// Clock gate / bypass controller (CLK_EN_*, CLK_BYP_*).  CLK_BYP bits select
/// the 25 MHz XTAL bypass when set; they must be 0 for PLL-derived clocks.
pub const clk_base: u64 = 0x03002000;
/// Reset controller (Linux reset-simple active_low: 0 = asserted, 1 = released).
pub const rst_base: u64 = 0x03003000;

// ---------------------------------------------------------------------------
// Network defaults
// ---------------------------------------------------------------------------

pub const net_ip: [4]u8 = if (is_duo) .{ 192, 168, 42, 1 } else .{ 10, 0, 2, 15 };
pub const net_mask: [4]u8 = if (is_duo) .{ 255, 255, 255, 0 } else .{ 255, 255, 255, 0 };
pub const net_gw: [4]u8 = if (is_duo) .{ 192, 168, 42, 1 } else .{ 10, 0, 2, 2 };
/// Locally administered MAC used when the NIC does not provide one.
pub const net_mac: [6]u8 = if (is_duo)
    .{ 0x02, 0x52, 0x4e, 0x44, 0x53, 0x01 } // "RNDS"
else
    .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };
