//! Milk-V Duo (CV1800B) blue user LED.
//!
//! Per the official Duo documentation the blue LED is wired to GPIOC24
//! (Linux sysfs GPIO 440, "GP25" in the pinmux tool) and blinks while the
//! system is running.  The official rootfs does this from `blink.sh`; vela
//! embeds its own rootfs and does not run that script, so we implement the
//! same 0.5 s heartbeat in the kernel.  Beyond matching the official board
//! behaviour this gives a visual sign of life even when USB is not attached.

const memlayout = @import("../memlayout.zig");
const platform = @import("../platform.zig");

const led_bit: u32 = 1 << 24; // GPIOC24 (PAD_AUD_AOUTR)
const pinmux_gp25: u32 = 3; // pinmux value for GP25/GP25 (from duo-pinmux)
const pinmux_off: u64 = 0x12c;
const gpio_dr_off: u64 = 0x000;
const gpio_ddr_off: u64 = 0x004;

var initialized: bool = false;
var led_on: bool = false;
var tick_count: u32 = 0;

inline fn rd(addr: u64) u32 {
    return @as(*volatile u32, @ptrFromInt(addr)).*;
}
inline fn wr(addr: u64, value: u32) void {
    @as(*volatile u32, @ptrFromInt(addr)).* = value;
}

fn setState(on: bool) void {
    const dr = memlayout.gpioc + gpio_dr_off;
    if (on) {
        wr(dr, rd(dr) | led_bit);
    } else {
        wr(dr, rd(dr) & ~led_bit);
    }
    led_on = on;
}

pub fn init() void {
    if (!platform.is_duo64) return;
    // The Linux clock driver marks AXI6 and the APB/GPIO gates CLK_IS_CRITICAL
    // (CLK_EN_2 bit2; CLK_EN_0 bits 29/30/31).  Enable them explicitly since
    // vela does not run the Linux CCF.
    const clk_en0 = platform.clk_base + 0x00;
    const clk_en2 = platform.clk_base + 0x08;
    wr(clk_en2, rd(clk_en2) | (1 << 2));
    wr(clk_en0, rd(clk_en0) | (1 << 29) | (1 << 30) | (1 << 31));

    // Select GPIO function on PAD_AUD_AOUTR (GP25) and make GPIOC24 an output.
    const pm = memlayout.pinmux + pinmux_off;
    wr(pm, (rd(pm) & ~@as(u32, 0xf)) | pinmux_gp25);
    const ddr = memlayout.gpioc + gpio_ddr_off;
    wr(ddr, rd(ddr) | led_bit);
    setState(true);
    initialized = true;
}

/// Called from the 10 ms timer tick on CPU 0; toggles every 50 ticks (500 ms)
/// to match the official rootfs blink.sh cadence.
pub fn tick() void {
    if (!initialized) return;
    tick_count +%= 1;
    if (tick_count >= 50) {
        tick_count = 0;
        setState(!led_on);
    }
}
