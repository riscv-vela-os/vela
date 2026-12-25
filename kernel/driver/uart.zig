const std = @import("std");

const console = @import("../console.zig");
const diag = @import("../diag.zig");
const SpinLock = @import("../lock/SpinLock.zig");
const memlayout = @import("../memlayout.zig");
const platform = @import("../platform.zig");
const Process = @import("../process/Process.zig");
const riscv = @import("../riscv.zig");

// 16550 / DesignWare APB UART register indices.
// Some registers have different meanings for read vs write.
// See http://byterunner.com/16550.html
const rhr: u64 = 0; // Receive Holding Register (read)
const thr: u64 = 0; // Transmit Holding Register (write)
const ier: u64 = 1; // Interrupt Enable Register
const ier_rx_enable: u8 = 1 << 0;
const ier_tx_enable: u8 = 1 << 1;
const fcr: u64 = 2; // FIFO Control Register (write)
const fcr_fifo_enable: u8 = 1 << 0;
const fcr_fifo_clear: u8 = 3 << 1;
const isr: u64 = 2; // Interrupt Status Register (read)
const lcr: u64 = 3; // Line Control Register
const lcr_eight_bits: u8 = 3 << 0;
const lcr_baud_latch: u8 = 1 << 7;
const lsr: u64 = 5; // Line Status Register
const lsr_rx_ready: u8 = 1 << 0;
const lsr_tx_idle: u8 = 1 << 5;

// On the CV1800B/SG2002 the UART is a Synopsys DesignWare APB UART mapped with
// 32-bit registers at a 4-byte stride (reg-shift = 2).  On QEMU it is a plain
// byte-wide 16550A.  QEMU ignores the baud divisor, the Duo boards boot with
// UART0 already configured by FSBL/U-Boot at 115200 8N1.
inline fn regAddr(offset: u64) u64 {
    return memlayout.uart0 + (offset << platform.uart_reg_shift);
}

inline fn writeReg(offset: u64, value: u8) void {
    if (platform.uart_reg_width == 4) {
        const ptr: *volatile u32 = @ptrFromInt(regAddr(offset));
        ptr.* = value;
    } else {
        const ptr: *volatile u8 = @ptrFromInt(regAddr(offset));
        ptr.* = value;
    }
}

inline fn readReg(offset: u64) u8 {
    if (platform.uart_reg_width == 4) {
        const ptr: *volatile u32 = @ptrFromInt(regAddr(offset));
        return @truncate(ptr.*);
    } else {
        const ptr: *volatile u8 = @ptrFromInt(regAddr(offset));
        return ptr.*;
    }
}

const tx_buffer_size = 32;

var tx_lock: SpinLock = undefined;
var tx_buffer: [tx_buffer_size]u8 = @splat(0);
var tx_w: u64 = 0;
var tx_r: u64 = 0;

pub fn init() void {
    tx_lock.init("uart");

    if (platform.uart_needs_init) {
        // QEMU 16550A: program 38.4K baud (QEMU ignores the divisor) and 8N1.
        writeReg(ier, 0x00);
        writeReg(lcr, lcr_baud_latch);
        writeReg(0, 0x03);
        writeReg(1, 0x00);
        writeReg(lcr, lcr_eight_bits);
    }
    // On the Duo we deliberately keep the baud divisor programmed by FSBL.

    // reset and enable FIFO
    writeReg(fcr, fcr_fifo_enable | fcr_fifo_clear);

    // enable transmit and receive interrupts only when they are wired to the
    // PLIC.  Polled platforms (Duo, qemu-sbi) leave IER at zero and are
    // serviced from the timer tick instead.
    if (platform.uart_interrupts) {
        writeReg(ier, ier_tx_enable | ier_rx_enable);
    } else {
        writeReg(ier, 0x00);
    }

    // Drain any stale input bytes left over by the boot loader.
    while (readReg(lsr) & lsr_rx_ready != 0) _ = readReg(rhr);
}

/// Add a character to the output buffer and tell the UART to start sending if
/// it isn't already.  On polled platforms output is synchronous because there
/// is no transmit interrupt to drain the ring buffer.
pub fn putChar(char: u8) void {
    if (!platform.uart_interrupts) {
        tx_lock.acquire();
        defer tx_lock.release();
        putCharSync(char);
        return;
    }

    tx_lock.acquire();
    defer tx_lock.release();

    diag.checkPanicked();

    while (tx_w == tx_r + tx_buffer_size) {
        // buffer is full; wait for start() to open up space.
        Process.sleep(@intFromPtr(&tx_r), &tx_lock);
    }
    tx_buffer[tx_w % tx_buffer_size] = char;
    tx_w += 1;
    start();
}

/// Alternative version of putChar() that doesn't use interrupts, for kernel
/// printf(), echo and polled consoles.  Spins waiting for the UART's output
/// register to become empty.
pub fn putCharSync(char: u8) void {
    riscv.intrDisablePush();
    defer riscv.intrDisablePop();

    diag.checkPanicked();

    // wait for Transmit Holding Empty to be set in LSR.
    while ((readReg(lsr) & lsr_tx_idle) == 0) {}
    writeReg(thr, char);
}

/// If the UART is idle and a character is waiting in the transmit buffer, send
/// it.  Caller must hold tx_lock.  Called from both the top and bottom halves.
pub fn start() void {
    while (true) {
        if (tx_w == tx_r) {
            // transmit buffer is empty
            _ = readReg(isr);
            return;
        }

        if ((readReg(lsr) & lsr_tx_idle) == 0) {
            // the UART transmit holding register is full, so we cannot give it
            // another byte.  It will interrupt when it is ready for a new one.
            return;
        }

        const char = tx_buffer[tx_r % tx_buffer_size];
        tx_r += 1;

        // maybe putChar() is waiting for space in the buffer.
        Process.wakeUp(@intFromPtr(&tx_r));

        writeReg(thr, char);
    }
}

/// Read one input character from the UART.  Returns null if none is waiting.
pub fn getChar() ?u8 {
    if (readReg(lsr) & lsr_rx_ready != 0) {
        return readReg(rhr);
    } else {
        return null;
    }
}

/// Polled console backend: drain the RX FIFO into the console line discipline.
/// Called from every timer tick on platforms without UART interrupts.
pub fn poll() void {
    var drained: usize = 0;
    while (drained < 256) : (drained += 1) {
        if (getChar()) |char| {
            console.intr(char);
        } else {
            break;
        }
    }
}

/// Handle a UART interrupt, raised because input has arrived, or the UART is
/// ready for more output, or both.  Called from devintr().
pub fn intr() void {
    while (true) {
        if (getChar()) |char| {
            console.intr(char);
        } else {
            break;
        }
    }

    tx_lock.acquire();
    defer tx_lock.release();

    start();
}
