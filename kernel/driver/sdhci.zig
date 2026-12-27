//! CV1800B/SG2002 SDHCI (DesignWare MSHC) PIO driver for the microSD slot.
//!
//! Only single-block PIO (512-byte sectors) is used; no DMA or interrupts are
//! required.  Every wait is bounded and any failure leaves the controller
//! resettable.  Boot uses the card only as an optional persistent root disk:
//! if probing fails or partition 2 does not contain a compatible Vela
//! filesystem, `disk.zig` transparently falls back to the embedded RAM disk.
//!
//! Board-specific bring-up follows the vendor CV180x/CV181x SD sequence:
//! select the 375 MHz SD PLL, power the 3.3 V slot switch, mux the SDIO0 pads
//! (different pinmux offsets on CV1800B vs SG2002), reset the controller, then
//! program the vendor MSHC/PHY registers at 0x200/0x240/0x24C.

const std = @import("std");

const layout = @import("../fs/layout.zig");
const param = @import("../param.zig");
const platform = @import("../platform.zig");
const riscv = @import("../riscv.zig");
const sdprobe = @import("../fs/sdprobe.zig");
const SpinLock = @import("../lock/SpinLock.zig");

const log = std.log.scoped(.sdhci);

const base = platform.sdhci_base;

// SDHCI standard registers
const reg_block_size = 0x04;
const reg_block_count = 0x06;
const reg_argument = 0x08;
const reg_transfer_mode = 0x0C;
const reg_command = 0x0E;
const reg_response = 0x10;
const reg_buffer = 0x20;
const reg_present_state = 0x24;
const reg_host_control = 0x28;
const reg_power_control = 0x29;
const reg_clock_control = 0x2C;
const reg_timeout_control = 0x2E;
const reg_software_reset = 0x2F;
const reg_normal_int_status = 0x30;
const reg_normal_int_enable = 0x34;
const reg_normal_int_signal = 0x38;
const reg_host_control2 = 0x3E;
const host_version_register = 0xFE;

// Vendor MSHC / PHY registers (offsets from the SDHCI base)
const vendor_mshc_ctrl = 0x200;
const vendor_phy_tx_rx_dly = 0x240;
const vendor_phy_config = 0x24C;

// Present state bits
const present_cmd_inhibit: u32 = 1 << 0;
const present_dat_inhibit: u32 = 1 << 1;
const present_buf_write_enable: u32 = 1 << 10;
const present_buf_read_enable: u32 = 1 << 11;
const present_card_present: u32 = 1 << 16;
const present_dat0_level: u32 = 1 << 20;

// Normal interrupt status bits
const int_cmd_complete: u32 = 1 << 0;
const int_xfer_complete: u32 = 1 << 1;
const int_buf_write_ready: u32 = 1 << 4;
const int_buf_read_ready: u32 = 1 << 5;
const int_error_summary: u32 = 1 << 15;

// Enable command/data status bits plus all error status bits (bits 16..31
// of the combined 32-bit SDHCI_INT_STATUS view).  Signal enable is kept 0
// because this driver polls.
const int_status_enable_mask: u32 = 0xffff_003b;

// R1 card status error bits (SD Physical Layer spec): out-of-range, address,
// block length, erase, WP, lock/unlock, COM CRC, illegal command, ECC, CC,
// general error, CID/CSD overwrite, WP erase skip, erase reset, AKE seq.
const r1_error_mask: u32 = 0xfff9_a008;

// Software reset bits
const reset_all: u8 = 0x01;
const reset_cmd: u8 = 0x02;
const reset_data: u8 = 0x04;

// Host control 2 bits (64-bit addressing / v4 enable, as used by vendor BSP)
const host_ver4_enable: u16 = 1 << 12;
const host_addressing: u16 = 1 << 13;

// Command response flags
const cmd_resp_none: u16 = 0x00;
const cmd_resp_long: u16 = 0x01;
const cmd_resp_short: u16 = 0x02;
const cmd_crc: u16 = 0x08;
const cmd_index: u16 = 0x10;
const cmd_data: u16 = 0x20;

// SOC control registers (CV1800B and SG2002 share the syscon base)
const top_base: u64 = 0x03000000;
const pinmux_base: u64 = 0x03001000;
const sd_pwrsw_ctrl = top_base + 0x1F4;
const sd_pll_reg = 0x03002070;
const sd_pll_div_value: u32 = 0x0004_0009;
const clock_bypass_reg = 0x03002030;
const sd_pll_bypass_bit: u5 = 6;

// SDIO0 pinmux function-select offsets differ between CV1800B (Duo 64M) and
// SG2002/CV181x (Duo 256M).
const PadFunction = struct {
    cd: u32,
    pwr_en: u32,
    clk: u32,
    cmd: u32,
    d0: u32,
    d1: u32,
    d2: u32,
    d3: u32,
};
const pad_func: PadFunction = if (platform.is_duo256) .{
    .cd = 0x34,
    .pwr_en = 0x38,
    .clk = 0x1C,
    .cmd = 0x20,
    .d0 = 0x24,
    .d1 = 0x28,
    .d2 = 0x2C,
    .d3 = 0x30,
} else .{
    .cd = 0x18,
    .pwr_en = 0x1C,
    .clk = 0x00,
    .cmd = 0x04,
    .d0 = 0x08,
    .d1 = 0x0C,
    .d2 = 0x10,
    .d3 = 0x14,
};

// Pull-control registers (bits 2/3: pull-up / pull-down) are identical on
// both SoCs.
const pad_pull_cd = 0x900;
const pad_pull_pwr_en = 0x904;
const pad_pull_clk = 0xA00;
const pad_pull_cmd = 0xA04;
const pad_pull_d0 = 0xA08;
const pad_pull_d1 = 0xA0C;
const pad_pull_d2 = 0xA10;
const pad_pull_d3 = 0xA14;

// Clock source after PLL setup above.
const base_clock_hz: u64 = 375_000_000;
const init_clock_hz: u32 = 400_000;
const xfer_clock_hz: u32 = 25_000_000;

pub const RootDisk = struct {
    base_lba: u32,
    sectors: u32,
    fs_blocks: u32,
};

var initialized = false;
var high_capacity = false;
var rca: u16 = 0;
/// Serializes PIO register access.  The Duo has one Linux hart; holding the
/// spinlock also prevents timer preemption from interleaving another SDHCI
/// transfer mid-block.
var io_lock: SpinLock = undefined;
var io_lock_ready = false;

// ---------------------------------------------------------------------------
// MMIO and timing helpers
// ---------------------------------------------------------------------------

inline fn rd8(off: u32) u8 {
    return @as(*volatile u8, @ptrFromInt(base + off)).*;
}
inline fn rd16(off: u32) u16 {
    return @as(*volatile u16, @ptrFromInt(base + off)).*;
}
inline fn rd32(off: u32) u32 {
    return @as(*volatile u32, @ptrFromInt(base + off)).*;
}
inline fn wr8(off: u32, v: u8) void {
    @as(*volatile u8, @ptrFromInt(base + off)).* = v;
}
inline fn wr16(off: u32, v: u16) void {
    @as(*volatile u16, @ptrFromInt(base + off)).* = v;
}
inline fn wr32(off: u32, v: u32) void {
    @as(*volatile u32, @ptrFromInt(base + off)).* = v;
}

inline fn socRd32(addr: u64) u32 {
    return @as(*volatile u32, @ptrFromInt(addr)).*;
}
inline fn socWr32(addr: u64, v: u32) void {
    @as(*volatile u32, @ptrFromInt(addr)).* = v;
}
inline fn socRd8(addr: u64) u8 {
    return @as(*volatile u8, @ptrFromInt(addr)).*;
}
inline fn socWr8(addr: u64, v: u8) void {
    @as(*volatile u8, @ptrFromInt(addr)).* = v;
}

inline fn cyclesPerUs() u64 {
    return platform.tick_cycles / 10_000;
}

fn delayUs(us: u64) void {
    const cycles = us * cyclesPerUs();
    const start = riscv.time.read();
    while (riscv.time.read() -% start < cycles) {}
}

fn timedOut(start: u64, timeout_us: u64) bool {
    const cycles = timeout_us * cyclesPerUs();
    return riscv.time.read() -% start >= cycles;
}

// ---------------------------------------------------------------------------
// SoC pad/power/PLL bring-up
// ---------------------------------------------------------------------------

fn setPadFunction(offset: u32, function: u8) void {
    const addr = pinmux_base + offset;
    socWr8(addr, (socRd8(addr) & ~@as(u8, 0x7)) | (function & 0x7));
}

/// Configure a pad pull resistor: up=true enables pull-up (bit 2), up=false
/// enables pull-down (bit 3).  Matches the vendor pinmux power-on values.
fn setPadPull(offset: u32, up: bool) void {
    const addr = pinmux_base + offset;
    var value = socRd8(addr);
    value &= ~(@as(u8, 1 << 2) | (1 << 3));
    value |= if (up) (1 << 2) else (1 << 3);
    socWr8(addr, value);
}

fn initSocPadsAndPower() void {
    // 3.3 V slot power: auto=1, disc=0, vsel=0, enable=1.
    socWr32(sd_pwrsw_ctrl, (socRd32(sd_pwrsw_ctrl) & 0xffff_fff0) | 0x9);
    delayUs(1000);

    // Route SDIO0 pads to the SD controller (function 0).  CD and PWR_EN are
    // always SDIO0; CLK/CMD/DAT0..3 default to GPIO on some boot paths.
    setPadFunction(pad_func.cd, 0);
    setPadFunction(pad_func.pwr_en, 0);
    setPadFunction(pad_func.clk, 0);
    setPadFunction(pad_func.cmd, 0);
    setPadFunction(pad_func.d0, 0);
    setPadFunction(pad_func.d1, 0);
    setPadFunction(pad_func.d2, 0);
    setPadFunction(pad_func.d3, 0);

    // Pull-ups: CD, CMD, DAT0..3; pull-downs: PWR_EN and CLK.
    setPadPull(pad_pull_cd, true);
    setPadPull(pad_pull_pwr_en, false);
    setPadPull(pad_pull_clk, false);
    setPadPull(pad_pull_cmd, true);
    setPadPull(pad_pull_d0, true);
    setPadPull(pad_pull_d1, true);
    setPadPull(pad_pull_d2, true);
    setPadPull(pad_pull_d3, true);
    delayUs(1000);
}

fn initSocPll() void {
    // Stop the card clock before reprogramming the PLL/bypass mux.
    wr16(reg_clock_control, 0);
    // Feed the SD controller from the 375 MHz PLL (FPLL / 4); clear the
    // 25 MHz XTAL bypass bit for controller 6.
    socWr32(sd_pll_reg, sd_pll_div_value);
    const bypass = socRd32(clock_bypass_reg);
    socWr32(clock_bypass_reg, bypass & ~(@as(u32, 1) << sd_pll_bypass_bit));
    delayUs(1000);
}

// ---------------------------------------------------------------------------
// Controller reset/clock/interrupt setup
// ---------------------------------------------------------------------------

/// Vendor PHY reset state for default-speed / high-speed (non-UHS) mode.
fn applyVendorPhyAfterReset() void {
    wr32(vendor_mshc_ctrl, rd32(vendor_mshc_ctrl) | (1 << 1));
    wr32(vendor_phy_tx_rx_dly, 0x0100_0100);
    wr32(vendor_phy_config, rd32(vendor_phy_config) | 1);
}

/// Vendor PHY defaults programmed at the end of host probe.  Both CV180x
/// and CV181x vendor drivers set MSHC_CTRL bits 1/8/9 for the DS/HS path.
fn applyVendorPhyDefault() void {
    wr32(vendor_mshc_ctrl, rd32(vendor_mshc_ctrl) | (1 << 1) | (1 << 8) | (1 << 9));
    wr32(vendor_phy_tx_rx_dly, 0x0100_0100);
    wr32(vendor_phy_config, rd32(vendor_phy_config) | 1);
}

fn waitResetDone(mask: u8) bool {
    const start = riscv.time.read();
    while (rd8(reg_software_reset) & mask != 0) {
        if (timedOut(start, 100_000)) return false;
    }
    return true;
}

fn resetAll() bool {
    // Match the vendor reset helper: mask interrupt enables around reset.
    wr32(reg_normal_int_enable, 0);
    wr32(reg_normal_int_signal, 0);
    wr8(reg_software_reset, reset_all);
    if (!waitResetDone(reset_all)) return false;
    applyVendorPhyAfterReset();
    clearInterrupts();
    wr32(reg_normal_int_enable, int_status_enable_mask);
    wr32(reg_normal_int_signal, 0);
    return true;
}

fn softReset(mask: u8) void {
    wr32(reg_normal_int_enable, 0);
    wr32(reg_normal_int_signal, 0);
    wr8(reg_software_reset, mask);
    if (waitResetDone(mask)) applyVendorPhyAfterReset();
    clearInterrupts();
    wr32(reg_normal_int_enable, int_status_enable_mask);
    wr32(reg_normal_int_signal, 0);
}

fn waitInhibit(timeout_us: u64) bool {
    const start = riscv.time.read();
    while (rd32(reg_present_state) & (present_cmd_inhibit | present_dat_inhibit) != 0) {
        if (timedOut(start, timeout_us)) return false;
    }
    return true;
}

fn clearInterrupts() void {
    wr32(reg_normal_int_status, 0xffff_ffff);
}

fn hostSpecVersion() u8 {
    // Low byte of HOST_VERSION (0xFE): 0=1.00, 1=2.00, 2=3.00+.
    return @truncate(rd16(host_version_register));
}

fn setClock(hz: u32) bool {
    if (!waitInhibit(100_000)) return false;
    wr16(reg_clock_control, 0);
    delayUs(100);

    var div: u32 = 2;
    if (hz == 0) return true;
    if (hostSpecVersion() >= 2) {
        // SDHCI 3.00: divisor must be even; register field is divisor/2.
        if (base_clock_hz <= hz) {
            div = 1;
        } else {
            div = 2;
            while (div < 2046 and base_clock_hz / div > hz) : (div += 2) {}
        }
        div >>= 1;
    } else {
        // SDHCI 2.00: power-of-two divider.
        div = 1;
        while (div < 256 and base_clock_hz / div > hz) : (div *= 2) {}
        div >>= 1;
    }

    var clk: u16 = @intCast((div & 0xFF) << 8);
    clk |= @intCast(((div >> 8) & 0x3) << 6);
    clk |= 0x1; // internal clock enable
    wr16(reg_clock_control, clk);

    const start = riscv.time.read();
    while (true) {
        clk = rd16(reg_clock_control);
        if (clk & 0x2 != 0) break; // internal clock stable
        if (timedOut(start, 150_000)) return false;
        delayUs(10);
    }
    clk |= 0x4; // SD clock enable
    wr16(reg_clock_control, clk);
    delayUs(1000);
    return true;
}

fn initController() bool {
    initSocPadsAndPower();

    if (!resetAll()) {
        log.warn("controller reset timeout", .{});
        return false;
    }

    wr8(reg_host_control, 0);
    wr8(reg_timeout_control, 0x0e);
    wr32(reg_normal_int_enable, int_status_enable_mask);
    wr32(reg_normal_int_signal, 0);
    clearInterrupts();

    // 3.3 V bus power on (0x0E voltage select + 0x01 power enable).
    wr8(reg_power_control, 0x0f);
    delayUs(5000);

    if (rd32(reg_present_state) & present_card_present == 0) {
        wr8(reg_power_control, 0);
        log.info("no SD card detected", .{});
        return false;
    }

    initSocPll();

    const ctrl2 = rd16(reg_host_control2);
    wr16(reg_host_control2, ctrl2 | host_ver4_enable | host_addressing);
    applyVendorPhyDefault();

    if (!setClock(init_clock_hz)) {
        log.warn("initial SD clock did not stabilise", .{});
        return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// SD commands
// ---------------------------------------------------------------------------

/// Send a command without a data stage.  `flags` are SDHCI response/CRC/index
/// bits.  On failure the command/data lines are soft-reset.
fn sendCommand(cmd: u8, arg: u32, flags: u16, resp: ?*u32) bool {
    if (!waitInhibit(200_000)) return false;
    clearInterrupts();
    wr8(reg_timeout_control, 0x0e);
    wr32(reg_argument, arg);
    wr16(reg_command, (@as(u16, cmd) << 8) | flags);

    const start = riscv.time.read();
    while (true) {
        const stat = rd32(reg_normal_int_status);
        if (stat >> 16 != 0 or stat & int_error_summary != 0) {
            softReset(reset_cmd | reset_data);
            clearInterrupts();
            return false;
        }
        if (stat & int_cmd_complete != 0) break;
        if (timedOut(start, 200_000)) {
            softReset(reset_cmd | reset_data);
            clearInterrupts();
            return false;
        }
        delayUs(10);
    }

    if (resp) |r| r.* = rd32(reg_response);
    clearInterrupts();
    return true;
}

fn r1Error(resp: u32) bool {
    return (resp & r1_error_mask) != 0;
}

fn waitCardReady(timeout_us: u64) bool {
    const start = riscv.time.read();
    while (true) {
        const ps = rd32(reg_present_state);
        // DAT0 released high and neither command nor data inhibited.
        if (ps & present_dat0_level != 0 and
            ps & (present_cmd_inhibit | present_dat_inhibit) == 0)
        {
            return true;
        }
        if (timedOut(start, timeout_us)) return false;
        delayUs(50);
    }
}

fn initCard() bool {
    // CMD0: GO_IDLE_STATE (no response).
    if (!sendCommand(0, 0, cmd_resp_none, null)) return false;
    delayUs(1000);

    // CMD8: SEND_IF_COND (R7).  Failure means an older SD v1 card.
    var resp: u32 = 0;
    var sdhc = false;
    var hcs: u32 = 0;
    if (sendCommand(8, 0x1aa, cmd_resp_short | cmd_crc | cmd_index, &resp)) {
        if ((resp & 0xfff) == 0x1aa) {
            sdhc = true;
            hcs = 1 << 30;
        }
    }
    delayUs(1000);

    // ACMD41 loop: wait for card power-up.  Retry command errors while the
    // card is still entering the ready state, but bound the whole loop by
    // wall time so an unresponsive card can never stall boot for minutes.
    var ocr: u32 = 0;
    var ready = false;
    const acmd_start = riscv.time.read();
    while (!timedOut(acmd_start, 1_000_000)) {
        if (sendCommand(55, 0, cmd_resp_short | cmd_crc | cmd_index, &resp) and !r1Error(resp)) {
            if (sendCommand(41, 0x00ff_8000 | hcs, cmd_resp_short, &resp)) {
                ocr = resp;
                if (ocr & 0x8000_0000 != 0) {
                    ready = true;
                    break;
                }
            }
        }
        delayUs(1000);
    }
    if (!ready) return false;
    high_capacity = sdhc and (ocr & 0x4000_0000 != 0);

    // CMD2: ALL_SEND_CID (R2), then CMD3: SEND_RELATIVE_ADDR (R6).
    if (!sendCommand(2, 0, cmd_resp_long | cmd_crc, null)) return false;
    if (!sendCommand(3, 0, cmd_resp_short | cmd_crc | cmd_index, &resp)) return false;
    const rca_value: u16 = @truncate(resp >> 16);
    if (rca_value == 0) return false;
    rca = rca_value;

    // CMD7: SELECT_CARD (R1b), wait until the card releases DAT0 busy.
    if (!sendCommand(7, @as(u32, rca) << 16, cmd_resp_short | cmd_crc | cmd_index, &resp)) return false;
    if (r1Error(resp)) return false;
    delayUs(1000);
    if (!waitCardReady(200_000)) return false;

    // CMD16: SET_BLOCKLEN = 512.
    if (!sendCommand(16, 512, cmd_resp_short | cmd_crc | cmd_index, &resp)) return false;
    if (r1Error(resp)) return false;

    // ACMD6: SET_BUS_WIDTH to 4-bit, then configure the host for 4 bits.
    if (!sendCommand(55, @as(u32, rca) << 16, cmd_resp_short | cmd_crc | cmd_index, &resp)) return false;
    if (r1Error(resp)) return false;
    if (!sendCommand(6, 2, cmd_resp_short | cmd_crc | cmd_index, &resp)) return false;
    if (r1Error(resp)) return false;
    delayUs(1000);
    wr8(reg_host_control, 0x02); // 4-bit bus, no DMA, default speed
    delayUs(1000);

    // Switch from identification clock (400 kHz) to 25 MHz default speed.
    if (!setClock(xfer_clock_hz)) {
        log.warn("transfer SD clock did not stabilise", .{});
        return false;
    }
    delayUs(2000);
    return waitCardReady(200_000);
}

// ---------------------------------------------------------------------------
// PIO single-block transfers
// ---------------------------------------------------------------------------

fn sectorArg(lba: u32) u32 {
    return if (high_capacity) lba else lba *% 512;
}

fn transferSector(write: bool, lba: u32, data: []u8) bool {
    if (data.len != 512) return false;
    if (!waitInhibit(200_000)) return false;
    clearInterrupts();

    wr16(reg_block_size, 512);
    wr16(reg_block_count, 1);
    wr8(reg_timeout_control, 0x0e);

    // Single block, block count enable, direction bit for reads.
    const mode: u16 = 0x02 | (if (write) @as(u16, 0) else @as(u16, 0x10));
    wr16(reg_transfer_mode, mode);
    wr32(reg_argument, sectorArg(lba));
    const cmd: u8 = if (write) 24 else 17;
    const flags: u16 = cmd_data | cmd_resp_short | cmd_crc | cmd_index;
    wr16(reg_command, (@as(u16, cmd) << 8) | flags);

    // Wait for the R1 response and reject card-level errors (out of range,
    // write protect, address/length errors, ...) before moving data.
    const cmd_start = riscv.time.read();
    var resp: u32 = 0;
    while (true) {
        const stat = rd32(reg_normal_int_status);
        if (stat >> 16 != 0 or stat & int_error_summary != 0) {
            softReset(reset_cmd | reset_data);
            return false;
        }
        if (stat & int_cmd_complete != 0) {
            resp = rd32(reg_response);
            break;
        }
        if (timedOut(cmd_start, 200_000)) {
            softReset(reset_cmd | reset_data);
            return false;
        }
        delayUs(10);
    }
    // Clear only command-complete: buffer-ready may already be pending.
    wr16(reg_normal_int_status, @truncate(int_cmd_complete));
    if (r1Error(resp)) {
        softReset(reset_cmd | reset_data);
        return false;
    }

    const ready_bit: u32 = if (write) int_buf_write_ready else int_buf_read_ready;
    const buf_bit: u32 = if (write) present_buf_write_enable else present_buf_read_enable;
    const start = riscv.time.read();
    var loaded = false;

    while (true) {
        const stat = rd32(reg_normal_int_status);
        if (stat >> 16 != 0 or stat & int_error_summary != 0) {
            softReset(reset_cmd | reset_data);
            return false;
        }

        if (!loaded and stat & ready_bit != 0 and rd32(reg_present_state) & buf_bit != 0) {
            // The controller buffer is 512 bytes for one block; transfer the
            // whole block, then acknowledge buffer-ready and wait for the
            // transfer-complete interrupt.
            wr16(reg_normal_int_status, @truncate(ready_bit));
            var off: usize = 0;
            if (write) {
                while (off < 512) : (off += 4) {
                    const word = std.mem.readInt(u32, data[off..][0..4], .little);
                    wr32(reg_buffer, word);
                }
            } else {
                while (off < 512) : (off += 4) {
                    const word = rd32(reg_buffer);
                    std.mem.writeInt(u32, data[off..][0..4], word, .little);
                }
            }
            loaded = true;
        }

        if (loaded and stat & int_xfer_complete != 0) break;
        if (timedOut(start, 300_000)) {
            softReset(reset_cmd | reset_data);
            return false;
        }
        delayUs(20);
    }

    clearInterrupts();
    if (!loaded) return false;
    if (write) {
        // Transfer Complete precedes the card's programming-busy interval in
        // some cards; give DAT0 a moment to assert before polling for ready.
        delayUs(100);
        if (!waitCardReady(1_000_000)) return false;
    }
    return true;
}

/// Read one 512-byte sector from the card.
pub fn readSector(lba: u32, out: []u8) bool {
    if (!initialized or !io_lock_ready) return false;
    io_lock.acquire();
    defer io_lock.release();
    return transferSector(false, lba, out);
}

/// Write one 512-byte sector to the card.
pub fn writeSector(lba: u32, data: []u8) bool {
    if (!initialized or !io_lock_ready) return false;
    io_lock.acquire();
    defer io_lock.release();
    return transferSector(true, lba, data);
}

// ---------------------------------------------------------------------------
// Boot probe: locate a Vela filesystem on MBR partition 2
// ---------------------------------------------------------------------------

/// Try to initialize the card and locate a valid Vela filesystem in partition
/// 2.  Returns null (never panics) if no card, no partition, or no compatible
/// filesystem exists; the caller then uses the embedded RAM disk.
pub fn probeRoot() ?RootDisk {
    if (!platform.is_duo) return null;
    initialized = false;
    high_capacity = false;
    rca = 0;
    io_lock.init("sdhci");
    io_lock_ready = true;

    if (!initController()) {
        log.warn("SDHCI controller initialization failed; using RAM disk", .{});
        return null;
    }
    if (!initCard()) {
        log.warn("SD card initialization failed; using RAM disk", .{});
        return null;
    }
    initialized = true;

    var mbr: [512]u8 = undefined;
    if (!readSector(0, &mbr)) {
        log.warn("SD card MBR read failed; using RAM disk", .{});
        return null;
    }

    // Partition 2 begins at its MBR start LBA; the Vela superblock is FS block
    // 1 = bytes 1024..2047 of the partition = sectors p2_start+2 and +3.
    const parts = sdprobe.parseMbr(&mbr) catch |err| {
        log.info("SD card has no valid MBR ({s}); using RAM disk", .{@errorName(err)});
        return null;
    };
    const p2 = parts[1];
    if (p2.ptype == 0 or p2.start_lba == 0 or p2.sectors <= 2) {
        log.info("SD card partition 2 is absent; using RAM disk", .{});
        return null;
    }
    const p2_start: u64 = p2.start_lba;
    const p2_end: u64 = p2_start + p2.sectors;
    if (p2_start + 4 > 0xffff_ffff) {
        log.warn("SD card partition 2 LBA out of range; using RAM disk", .{});
        return null;
    }

    var sb_low: [512]u8 = undefined;
    var sb_high: [512]u8 = undefined;
    if (!readSector(p2.start_lba + 2, &sb_low) or
        !readSector(p2.start_lba + 3, &sb_high))
    {
        log.warn("SD card superblock read failed; using RAM disk", .{});
        return null;
    }

    const info = sdprobe.probePartition2(
        &mbr,
        &sb_low,
        &sb_high,
        param.log_size,
        layout.inodes_per_block,
    ) catch |err| {
        // The stock image has an ext4 rootfs in p2; magic/layout mismatch is
        // the normal path and must silently keep using the RAM disk.
        log.info("SD partition 2 has no compatible Vela filesystem ({s}); using RAM disk", .{@errorName(err)});
        return null;
    };

    // All LBA arithmetic later runs in u32 sector numbers; make sure the
    // whole filesystem (and its two-sector blocks) stays addressable and
    // inside the partition even for a malformed MBR.
    const fs_end: u64 = p2_start + @as(u64, info.fs_blocks) * 2;
    if (fs_end > p2_end or fs_end > 0x1_0000_0000) {
        log.warn("SD filesystem extent exceeds partition or LBA range; using RAM disk", .{});
        return null;
    }

    // Extra consistency checks before exposing the disk to the VFS: an
    // out-of-range journal header could otherwise replay onto arbitrary blocks
    // during fs.init(), a corrupt root inode/root directory breaks namei(), and
    // a corrupt metadata bitmap could let the allocator overwrite metadata.
    var journal_sector: [512]u8 = undefined;
    if (!readSector(p2.start_lba + 4, &journal_sector)) {
        log.warn("SD journal header read failed; using RAM disk", .{});
        return null;
    }
    sdprobe.validateJournalHeader(
        &journal_sector,
        info.fs_blocks,
        param.log_size,
        info.inode_start,
    ) catch |err| {
        log.info("SD journal header rejected ({s}); using RAM disk", .{@errorName(err)});
        return null;
    };

    // The first bitmap block covers the whole metadata region (and the
    // allocator must never hand out blocks 0..data_start-1).
    const bitmap_lba_u64: u64 = p2_start + @as(u64, info.bitmap_start) * 2;
    if (bitmap_lba_u64 + 2 > fs_end) {
        log.info("SD bitmap block outside filesystem; using RAM disk", .{});
        return null;
    }
    var bitmap_lba_u32: [2][512]u8 = undefined;
    const bitmap_lba: u32 = @intCast(bitmap_lba_u64);
    if (!readSector(bitmap_lba, &bitmap_lba_u32[0]) or
        !readSector(bitmap_lba + 1, &bitmap_lba_u32[1]))
    {
        log.warn("SD bitmap read failed; using RAM disk", .{});
        return null;
    }
    var bitmap_block: [layout.block_size]u8 = undefined;
    @memcpy(bitmap_block[0..512], &bitmap_lba_u32[0]);
    @memcpy(bitmap_block[512..1024], &bitmap_lba_u32[1]);
    sdprobe.validateMetadataBitmap(&bitmap_block, info.data_start) catch |err| {
        log.info("SD metadata bitmap rejected ({s}); using RAM disk", .{@errorName(err)});
        return null;
    };

    var inode_sector: [512]u8 = undefined;
    const root_lba: u64 = p2_start + @as(u64, info.inode_start) * 2;
    if (root_lba + 2 > fs_end) {
        log.info("SD root inode block outside filesystem; using RAM disk", .{});
        return null;
    }
    if (!readSector(@intCast(root_lba), &inode_sector)) {
        log.warn("SD root inode read failed; using RAM disk", .{});
        return null;
    }
    var root_inode: [layout.disk_inode_size]u8 = undefined;
    @memcpy(&root_inode, inode_sector[layout.disk_inode_size..][0..layout.disk_inode_size]);
    const root_info = sdprobe.validateRootInode(
        &root_inode,
        info.fs_blocks,
        info.data_start,
    ) catch |err| {
        log.info("SD root inode rejected ({s}); using RAM disk", .{@errorName(err)});
        return null;
    };

    // Root directory first data block: check "." and ".." and entry inode
    // bounds so a malformed root directory cannot be mounted.
    const root_block_lba_u64: u64 = p2_start + @as(u64, root_info.first_block) * 2;
    if (root_block_lba_u64 + 2 > fs_end) {
        log.info("SD root directory block outside filesystem; using RAM disk", .{});
        return null;
    }
    const root_block_lba: u32 = @intCast(root_block_lba_u64);
    var root_dir_sectors: [2][512]u8 = undefined;
    if (!readSector(root_block_lba, &root_dir_sectors[0]) or
        !readSector(root_block_lba + 1, &root_dir_sectors[1]))
    {
        log.warn("SD root directory read failed; using RAM disk", .{});
        return null;
    }
    var root_dir_block: [layout.block_size]u8 = undefined;
    @memcpy(root_dir_block[0..512], &root_dir_sectors[0]);
    @memcpy(root_dir_block[512..1024], &root_dir_sectors[1]);
    sdprobe.validateRootDirBlock(&root_dir_block, info.n_inodes) catch |err| {
        log.info("SD root directory rejected ({s}); using RAM disk", .{@errorName(err)});
        return null;
    };

    // The root directory's first data block must be marked allocated.
    const root_bitmap_blockno = root_info.first_block / layout.bitmap_bits_per_block;
    if (root_bitmap_blockno == 0) {
        sdprobe.validateBlockUsed(&bitmap_block, root_info.first_block) catch |err| {
            log.info("SD root directory block not allocated ({s}); using RAM disk", .{@errorName(err)});
            return null;
        };
    } else {
        const root_bitmap_lba_u64: u64 = p2_start +
            @as(u64, info.bitmap_start + root_bitmap_blockno) * 2;
        if (root_bitmap_lba_u64 + 2 > fs_end) {
            log.info("SD root bitmap block outside filesystem; using RAM disk", .{});
            return null;
        }
        const root_bitmap_lba: u32 = @intCast(root_bitmap_lba_u64);
        var root_bitmap_sectors: [2][512]u8 = undefined;
        if (!readSector(root_bitmap_lba, &root_bitmap_sectors[0]) or
            !readSector(root_bitmap_lba + 1, &root_bitmap_sectors[1]))
        {
            log.warn("SD root bitmap read failed; using RAM disk", .{});
            return null;
        }
        var root_bitmap: [layout.block_size]u8 = undefined;
        @memcpy(root_bitmap[0..512], &root_bitmap_sectors[0]);
        @memcpy(root_bitmap[512..1024], &root_bitmap_sectors[1]);
        sdprobe.validateBlockUsed(&root_bitmap, root_info.first_block) catch |err| {
            log.info("SD root directory block not allocated ({s}); using RAM disk", .{@errorName(err)});
            return null;
        };
    }

    log.info("SDHCI: persistent Vela root on p2 (LBA {x}, {d} blocks = {d} MiB, {d} inodes)", .{
        info.part_start,
        info.fs_blocks,
        (@as(u64, info.fs_blocks) * layout.block_size) / (1024 * 1024),
        info.n_inodes,
    });
    return .{
        .base_lba = info.part_start,
        .sectors = info.part_sectors,
        .fs_blocks = info.fs_blocks,
    };
}
