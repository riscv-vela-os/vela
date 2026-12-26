//! Milk-V Duo (CV1800B) and Duo 256M (SG2002) USB device controller
//! (Synopsys DWC2) running a CDC-NCM (default, matching official Milk-V
//! images since V1.1.2) or CDC-ACM + RNDIS (`-Dduo-usb-net=rndis`) Ethernet
//! gadget in FIFO (slave) mode.  The register/PHY/clock/reset layout is the
//! same on CV1800B and SG2002 (Linux `cv180x.dtsi` + `phy-cv1800-usb2.c`).
//!
//! The driver is polled from the 10 ms timer tick: no USB interrupts or DMA
//! are used.  It exposes the same tiny interface as virtio-net:
//!   init(), poll(callback), tx(ethernet_frame), getMac()
//!
//! Status: implemented against the DWC2 4.20a register model, the Linux
//! f_ncm/cdc_ncm and g_ether/f_rndis descriptors and protocol helpers.  The
//! NCM/RNDIS helpers are host unit-tested; the DWC2 register path has not
//! been exercised on physical Duo or Duo 256M hardware; see docs/DUO64.md
//! and docs/DUO256.md.

const std = @import("std");

const memlayout = @import("../memlayout.zig");
const ncm = @import("../net/ncm.zig");
const platform = @import("../platform.zig");
const riscv = @import("../riscv.zig");
const rndis = @import("../net/rndis.zig");

const usb_ncm = platform.duo_usb_net == .ncm;

const log = std.log.scoped(.dwc2);

const base = memlayout.dwc2;

// ---------------------------------------------------------------------------
// DWC2 register offsets
// ---------------------------------------------------------------------------

const GOTGCTL = 0x000;
const GOTGINT = 0x004;
const GAHBCFG = 0x008;
const GUSBCFG = 0x00C;
const GRSTCTL = 0x010;
const GINTSTS = 0x014;
const GINTMSK = 0x018;
const GRXSTSP = 0x020;
const GRXFSIZ = 0x024;
const GNPTXFSIZ = 0x028;
const GNPTXSTS = 0x02C;
const GHWCFG2 = 0x048;
const GHWCFG3 = 0x04C;
const GHWCFG4 = 0x050;
const GDFIFOCFG = 0x05C;
const GSNPSID = 0x040;

const DCFG = 0x800;
const DCTL = 0x804;
const DSTS = 0x808;
const DIEPMSK = 0x810;
const DOEPMSK = 0x814;
const DAINT = 0x818;
const DAINTMSK = 0x81C;

fn DIEPCTL(n: u32) u32 {
    return 0x900 + n * 0x20;
}
fn DIEPINT(n: u32) u32 {
    return 0x908 + n * 0x20;
}
fn DIEPTSIZ(n: u32) u32 {
    return 0x910 + n * 0x20;
}
fn DTXFSTS(n: u32) u32 {
    return 0x918 + n * 0x20;
}
fn DOEPCTL(n: u32) u32 {
    return 0xB00 + n * 0x20;
}
fn DOEPINT(n: u32) u32 {
    return 0xB08 + n * 0x20;
}
fn DOEPTSIZ(n: u32) u32 {
    return 0xB10 + n * 0x20;
}
fn DPTXFSIZN(n: u32) u32 {
    return 0x104 + (n - 1) * 4;
}
fn FIFO(n: u32) u32 {
    return 0x1000 + n * 0x1000;
}

// GUSBCFG
const GUSBCFG_PHYIF16: u32 = 1 << 3;
const GUSBCFG_ULPI_UTMI_SEL: u32 = 1 << 4;
const GUSBCFG_HNPCAP: u32 = 1 << 9;
const GUSBCFG_SRPCAP: u32 = 1 << 8;
const GUSBCFG_USBTRDTIM_MASK: u32 = 0xf << 10;
const GUSBCFG_ULPI_FS_LS: u32 = 1 << 17;
const GUSBCFG_ULPI_CLK_SUSP_M: u32 = 1 << 19;
const GUSBCFG_FORCEHOSTMODE: u32 = 1 << 29;
const GUSBCFG_FORCEDEVMODE: u32 = 1 << 30;
const GUSBCFG_TOUTCAL_MASK: u32 = 0x7;

// GAHBCFG
const GAHBCFG_GLBL_INTR_EN: u32 = 1 << 0;
const GAHBCFG_NP_TXF_EMP_LVL: u32 = 1 << 7;
const GAHBCFG_P_TXF_EMP_LVL: u32 = 1 << 8;

// GRSTCTL
const GRSTCTL_AHBIDLE: u32 = 1 << 31;
const GRSTCTL_CSFTRST_DONE: u32 = 1 << 29;
const GRSTCTL_TXFFLSH: u32 = 1 << 5;
const GRSTCTL_RXFFLSH: u32 = 1 << 4;
const GRSTCTL_CSFTRST: u32 = 1 << 0;
const DWC2_CORE_REV_4_20A: u32 = 0x420a;
fn GRSTCTL_TXFNUM(x: u32) u32 {
    return (x & 0x1f) << 6;
}

// GINTSTS / GINTMSK bits
const GINTSTS_RXFLVL: u32 = 1 << 4;
const GINTSTS_NPTXFEMP: u32 = 1 << 5;
const GINTSTS_GINNAKEFF: u32 = 1 << 6;
const GINTSTS_GOUTNAKEFF: u32 = 1 << 7;
const GINTSTS_ERLYSUSP: u32 = 1 << 10;
const GINTSTS_USBSUSP: u32 = 1 << 11;
const GINTSTS_USBRST: u32 = 1 << 12;
const GINTSTS_ENUMDONE: u32 = 1 << 13;
const GINTSTS_IEPINT: u32 = 1 << 18;
const GINTSTS_OEPINT: u32 = 1 << 19;
const GINTSTS_RESETDET: u32 = 1 << 23;
const GINTSTS_LPMTRANRCVD: u32 = 1 << 27;
const GINTSTS_CONIDSTSCHNG: u32 = 1 << 28;
const GINTSTS_SESSREQINT: u32 = 1 << 30;
const GINTSTS_WKUPINT: u32 = 1 << 31;
const GINTSTS_OTGINT: u32 = 1 << 2;

const GINTMSK_INIT: u32 = GINTSTS_RXFLVL | GINTSTS_OEPINT | GINTSTS_IEPINT |
    GINTSTS_USBRST | GINTSTS_ENUMDONE | GINTSTS_USBSUSP | GINTSTS_WKUPINT |
    GINTSTS_ERLYSUSP | GINTSTS_CONIDSTSCHNG | GINTSTS_OTGINT |
    GINTSTS_SESSREQINT | GINTSTS_RESETDET | GINTSTS_LPMTRANRCVD |
    GINTSTS_GOUTNAKEFF | GINTSTS_GINNAKEFF;

// DIEPMSK / DOEPMSK / DAINTMSK values used by Linux's non-DMA gadget init.
const DIEPMSK_INIT: u32 = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) |
    (1 << 4) | (1 << 7);
const DOEPMSK_INIT: u32 = (1 << 1) | (1 << 2) | (1 << 3);
// IN endpoints 0/1/2, OUT endpoints 0/2.
const DAINTMSK_INIT: u32 = (1 << 0) | (1 << 1) | (1 << 2) |
    (1 << 16) | (1 << 18);

// GRXSTSP packet status values
const PKTSTS_OUTNAK: u32 = 1;
const PKTSTS_OUTRX: u32 = 2;
const PKTSTS_OUTDONE: u32 = 3;
const PKTSTS_SETUPDONE: u32 = 4;
const PKTSTS_SETUPRX: u32 = 6;

// DCFG
const DCFG_DEVADDR_MASK: u32 = 0x7f << 4;
const DCFG_DEVSPD_MASK: u32 = 0x3;
const DCFG_DEVSPD_HS: u32 = 0;
const DCFG_DEVSPD_FS: u32 = 1;
const DCFG_EPMISCNT_1: u32 = 1 << 18;

// DCTL
const DCTL_SFTDISCON: u32 = 1 << 1;
const DCTL_PWRONPRGDONE: u32 = 1 << 11;
const DCTL_CGOUTNAK: u32 = 1 << 10;
const DCTL_CGNPINNAK: u32 = 1 << 8;

// DSTS
const DSTS_ENUMSPD_MASK: u32 = 0x3 << 1;
const DSTS_ENUMSPD_HS: u32 = 0;

// endpoint control
const DXEPCTL_EPENA: u32 = 1 << 31;
const DXEPCTL_EPDIS: u32 = 1 << 30;
const DXEPCTL_SETD0PID: u32 = 1 << 28;
const DXEPCTL_SNAK: u32 = 1 << 27;
const DXEPCTL_CNAK: u32 = 1 << 26;
const DXEPCTL_STALL: u32 = 1 << 21;
const DXEPCTL_EPTYPE_BULK: u32 = 2 << 18;
const DXEPCTL_EPTYPE_INTERRUPT: u32 = 3 << 18;
const DXEPCTL_DPID: u32 = 1 << 16;
const DXEPCTL_USBACTEP: u32 = 1 << 15;
fn DXEPCTL_TXFNUM(x: u32) u32 {
    return (x & 0xf) << 22;
}
fn DXEPCTL_MPS(x: u32) u32 {
    return x & 0x7ff;
}
// EP0 max packet size encoding is different: 0 means 64 bytes.
const D0EPCTL_MPS_64: u32 = 0;

// endpoint interrupts
const DXEPINT_XFERCOMPL: u32 = 1 << 0;
const DXEPINT_EPDISBLD: u32 = 1 << 1;
const DXEPINT_AHBERR: u32 = 1 << 2;
const DXEPINT_STSPHSERCVD: u32 = 1 << 5;
const DXEPINT_SETUP: u32 = 1 << 3;

// endpoint transfer size
fn DXEPTSIZ_MC(x: u32) u32 {
    return (x & 0x3) << 29;
}
fn DXEPTSIZ_PKTCNT(x: u32) u32 {
    return (x & 0x3ff) << 19;
}
fn DXEPTSIZ_XFERSIZE(x: u32) u32 {
    return x & 0x7ffff;
}

// ---------------------------------------------------------------------------
// FIFO layout (in 32-bit words; CV1800B/SG2002 have 3072 words of FIFO RAM)
// ---------------------------------------------------------------------------
//
// RxFIFO 1024 words (4 KiB) matches the vendor FSBL UDC setup and is large
// enough to hold a complete NCM NTB without NAKing mid-transfer.  EP1/EP2 have
// dedicated TX FIFOs (dedicated-FIFO mode is enabled on this core); the unused
// IN endpoints still get the documented 16-word minimum so their reset/default
// allocations can never overlap ours.

const rx_fifo_words: u32 = 1024; // 4 KiB shared receive FIFO
const np_tx_words: u32 = 64; // EP0 IN non-periodic TX FIFO (256 B)
const ep1_tx_words: u32 = 64; // EP1 IN notify (16 B max packet)
const ep2_tx_words: u32 = 512; // EP2 IN bulk (2 KiB)
const ep3_tx_words: u32 = 16;
const ep4_tx_words: u32 = 16;
const ep5_tx_words: u32 = 16;
const ep6_tx_words: u32 = 16;

const np_tx_start: u32 = rx_fifo_words;
const ep1_tx_start: u32 = np_tx_start + np_tx_words;
const ep2_tx_start: u32 = ep1_tx_start + ep1_tx_words;
const ep3_tx_start: u32 = ep2_tx_start + ep2_tx_words;
const ep4_tx_start: u32 = ep3_tx_start + ep3_tx_words;
const ep5_tx_start: u32 = ep4_tx_start + ep4_tx_words;
const ep6_tx_start: u32 = ep5_tx_start + ep5_tx_words;
const fifo_end: u32 = ep6_tx_start + ep6_tx_words;

// ---------------------------------------------------------------------------
// Driver state
// ---------------------------------------------------------------------------

const max_bulk_out = rndis.max_transfer_size;
// Advertise at most 3 KiB for NCM host->device NTBs so a full transfer plus
// per-packet FIFO status words fits in the 4 KiB RxFIFO.
const ncm_max_ntb_out: u32 = 3072;
const bulk_out_xfer_limit: u32 = if (usb_ncm) ncm_max_ntb_out else rndis.max_transfer_size;
const ep0_max_packet = 64;
const tx_slots = 4;

const TxSlot = struct {
    data: [rndis.max_rndis_packet]u8 = undefined,
    len: usize = 0,
};

// EP0 control state machine
const Ep0State = enum {
    setup_wait,
    data_in,
    data_out,
    status_in,
    status_out,
};

var present: bool = false;
var is_high_speed: bool = true;
var bulk_mps: u32 = 512;
var configured: bool = false;
var pending_config: u32 = 0;
var config_change_pending: bool = false;

var ep0_state: Ep0State = .setup_wait;
var setup_buf: [8]u8 = undefined;
var setup_pending: bool = false;
var ctrl_buf: [4096]u8 = undefined;
var ctrl_len: usize = 0;
var ctrl_pos: usize = 0;
var ctrl_out_expected: usize = 0;
var ctrl_dir_in: bool = false;
var ctrl_is_rndis: bool = false;
var ctrl_is_class: bool = false;
var ctrl_request: u8 = 0;
var ep0_data_in_started: bool = false;

var rndis_resp: [rndis.max_control_response]u8 = undefined;
var rndis_resp_len: usize = 0;
var rndis_resp_ready: bool = false;

// NCM (CDC-NCM) state
const ntb_in_max_default: u32 = 4096;
const ncm_notify_mps: u32 = 16;
// Host-side NCM interface MAC (iMACAddress string / GET_NET_ADDRESS).  It
// must differ from platform.net_mac, which is the board's own Ethernet MAC.
const ncm_host_mac = [6]u8{ 0x02, 0x52, 0x4e, 0x44, 0x53, 0x02 };
const NcmNotifyStage = enum { idle, speed, connect, done };
var ncm_alt: u8 = 0;
var ncm_seq: u16 = 0;
var ntb_in_size: u32 = ntb_in_max_default;
var max_datagram_size: u16 = 1514;
var ncm_packet_filter: u16 = 0;
var ncm_notify_stage: NcmNotifyStage = .idle;
// macOS's NCM driver waits for NETWORK_CONNECTION before selecting the data
// interface alternate setting 1.  Keep retrying the notification pair while
// the host is still in alt 0 so the two sides cannot deadlock.
var ncm_notify_retry: u8 = 0;

// Bulk OUT (host -> device)
var bulk_out_buf: [max_bulk_out]u8 = undefined;
var bulk_out_len: usize = 0;

// Bulk IN (device -> host)
var txq: [tx_slots]TxSlot = undefined;
var tx_head: usize = 0;
var tx_tail: usize = 0;
var tx_count: usize = 0;
var tx_active: bool = false;
var tx_cur_len: usize = 0;
var tx_cur_written: usize = 0;
var tx_zlp_active: bool = false;

// Configuration descriptor scratch buffer (built for the current speed).
var desc_buf: [128]u8 = undefined;

// ---------------------------------------------------------------------------
// Low level register access
// ---------------------------------------------------------------------------

inline fn rd(off: u32) u32 {
    return @as(*volatile u32, @ptrFromInt(base + off)).*;
}
inline fn wr(off: u32, value: u32) void {
    @as(*volatile u32, @ptrFromInt(base + off)).* = value;
}
inline fn rdPhys(addr: u64) u32 {
    return @as(*volatile u32, @ptrFromInt(addr)).*;
}
inline fn wrPhys(addr: u64, value: u32) void {
    @as(*volatile u32, @ptrFromInt(addr)).* = value;
}

fn delayUs(us: u64) void {
    // Both CV1800B and SG2002 use a 25 MHz timebase (tick_cycles = 250000
    // per 10 ms tick); derive ticks per microsecond from the platform value.
    const ticks_per_us: u64 = platform.tick_cycles / 10_000;
    if (ticks_per_us == 0) return;
    const deadline = riscv.time.read() + us * ticks_per_us;
    while (riscv.time.read() < deadline) {}
}

fn delayMs(ms: u64) void {
    delayUs(ms * 1000);
}

fn waitRegClear(off: u32, mask: u32, max_iters: u32) bool {
    var i: u32 = 0;
    while (i < max_iters) : (i += 1) {
        if (rd(off) & mask == 0) return true;
    }
    return false;
}
fn waitRegSet(off: u32, mask: u32, max_iters: u32) bool {
    var i: u32 = 0;
    while (i < max_iters) : (i += 1) {
        if (rd(off) & mask != 0) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// FIFO helpers
// ---------------------------------------------------------------------------

fn writeFifoWords(fifo: u32, data: []const u8) void {
    var i: usize = 0;
    while (i < data.len) : (i += 4) {
        var word: u32 = 0;
        const n = @min(@as(usize, 4), data.len - i);
        var k: usize = 0;
        while (k < n) : (k += 1) {
            word |= @as(u32, data[i + k]) << @intCast(8 * k);
        }
        wr(FIFO(fifo), word);
    }
}

fn readFifoWords(fifo: u32, dst: []u8) void {
    var i: usize = 0;
    var wi: usize = 0;
    while (i < dst.len) : (i += 4) {
        const word = rd(FIFO(fifo));
        const n = @min(@as(usize, 4), dst.len - i);
        var k: usize = 0;
        while (k < n) : (k += 1) {
            dst[i + k] = @truncate(word >> @intCast(8 * k));
        }
        wi += 1;
    }
}

fn flushFifos() void {
    // Flush RX FIFO and all TX FIFOs (TXFNUM 0x10 = all).
    wr(GRSTCTL, GRSTCTL_TXFNUM(0x10) | GRSTCTL_TXFFLSH | GRSTCTL_RXFFLSH);
    _ = waitRegClear(GRSTCTL, GRSTCTL_TXFFLSH | GRSTCTL_RXFFLSH, 200000);
}

fn flushTxFifo(fifo_num: u32) void {
    wr(GRSTCTL, GRSTCTL_TXFNUM(fifo_num) | GRSTCTL_TXFFLSH);
    _ = waitRegClear(GRSTCTL, GRSTCTL_TXFFLSH, 200000);
}

// ---------------------------------------------------------------------------
// PHY / clocks / resets
// ---------------------------------------------------------------------------

fn phyClockResetInit() void {
    // Clocks: AXI4_USB (bit 28), APB_USB (29), USB_125M (30), USB_33K (31)
    // in CLK_EN_1 (0x03002004); USB_12M in CLK_EN_2 (0x03002008) bit 0.
    const clk_base = platform.clk_base;
    const rst_base = platform.rst_base;

    // CLK_USB_33K is fixed-divided from clk_1m (CLK_EN_3 bit5, parent gate),
    // and clk_1m divides the 25 MHz oscillator by 25 (REG_DIV_CLK_1M bits
    // [21:16], one-based).  Linux's CCF enables clk_1m because it is
    // CLK_IS_CRITICAL and the USB PHY requests the 33K "stb" clock; mirror
    // that here so the PHY's 33 kHz clock is actually running.
    wrPhys(clk_base + 0x0c, rdPhys(clk_base + 0x0c) | (1 << 5));
    const div1m = rdPhys(clk_base + 0xfc);
    wrPhys(clk_base + 0xfc, (div1m & ~@as(u32, 0x3f << 16)) | (25 << 16));

    wrPhys(clk_base + 0x04, rdPhys(clk_base + 0x04) | (0xF << 28));
    wrPhys(clk_base + 0x08, rdPhys(clk_base + 0x08) | 0x1);
    // CLK_BYP_0 bits 17/18 are bypass selects: 1 selects the 25 MHz XTAL and
    // 0 selects the FPLL divider path (FPLL 1500 MHz / 12 = 125 MHz,
    // /125 = 12 MHz).  FSBL's sys_switch_all_to_pll() clears the bypass
    // registers; keep them cleared so the USB PHY gets 125 MHz and 12 MHz.
    wrPhys(clk_base + 0x30, rdPhys(clk_base + 0x30) & ~@as(u32, 0x3 << 17));
    delayUs(100);

    // Reset controller (sophgo,cv1800b-reset is active-low per Linux
    // reset-simple: writing 0 asserts, writing 1 releases).
    // RST_USB = 11 (bank 0 / bit 11), RST_COMBO_PHY0 = 58 (bank 1 / bit 26).
    const usb_rst_addr = rst_base;
    const phy_rst_addr = rst_base + 4;
    wrPhys(usb_rst_addr, rdPhys(usb_rst_addr) & ~@as(u32, 1 << 11));
    wrPhys(phy_rst_addr, rdPhys(phy_rst_addr) & ~@as(u32, 1 << 26));
    delayMs(1);
    wrPhys(usb_rst_addr, rdPhys(usb_rst_addr) | (1 << 11));
    wrPhys(phy_rst_addr, rdPhys(phy_rst_addr) | (1 << 26));
    delayMs(5);

    // Top syscon USB PHY control (offset 0x48):
    //   bit1 = VBUS_POWER (clear for device mode)
    //   bit6 = ID_OVERWRITE_EN
    //   bit7 = ID_OVERWRITE_MODE (1 = device)
    const phy_addr = memlayout.usbphy_syscon + memlayout.usbphy_offset;
    var phy = rdPhys(phy_addr);
    phy &= ~@as(u32, 1 << 1);
    phy |= (1 << 6) | (1 << 7);
    wrPhys(phy_addr, phy);
    delayMs(1);
}

// ---------------------------------------------------------------------------
// USB descriptors
// ---------------------------------------------------------------------------

const device_descriptor = [18]u8{
    18, 0x01, // bLength, DEVICE
    0x00, 0x02, // bcdUSB 2.00
    0xEF, 0x02, 0x01, // IAD composite device
    64, // bMaxPacketSize0
    0x25, 0x05, // idVendor 0x0525 (NetChip / Linux ether gadget)
    if (usb_ncm) 0xA1 else 0xA2, 0xA4, // 0xA4A1 CDC Ethernet/NCM, 0xA4A2 RNDIS
    0x00, 0x01, // bcdDevice 1.00
    1, 2, 3, // iManufacturer, iProduct, iSerial
    1, // bNumConfigurations
};

const qualifier_descriptor = [10]u8{
    10, 0x06, // bLength, DEVICE_QUALIFIER
    0x00, 0x02, // bcdUSB
    0xEF, 0x02, 0x01, // class/subclass/protocol
    64, // bMaxPacketSize0
    1, // bNumConfigurations
    0, // reserved
};

fn buildStringDescriptor(index: u8, out: []u8) ?usize {
    if (index == 0) {
        out[0] = 4;
        out[1] = 0x03;
        out[2] = 0x09;
        out[3] = 0x04;
        return 4;
    }
    if (index == 4) {
        // NCM Ethernet Networking functional descriptor: iMACAddress points
        // at a string containing the 12 uppercase hex digits of the *host*
        // interface's MAC.  It must differ from the board's own MAC used by
        // the Ethernet stack, otherwise the host and device share one MAC.
        const hex = "0123456789ABCDEF";
        const n = 12;
        if (2 + n * 2 > out.len) return null;
        out[0] = @intCast(2 + n * 2);
        out[1] = 0x03;
        for (ncm_host_mac, 0..) |b, i| {
            out[2 + i * 4] = hex[b >> 4];
            out[3 + i * 4] = 0;
            out[4 + i * 4] = hex[b & 0xf];
            out[5 + i * 4] = 0;
        }
        return 2 + n * 2;
    }
    const text: []const u8 = switch (index) {
        1 => "vela",
        2 => if (usb_ncm) "vela NCM" else "vela RNDIS",
        3 => "0001",
        else => return null,
    };
    const n = text.len;
    if (2 + n * 2 > out.len) return null;
    out[0] = @intCast(2 + n * 2);
    out[1] = 0x03;
    for (text, 0..) |ch, i| {
        out[2 + i * 2] = ch;
        out[3 + i * 2] = 0;
    }
    return 2 + n * 2;
}

fn buildConfigDescriptor(out: []u8, high_speed: bool) usize {
    const mps: u16 = if (high_speed) 512 else 64;
    var p: usize = 0;
    const append = struct {
        fn bytes(dst: []u8, pos: *usize, src: []const u8) void {
            @memcpy(dst[pos.* .. pos.* + src.len], src);
            pos.* += src.len;
        }
        fn be16(dst: []u8, pos: *usize, v: u16) void {
            dst[pos.*] = @truncate(v);
            dst[pos.* + 1] = @truncate(v >> 8);
            pos.* += 2;
        }
    };

    if (usb_ncm) {
        // CDC-NCM configuration (94 bytes), matching Linux f_ncm descriptors:
        // IAD (CDC/NCM) + control interface + header/union/ethernet/NCM
        // functional descriptors + notify endpoint + data interface alt 0/1
        // with bulk IN/OUT endpoints.
        const total: u16 = 94;
        append.bytes(out, &p, &.{ 9, 0x02 });
        append.be16(out, &p, total);
        append.bytes(out, &p, &.{ 2, 1, 0, 0x80, 0xFA });
        // Interface association: CDC / NCM (0x0D) / none
        append.bytes(out, &p, &.{ 8, 0x0B, 0, 2, 0x02, 0x0D, 0x00, 0 });
        // Communication interface: CDC / NCM / none, 1 interrupt IN endpoint
        append.bytes(out, &p, &.{ 9, 0x04, 0, 0, 1, 0x02, 0x0D, 0x00, 0 });
        // Header functional descriptor (CDC 1.10)
        append.bytes(out, &p, &.{ 5, 0x24, 0x00, 0x10, 0x01 });
        // Union functional descriptor: master 0, slave 1
        append.bytes(out, &p, &.{ 5, 0x24, 0x06, 0x00, 0x01 });
        // Ethernet Networking functional descriptor: iMACAddress=4, no
        // statistics, wMaxSegmentSize=1514 (0x05EA), no multicast/power
        // filters.
        append.bytes(out, &p, &.{ 13, 0x24, 0x0F, 0x04, 0, 0, 0, 0, 0xEA, 0x05, 0, 0, 0 });
        // NCM functional descriptor: NCM 1.00, capabilities = ETH_FILTER.
        // Do not advertise CRC_MODE because the NCM framing here is always
        // non-CRC (NDP16 signature "NCM0"); advertising CRC_MODE may make a
        // host try to enable CRC mode.
        append.bytes(out, &p, &.{ 6, 0x24, 0x1A, 0x00, 0x01, 0x01 });
        // Interrupt IN notification endpoint (16-byte max packet, 32 ms:
        // bInterval 9 at high speed = 2^8 * 125 us, 32 at full speed = 32 ms)
        const notify_interval: u8 = if (high_speed) 9 else 32;
        const notify_ep = [_]u8{ 7, 0x05, 0x81, 0x03, 16, 0, notify_interval };
        append.bytes(out, &p, &notify_ep);
        // Data interface alternate setting 0 (no endpoints)
        append.bytes(out, &p, &.{ 9, 0x04, 1, 0, 0, 0x0A, 0x00, 0x01, 0 });
        // Data interface alternate setting 1 (two bulk endpoints)
        append.bytes(out, &p, &.{ 9, 0x04, 1, 1, 2, 0x0A, 0x00, 0x01, 0 });
        // Bulk IN (EP2 IN)
        append.bytes(out, &p, &.{ 7, 0x05, 0x82, 0x02 });
        append.be16(out, &p, mps);
        append.bytes(out, &p, &.{0});
        // Bulk OUT (EP2 OUT)
        append.bytes(out, &p, &.{ 7, 0x05, 0x02, 0x02 });
        append.be16(out, &p, mps);
        append.bytes(out, &p, &.{0});
        return p;
    }

    const total: u16 = 75;
    // Configuration descriptor
    append.bytes(out, &p, &.{ 9, 0x02 });
    append.be16(out, &p, total);
    append.bytes(out, &p, &.{ 2, 1, 0, 0x80, 0xFA }); // 2 interfaces, cfg 1, bus powered, 500mA
    // Interface association descriptor (CDC Ethernet / RNDIS)
    append.bytes(out, &p, &.{ 8, 0x0B, 0, 2, 0x02, 0x06, 0x00, 0 });
    // CDC communication interface
    append.bytes(out, &p, &.{ 9, 0x04, 0, 0, 1, 0x02, 0x02, 0xFF, 0 });
    // Header, call management, ACM, union functional descriptors
    append.bytes(out, &p, &.{ 5, 0x24, 0x00, 0x10, 0x01 });
    append.bytes(out, &p, &.{ 5, 0x24, 0x01, 0x00, 0x01 });
    append.bytes(out, &p, &.{ 4, 0x24, 0x02, 0x00 });
    append.bytes(out, &p, &.{ 5, 0x24, 0x06, 0x00, 0x01 });
    // Interrupt IN notification endpoint (EP1 IN)
    append.bytes(out, &p, &.{ 7, 0x05, 0x81, 0x03, 8, 0, 9 });
    // CDC data interface
    append.bytes(out, &p, &.{ 9, 0x04, 1, 0, 2, 0x0A, 0x00, 0x00, 0 });
    // Bulk IN (EP2 IN)
    append.bytes(out, &p, &.{ 7, 0x05, 0x82, 0x02 });
    append.be16(out, &p, mps);
    append.bytes(out, &p, &.{0});
    // Bulk OUT (EP2 OUT)
    append.bytes(out, &p, &.{ 7, 0x05, 0x02, 0x02 });
    append.be16(out, &p, mps);
    append.bytes(out, &p, &.{0});
    return p;
}

// ---------------------------------------------------------------------------
// EP0 control transfers
// ---------------------------------------------------------------------------

fn ep0ArmSetup() void {
    // Receive one 8-byte SETUP packet on EP0 OUT.
    wr(DOEPTSIZ(0), DXEPTSIZ_MC(1) | DXEPTSIZ_PKTCNT(1) | DXEPTSIZ_XFERSIZE(8));
    wr(DOEPCTL(0), D0EPCTL_MPS_64 | DXEPCTL_USBACTEP | DXEPCTL_CNAK | DXEPCTL_EPENA);
    // EP0 IN is activated when we have data/status to send.
    wr(DIEPCTL(0), D0EPCTL_MPS_64 | DXEPCTL_USBACTEP);
    setup_pending = false;
    ep0_state = .setup_wait;
}

fn ep0Stall() void {
    wr(DOEPCTL(0), rd(DOEPCTL(0)) | DXEPCTL_STALL | DXEPCTL_CNAK);
    wr(DIEPCTL(0), rd(DIEPCTL(0)) | DXEPCTL_STALL | DXEPCTL_CNAK);
    ep0_state = .setup_wait;
    ep0ArmSetup();
}

fn ep0StatusOut() void {
    // Control read: host sends a zero-length OUT as status stage.
    wr(DOEPTSIZ(0), DXEPTSIZ_PKTCNT(1) | DXEPTSIZ_XFERSIZE(0));
    wr(DOEPCTL(0), D0EPCTL_MPS_64 | DXEPCTL_USBACTEP | DXEPCTL_CNAK | DXEPCTL_EPENA);
    ep0_state = .status_out;
}

fn ep0StatusIn() void {
    // Control write / no-data: device sends a zero-length IN as status stage.
    wr(DIEPTSIZ(0), DXEPTSIZ_PKTCNT(1) | DXEPTSIZ_XFERSIZE(0));
    wr(DIEPCTL(0), D0EPCTL_MPS_64 | DXEPCTL_USBACTEP | DXEPCTL_CNAK | DXEPCTL_EPENA);
    ep0_state = .status_in;
}

fn ep0SendNextDataIn() void {
    if (ctrl_pos < ctrl_len) {
        const chunk: usize = @min(@as(usize, ep0_max_packet), ctrl_len - ctrl_pos);
        wr(DIEPTSIZ(0), DXEPTSIZ_PKTCNT(1) | DXEPTSIZ_XFERSIZE(@intCast(chunk)));
        wr(DIEPCTL(0), D0EPCTL_MPS_64 | DXEPCTL_USBACTEP | DXEPCTL_CNAK | DXEPCTL_EPENA);
        writeFifoWords(0, ctrl_buf[ctrl_pos .. ctrl_pos + chunk]);
        ctrl_pos += chunk;
        ep0_data_in_started = true;
        ep0_state = .data_in;
    } else if (!ep0_data_in_started) {
        // wLength > 0 but the response is empty: send a zero-length data packet.
        wr(DIEPTSIZ(0), DXEPTSIZ_PKTCNT(1) | DXEPTSIZ_XFERSIZE(0));
        wr(DIEPCTL(0), D0EPCTL_MPS_64 | DXEPCTL_USBACTEP | DXEPCTL_CNAK | DXEPCTL_EPENA);
        ep0_data_in_started = true;
        ep0_state = .data_in;
    } else {
        ep0StatusOut();
    }
}

fn handleRndisControlCommand() void {
    // handleControl always writes its response into rndis_resp and returns a
    // slice of it.
    if (rndis.handleControl(ctrl_buf[0..ctrl_len], &rndis_resp)) |resp| {
        rndis_resp_len = resp.len;
        rndis_resp_ready = true;
    }
}

fn handleControlOutComplete() void {
    if (ctrl_is_class) {
        if (usb_ncm) {
            // NCM SetNtbInputSize (4 bytes) / SetMaxDatagramSize (2 bytes)
            if (ctrl_request == 0x86 and ctrl_len >= 4) {
                const v = std.mem.readInt(u32, ctrl_buf[0..4], .little);
                if (v >= 2048 and v <= ntb_in_max_default) ntb_in_size = v;
            } else if (ctrl_request == 0x88 and ctrl_len >= 2) {
                const v = std.mem.readInt(u16, ctrl_buf[0..2], .little);
                if (v >= 64 and v <= ncm.max_frame_len) max_datagram_size = v;
            }
        } else if (ctrl_request == 0x00) {
            handleRndisControlCommand();
        }
    }
    ep0StatusIn();
}

fn ncmBuildNtbParameters(out: []u8) usize {
    @memset(out[0..28], 0);
    std.mem.writeInt(u16, out[0..2], 28, .little); // wLength
    std.mem.writeInt(u16, out[2..4], 0x0001, .little); // NTB16 only
    std.mem.writeInt(u32, out[4..8], ntb_in_max_default, .little); // dwNtbInMaxSize
    std.mem.writeInt(u16, out[8..10], 4, .little); // wNdpInDivisor
    std.mem.writeInt(u16, out[10..12], 0, .little); // wNdpInPayloadRemainder
    std.mem.writeInt(u16, out[12..14], 4, .little); // wNdpInAlignment
    std.mem.writeInt(u16, out[14..16], 0, .little); // wPadding1
    std.mem.writeInt(u32, out[16..20], ncm_max_ntb_out, .little); // dwNtbOutMaxSize
    std.mem.writeInt(u16, out[20..22], 4, .little); // wNdpOutDivisor
    std.mem.writeInt(u16, out[22..24], 0, .little); // wNdpOutPayloadRemainder
    std.mem.writeInt(u16, out[24..26], 4, .little); // wNdpOutAlignment
    std.mem.writeInt(u16, out[26..28], 1, .little); // wNtbOutMaxDatagrams
    return 28;
}

fn ncmControlIn(req: u8, wlength: u16, handled: *bool) void {
    switch (req) {
        0x80 => { // GET_NTB_PARAMETERS
            ctrl_len = ncmBuildNtbParameters(ctrl_buf[0..]);
        },
        0x83 => { // GET_NTB_FORMAT: 0 = NTB16
            std.mem.writeInt(u16, ctrl_buf[0..2], 0, .little);
            ctrl_len = 2;
        },
        0x85 => { // GET_NTB_INPUT_SIZE
            std.mem.writeInt(u32, ctrl_buf[0..4], ntb_in_size, .little);
            ctrl_len = 4;
        },
        0x81 => { // GET_NET_ADDRESS: host-side MAC
            @memcpy(ctrl_buf[0..6], &ncm_host_mac);
            ctrl_len = 6;
        },
        0x87 => { // GET_MAX_DATAGRAM_SIZE
            std.mem.writeInt(u16, ctrl_buf[0..2], max_datagram_size, .little);
            ctrl_len = 2;
        },
        0x89 => { // GET_CRC_MODE: 0 = no CRC
            std.mem.writeInt(u16, ctrl_buf[0..2], 0, .little);
            ctrl_len = 2;
        },
        else => {
            handled.* = false;
        },
    }
    _ = wlength;
}

fn ncmControlOutNoData(req: u8, wvalue: u16) bool {
    switch (req) {
        0x40 => { // SET_ETHERNET_MULTICAST_FILTERS with no addresses
            return wvalue == 0;
        },
        0x41 => { // SET_ETHERNET_PM_PATTERN_FILTER (not advertised)
            return true;
        },
        0x43 => { // USB_CDC_SET_ETHERNET_PACKET_FILTER
            ncm_packet_filter = wvalue;
            return true;
        },
        0x84 => { // SET_NTB_FORMAT: only NTB16
            return wvalue == 0;
        },
        0x8A => { // SET_CRC_MODE: only no CRC
            return wvalue == 0;
        },
        else => return false,
    }
}

fn handleSetup() void {
    const bm = setup_buf[0];
    const req = setup_buf[1];
    const wvalue = std.mem.readInt(u16, setup_buf[2..4], .little);
    const windex = std.mem.readInt(u16, setup_buf[4..6], .little);
    const wlength = std.mem.readInt(u16, setup_buf[6..8], .little);

    const dir_in = (bm & 0x80) != 0;
    const req_type = bm & 0x60;
    const standard: u8 = 0x00;
    const class: u8 = 0x20;

    ctrl_dir_in = dir_in;
    ctrl_len = 0;
    ctrl_pos = 0;
    ctrl_out_expected = 0;
    ctrl_is_rndis = false;
    ctrl_is_class = false;
    ctrl_request = req;
    ep0_data_in_started = false;

    if (dir_in and wlength > 0) {
        // Default IN response length; filled below.
        ctrl_len = 0;
        var handled = true;

        if (req_type == standard) {
            switch (req) {
                6 => { // GET_DESCRIPTOR
                    const desc_type: u8 = @truncate(wvalue >> 8);
                    const desc_index: u8 = @truncate(wvalue & 0xff);
                    switch (desc_type) {
                        1 => { // DEVICE
                            @memcpy(ctrl_buf[0..device_descriptor.len], &device_descriptor);
                            ctrl_len = device_descriptor.len;
                        },
                        2 => { // CONFIGURATION
                            ctrl_len = buildConfigDescriptor(ctrl_buf[0..], is_high_speed);
                        },
                        3 => { // STRING
                            if (buildStringDescriptor(desc_index, ctrl_buf[0..])) |n| {
                                ctrl_len = n;
                            } else handled = false;
                        },
                        6 => { // DEVICE_QUALIFIER
                            @memcpy(ctrl_buf[0..qualifier_descriptor.len], &qualifier_descriptor);
                            ctrl_len = qualifier_descriptor.len;
                        },
                        7 => { // OTHER_SPEED_CONFIGURATION
                            ctrl_len = buildConfigDescriptor(ctrl_buf[0..], !is_high_speed);
                            ctrl_buf[1] = 7;
                        },
                        else => handled = false,
                    }
                },
                8 => { // GET_CONFIGURATION
                    ctrl_buf[0] = if (configured) 1 else 0;
                    ctrl_len = 1;
                },
                0 => { // GET_STATUS
                    ctrl_buf[0] = 0;
                    ctrl_buf[1] = 0;
                    ctrl_len = 2;
                },
                10 => { // GET_INTERFACE
                    ctrl_buf[0] = if (usb_ncm and windex == 1) ncm_alt else 0;
                    ctrl_len = 1;
                },
                else => handled = false,
            }
        } else if (req_type == class) {
            if (usb_ncm) {
                ncmControlIn(req, wlength, &handled);
            } else if (req == 0x01) { // RNDIS GET_ENCAPSULATED_RESPONSE
                if (rndis_resp_ready) {
                    const n = @min(@min(rndis_resp_len, @as(usize, wlength)), ctrl_buf.len);
                    @memcpy(ctrl_buf[0..n], rndis_resp[0..n]);
                    ctrl_len = n;
                    rndis_resp_ready = false;
                } else {
                    handled = false;
                }
            } else {
                handled = false;
            }
        } else {
            handled = false;
        }

        if (!handled) {
            ep0Stall();
            return;
        }
        const n = @min(ctrl_len, @as(usize, wlength));
        ctrl_len = n;
        ep0SendNextDataIn();
        return;
    }

    // No IN data stage.
    if (req_type == standard) {
        switch (req) {
            5 => { // SET_ADDRESS: DWC2 applies the new address at the end of status stage.
                const dcfg = rd(DCFG);
                wr(DCFG, (dcfg & ~DCFG_DEVADDR_MASK) | (@as(u32, wvalue) << 4 & DCFG_DEVADDR_MASK));
                ep0StatusIn();
            },
            9 => { // SET_CONFIGURATION
                pending_config = wvalue;
                config_change_pending = true;
                ep0StatusIn();
            },
            1, 3 => { // CLEAR_FEATURE / SET_FEATURE
                ep0StatusIn();
            },
            11 => { // SET_INTERFACE (bRequest 0x0B; 10 is GET_INTERFACE)
                if (usb_ncm) {
                    const intf: u8 = @truncate(windex);
                    const alt: u8 = @truncate(wvalue);
                    if (intf == 1) {
                        if (alt > 1) {
                            ep0Stall();
                            return;
                        }
                        ncm_alt = alt;
                        if (alt == 1) {
                            configureDataEndpoints();
                            startNcmNotify();
                        } else {
                            disableDataEndpoints();
                            ncm_notify_retry = 0;
                        }
                    } else if (intf == 0) {
                        if (alt != 0) {
                            ep0Stall();
                            return;
                        }
                        // Selecting the control interface re-arms the
                        // notification endpoint and restarts link-up
                        // notifications (Linux f_ncm does the same).
                        disableEndpoint(DIEPCTL(1));
                        flushTxFifo(1);
                        wr(DIEPINT(1), rd(DIEPINT(1)));
                        parkNotifyEndpoint(ncm_notify_mps);
                        resetNcmNotify();
                        startNcmNotify();
                    }
                }
                ep0StatusIn();
            },
            else => ep0Stall(),
        }
        return;
    }

    if (req_type == class) {
        ctrl_is_class = true;
        if (!dir_in and wlength > 0) {
            if (usb_ncm) {
                // SetNtbInputSize: spec 8-byte struct, Linux/macOS send 4
                // (dwNtbInMaxSize); SetMaxDatagramSize is 2 bytes; the
                // optional multicast-filter and SetNetAddress payloads are
                // accepted and ignored.
                if (req == 0x86) {
                    if (wlength != 4 and wlength != 8) {
                        ep0Stall();
                        return;
                    }
                } else if (req == 0x88) {
                    if (wlength != 2) {
                        ep0Stall();
                        return;
                    }
                } else if (req == 0x40) {
                    // EP0 OUT XFERSIZE is 7 bits; a real multicast list is
                    // only a few 6-byte addresses.
                    if (wlength > 127) {
                        ep0Stall();
                        return;
                    }
                } else if (req == 0x82) {
                    if (wlength != 6) {
                        ep0Stall();
                        return;
                    }
                } else {
                    ep0Stall();
                    return;
                }
            }
            // Control write with data stage (e.g. SEND_ENCAPSULATED_COMMAND,
            // NCM SetNtbInputSize).
            ctrl_is_rndis = (!usb_ncm and req == 0x00);
            const want: usize = @min(@as(usize, wlength), ctrl_buf.len);
            ctrl_out_expected = want;
            ctrl_len = 0;
            // DWC2 should not receive more than the requested length; clamp the
            // transfer size to the buffer we have.
            const packets: u32 = @intCast((want + ep0_max_packet - 1) / ep0_max_packet);
            wr(DOEPTSIZ(0), DXEPTSIZ_PKTCNT(if (packets == 0) 1 else packets) | DXEPTSIZ_XFERSIZE(@intCast(want)));
            wr(DOEPCTL(0), D0EPCTL_MPS_64 | DXEPCTL_USBACTEP | DXEPCTL_CNAK | DXEPCTL_EPENA);
            ep0_state = .data_out;
        } else if (!dir_in) {
            // Class request with no data (packet filter, NCM format/CRC...)
            if (usb_ncm and !ncmControlOutNoData(req, wvalue)) {
                ep0Stall();
                return;
            }
            ep0StatusIn();
        } else {
            ep0Stall();
        }
        return;
    }

    ep0Stall();
}

fn handleEp0InComplete() void {
    // DIEPINT(0).XFERCOMPL
    wr(DIEPINT(0), rd(DIEPINT(0)));
    switch (ep0_state) {
        .data_in => ep0SendNextDataIn(),
        .status_in => {
            if (config_change_pending) {
                config_change_pending = false;
                applyConfiguration(pending_config);
            }
            ep0ArmSetup();
        },
        else => {},
    }
}

fn handleEp0OutDone() void {
    wr(DOEPINT(0), rd(DOEPINT(0)));
    switch (ep0_state) {
        .data_out => handleControlOutComplete(),
        .status_out => ep0ArmSetup(),
        .setup_wait => {},
        else => {},
    }
}

// ---------------------------------------------------------------------------
// Data endpoints
// ---------------------------------------------------------------------------

fn dataEndpointsActive() bool {
    if (!configured) return false;
    if (usb_ncm) return ncm_alt == 1;
    return true;
}

fn armBulkOut() void {
    if (!dataEndpointsActive()) return;
    const size: u32 = bulk_out_xfer_limit;
    const packets: u32 = (size + bulk_mps - 1) / bulk_mps;
    const dpid = rd(DOEPCTL(2)) & DXEPCTL_DPID;
    wr(DOEPTSIZ(2), DXEPTSIZ_PKTCNT(packets) | DXEPTSIZ_XFERSIZE(size));
    wr(DOEPCTL(2), DXEPCTL_USBACTEP | DXEPCTL_EPTYPE_BULK | DXEPCTL_MPS(bulk_mps) | dpid | DXEPCTL_CNAK | DXEPCTL_EPENA);
}

fn disableEndpoint(ctl_off: u32) void {
    var ctrl = rd(ctl_off);
    if (ctrl & DXEPCTL_EPENA != 0) {
        // Ask the core to stop the transfer, then clear the active bits the
        // same way Linux's dwc2 gadget does.
        wr(ctl_off, ctrl | DXEPCTL_EPDIS);
        _ = waitRegClear(ctl_off, DXEPCTL_EPENA, 100000);
        ctrl = rd(ctl_off);
    }
    ctrl &= ~(DXEPCTL_EPENA | DXEPCTL_USBACTEP);
    ctrl |= DXEPCTL_SNAK;
    wr(ctl_off, ctrl);
}

fn parkNotifyEndpoint(mps: u32) void {
    // Keep the interrupt IN endpoint active but not transferring.  Linux's
    // dwc2 gadget sets USBACTEP/EPTYPE/MPS/TXFNUM and D0PID when enabling an
    // endpoint, and sets EPENA only when a request is queued.
    wr(DIEPCTL(1), DXEPCTL_USBACTEP | DXEPCTL_EPTYPE_INTERRUPT | DXEPCTL_MPS(mps) |
        DXEPCTL_TXFNUM(1) | DXEPCTL_SETD0PID | DXEPCTL_SNAK);
}

fn configureDataEndpoints() void {
    if (!configured) return;
    bulk_out_len = 0;
    tx_active = false;
    tx_zlp_active = false;
    tx_count = 0;
    tx_head = 0;
    tx_tail = 0;
    // Reset both bulk endpoint data toggles to DATA0 when (re)activating the
    // data interface alternate setting.
    wr(DOEPCTL(2), DXEPCTL_USBACTEP | DXEPCTL_EPTYPE_BULK | DXEPCTL_MPS(bulk_mps) |
        DXEPCTL_SETD0PID);
    armBulkOut();
    // EP2 IN bulk: configured with D0PID, activated by the first transmit.
    wr(DIEPCTL(2), DXEPCTL_USBACTEP | DXEPCTL_EPTYPE_BULK | DXEPCTL_MPS(bulk_mps) |
        DXEPCTL_TXFNUM(2) | DXEPCTL_SETD0PID);
    wr(DIEPINT(2), rd(DIEPINT(2)));
    wr(DOEPINT(2), rd(DOEPINT(2)));
}

fn disableDataEndpoints() void {
    tx_active = false;
    tx_zlp_active = false;
    tx_count = 0;
    tx_head = 0;
    tx_tail = 0;
    bulk_out_len = 0;
    disableEndpoint(DIEPCTL(2));
    disableEndpoint(DOEPCTL(2));
    flushTxFifo(2);
    wr(DIEPINT(2), rd(DIEPINT(2)));
    wr(DOEPINT(2), rd(DOEPINT(2)));
}

fn armNcmNotifyPacket(data: []const u8) void {
    const dpid = rd(DIEPCTL(1)) & DXEPCTL_DPID;
    wr(DIEPTSIZ(1), DXEPTSIZ_MC(1) | DXEPTSIZ_PKTCNT(1) | DXEPTSIZ_XFERSIZE(@intCast(data.len)));
    wr(DIEPCTL(1), DXEPCTL_USBACTEP | DXEPCTL_EPTYPE_INTERRUPT | DXEPCTL_MPS(ncm_notify_mps) |
        DXEPCTL_TXFNUM(1) | dpid | DXEPCTL_CNAK | DXEPCTL_EPENA);
    writeFifoWords(1, data);
}

fn armNcmNotifyNext() void {
    switch (ncm_notify_stage) {
        .speed => {
            var pkt: [16]u8 = undefined;
            const bitrate: u32 = if (is_high_speed) 480_000_000 else 12_000_000;
            const n = ncm.buildSpeedChange(&pkt, bitrate, bitrate);
            armNcmNotifyPacket(pkt[0..n]);
        },
        .connect => {
            var pkt: [8]u8 = undefined;
            const n = ncm.buildNetworkConnection(&pkt, true);
            armNcmNotifyPacket(pkt[0..n]);
        },
        else => {},
    }
}

/// Start a SPEED_CHANGE -> NETWORK_CONNECTION notification pair if EP1 is
/// idle.  Works in both data-interface alternate settings: macOS requires the
/// connection notification before it will select alternate setting 1.
fn startNcmNotify() void {
    if (!usb_ncm or !configured) return;
    if (ncm_notify_stage != .idle and ncm_notify_stage != .done) return;
    ncm_notify_stage = .speed;
    ncm_notify_retry = 0;
    armNcmNotifyNext();
}

fn resetNcmNotify() void {
    ncm_notify_stage = .idle;
    ncm_notify_retry = 0;
}

fn handleNcmNotifyComplete() void {
    if (!usb_ncm or !configured) {
        resetNcmNotify();
        return;
    }
    switch (ncm_notify_stage) {
        .speed => {
            ncm_notify_stage = .connect;
            armNcmNotifyNext();
        },
        .connect => {
            ncm_notify_stage = .done;
            // If the host still has not selected alt 1, repeat the pair.
            ncm_notify_retry = if (ncm_alt == 1) 0 else 50;
        },
        else => {},
    }
}

fn applyConfiguration(cfg: u32) void {
    pending_config = 0;
    resetNcmNotify();
    const notify_mps: u32 = if (usb_ncm) ncm_notify_mps else 8;
    if (cfg == 1) {
        configured = true;
        ncm_alt = 0;
        if (usb_ncm) {
            ncm_seq = 0;
            ntb_in_size = ntb_in_max_default;
            max_datagram_size = 1514;
            ncm_packet_filter = 0;
        }
        // EP1 IN: interrupt notification endpoint, configured in NAK.
        disableEndpoint(DIEPCTL(1));
        flushTxFifo(1);
        wr(DIEPINT(1), rd(DIEPINT(1)));
        parkNotifyEndpoint(notify_mps);
        if (usb_ncm) {
            // CDC-NCM activates the bulk endpoints only when the host selects
            // alternate setting 1 of the data interface (SET_INTERFACE).
            disableDataEndpoints();
            // Announce link-up immediately.  Linux/macOS may wait for this
            // notification before selecting the data alternate setting.
            startNcmNotify();
        } else {
            configureDataEndpoints();
        }
    } else {
        configured = false;
        ncm_alt = 0;
        resetNcmNotify();
        disableEndpoint(DIEPCTL(1));
        flushTxFifo(1);
        wr(DIEPINT(1), rd(DIEPINT(1)));
        disableDataEndpoints();
    }
}

fn processBulkOut() void {
    if (usb_ncm) {
        var dgs: [8]ncm.Datagram = undefined;
        const cnt = ncm.parse(bulk_out_buf[0..bulk_out_len], &dgs);
        for (dgs[0..cnt]) |dg| {
            if (rx_callback) |cb| cb(dg.data);
        }
        return;
    }
    var off: usize = 0;
    var packets: usize = 0;
    while (off + 44 <= bulk_out_len and packets < 4) : (packets += 1) {
        const pkt = bulk_out_buf[off..bulk_out_len];
        if (rndis.unwrapFrame(pkt)) |frame| {
            if (rx_callback) |cb| cb(frame);
        }
        const msg_len: usize = std.mem.readInt(u32, pkt[4..8], .little);
        if (msg_len == 0 or msg_len > bulk_out_len - off) break;
        off += (msg_len + 3) & ~@as(usize, 3);
    }
}

fn handleBulkOutDone() void {
    wr(DOEPINT(2), rd(DOEPINT(2)));
    if (!dataEndpointsActive()) {
        bulk_out_len = 0;
        return;
    }
    processBulkOut();
    bulk_out_len = 0;
    armBulkOut();
}

fn fillTxFifo() void {
    if (!tx_active) return;
    const slot = &txq[tx_head];
    while (tx_cur_written < tx_cur_len) {
        const avail_words = rd(DTXFSTS(2)) & 0xffff;
        if (avail_words == 0) break;
        const avail_bytes: usize = @as(usize, avail_words) * 4;
        const remaining = tx_cur_len - tx_cur_written;
        const n = @min(remaining, avail_bytes);
        // Fifo writes are 32-bit; keep the final write aligned to a word.
        writeFifoWords(2, slot.data[tx_cur_written .. tx_cur_written + n]);
        tx_cur_written += n;
    }
}

fn startBulkTx() void {
    if (tx_active or tx_zlp_active or tx_count == 0 or !dataEndpointsActive()) return;
    const slot = &txq[tx_head];
    tx_cur_len = slot.len;
    tx_cur_written = 0;
    if (tx_cur_len == 0) {
        popTx();
        return;
    }
    const packets: u32 = @intCast((tx_cur_len + bulk_mps - 1) / bulk_mps);
    const dpid = rd(DIEPCTL(2)) & DXEPCTL_DPID;
    wr(DIEPTSIZ(2), DXEPTSIZ_MC(1) | DXEPTSIZ_PKTCNT(packets) | DXEPTSIZ_XFERSIZE(@intCast(tx_cur_len)));
    wr(DIEPCTL(2), DXEPCTL_USBACTEP | DXEPCTL_EPTYPE_BULK | DXEPCTL_MPS(bulk_mps) |
        DXEPCTL_TXFNUM(2) | dpid | DXEPCTL_CNAK | DXEPCTL_EPENA);
    tx_active = true;
    fillTxFifo();
}

fn popTx() void {
    if (tx_count == 0) return;
    tx_head = (tx_head + 1) % tx_slots;
    tx_count -= 1;
}

fn pollBulkTx() void {
    const ints = rd(DIEPINT(2));
    if (ints != 0) {
        wr(DIEPINT(2), ints);
        if (ints & DXEPINT_EPDISBLD != 0) {
            // Endpoint was disabled by a bus reset or configuration change.
            tx_active = false;
            tx_zlp_active = false;
        }
        if (ints & DXEPINT_XFERCOMPL != 0) {
            if (tx_zlp_active) {
                tx_zlp_active = false;
                popTx();
                startBulkTx();
                return;
            }
            if (tx_active) {
                tx_active = false;
                // Bulk transfers must end in a short packet.  If the data
                // length is an exact multiple of bulk_mps, append a ZLP
                // (matching Linux u_ether's req->zero behavior).
                if (tx_cur_len % bulk_mps == 0) {
                    tx_zlp_active = true;
                    const dpid = rd(DIEPCTL(2)) & DXEPCTL_DPID;
                    wr(DIEPTSIZ(2), DXEPTSIZ_MC(1) | DXEPTSIZ_PKTCNT(1) | DXEPTSIZ_XFERSIZE(0));
                    wr(DIEPCTL(2), DXEPCTL_USBACTEP | DXEPCTL_EPTYPE_BULK | DXEPCTL_MPS(bulk_mps) |
                        DXEPCTL_TXFNUM(2) | dpid | DXEPCTL_CNAK | DXEPCTL_EPENA);
                    return;
                }
                popTx();
                startBulkTx();
                return;
            }
        }
    }
    if (tx_active) {
        fillTxFifo();
    } else if (!tx_zlp_active) {
        startBulkTx();
    }
}

// ---------------------------------------------------------------------------
// RX FIFO / bus events
// ---------------------------------------------------------------------------

var rx_callback: ?*const fn (frame: []const u8) void = null;

fn handleRxFifo() void {
    var guard: usize = 0;
    while (guard < 128) : (guard += 1) {
        if (rd(GINTSTS) & GINTSTS_RXFLVL == 0) break;

        const sts = rd(GRXSTSP);
        const epnum = sts & 0xf;
        const pktsts = (sts >> 17) & 0xf;
        const bcnt = (sts >> 4) & 0x7ff;

        switch (pktsts) {
            PKTSTS_SETUPRX => {
                if (epnum == 0 and bcnt >= 8) {
                    readFifoWords(0, setup_buf[0..]);
                    setup_pending = true;
                    var extra: usize = bcnt - 8;
                    if (extra > 0) {
                        var tmp: [64]u8 = undefined;
                        while (extra > 0) {
                            const n = @min(extra, tmp.len);
                            readFifoWords(0, tmp[0..n]);
                            extra -= n;
                        }
                    }
                } else if (bcnt > 0) {
                    // Unexpected setup data: drain.
                    var tmp: [64]u8 = undefined;
                    var left = bcnt;
                    while (left > 0) {
                        const n = @min(left, tmp.len);
                        readFifoWords(epnum, tmp[0..n]);
                        left -= n;
                    }
                }
            },
            PKTSTS_SETUPDONE => {
                if (epnum == 0 and setup_pending) {
                    setup_pending = false;
                    handleSetup();
                }
            },
            PKTSTS_OUTRX => {
                if (epnum == 0) {
                    if (ep0_state == .data_out and bcnt > 0) {
                        const room = ctrl_out_expected -| ctrl_len;
                        const n = @min(@as(usize, bcnt), room);
                        if (n > 0) {
                            readFifoWords(0, ctrl_buf[ctrl_len .. ctrl_len + n]);
                            ctrl_len += n;
                        }
                        var drop: usize = bcnt - n;
                        var tmp: [64]u8 = undefined;
                        while (drop > 0) {
                            const k = @min(drop, tmp.len);
                            readFifoWords(0, tmp[0..k]);
                            drop -= k;
                        }
                    } else if (bcnt > 0) {
                        var tmp: [64]u8 = undefined;
                        var left: usize = bcnt;
                        while (left > 0) {
                            const n = @min(left, tmp.len);
                            readFifoWords(0, tmp[0..n]);
                            left -= n;
                        }
                    }
                } else if (epnum == 2) {
                    const room = bulk_out_buf.len - bulk_out_len;
                    const n = @min(@as(usize, bcnt), room);
                    if (n > 0) {
                        readFifoWords(2, bulk_out_buf[bulk_out_len .. bulk_out_len + n]);
                        bulk_out_len += n;
                    }
                    var drop: usize = bcnt - n;
                    var tmp: [64]u8 = undefined;
                    while (drop > 0) {
                        const k = @min(drop, tmp.len);
                        readFifoWords(2, tmp[0..k]);
                        drop -= k;
                    }
                } else if (bcnt > 0) {
                    var tmp: [64]u8 = undefined;
                    var left: usize = bcnt;
                    while (left > 0) {
                        const n = @min(left, tmp.len);
                        readFifoWords(epnum, tmp[0..n]);
                        left -= n;
                    }
                }
            },
            PKTSTS_OUTDONE => {
                if (epnum == 0) {
                    handleEp0OutDone();
                } else if (epnum == 2) {
                    handleBulkOutDone();
                }
            },
            PKTSTS_OUTNAK => {},
            else => {
                if (bcnt > 0 and pktsts == PKTSTS_OUTRX) {}
            },
        }
    }
}

fn handleBusReset() void {
    // Reset device address and all data endpoint state.
    wr(DCFG, (rd(DCFG) & ~(DCFG_DEVADDR_MASK | DCFG_DEVSPD_MASK)) | DCFG_DEVSPD_HS | DCFG_EPMISCNT_1);
    configured = false;
    pending_config = 0;
    config_change_pending = false;
    tx_active = false;
    tx_zlp_active = false;
    tx_count = 0;
    tx_head = 0;
    tx_tail = 0;
    bulk_out_len = 0;
    ctrl_len = 0;
    setup_pending = false;
    rndis_resp_ready = false;
    rndis.resetState();
    rndis.packet_filter = 0;
    ncm_alt = 0;
    ncm_seq = 0;
    ntb_in_size = ntb_in_max_default;
    max_datagram_size = 1514;
    ncm_packet_filter = 0;
    ncm_notify_stage = .idle;
    ncm_notify_retry = 0;
    disableEndpoint(DIEPCTL(1));
    disableEndpoint(DIEPCTL(2));
    disableEndpoint(DOEPCTL(2));
    wr(DIEPINT(1), rd(DIEPINT(1)));
    wr(DIEPINT(2), rd(DIEPINT(2)));
    wr(DOEPINT(2), rd(DOEPINT(2)));
    flushFifos();
    // Re-arm EP0 for the first GET_DESCRIPTOR after reset.
    ep0ArmSetup();
}

fn handleEnumDone() void {
    const dsts = rd(DSTS);
    is_high_speed = ((dsts & DSTS_ENUMSPD_MASK) == DSTS_ENUMSPD_HS);
    bulk_mps = if (is_high_speed) 512 else 64;
}

fn pollBusEvents() void {
    const sts = rd(GINTSTS);
    if (sts & GINTSTS_USBRST != 0) {
        wr(GINTSTS, GINTSTS_USBRST);
        handleBusReset();
        return;
    }
    if (sts & GINTSTS_ENUMDONE != 0) {
        wr(GINTSTS, GINTSTS_ENUMDONE);
        handleEnumDone();
    }
    const other = GINTSTS_USBSUSP | GINTSTS_WKUPINT | GINTSTS_ERLYSUSP |
        GINTSTS_CONIDSTSCHNG | GINTSTS_GOUTNAKEFF | GINTSTS_GINNAKEFF |
        GINTSTS_SESSREQINT | GINTSTS_RESETDET | GINTSTS_LPMTRANRCVD |
        GINTSTS_OTGINT | GINTSTS_NPTXFEMP;
    if (sts & other != 0) {
        wr(GINTSTS, sts & other);
    }
}

// ---------------------------------------------------------------------------
// Core initialisation
// ---------------------------------------------------------------------------

/// Core soft reset matching Linux dwc2_core_reset().  DWC2 4.20a (the core in
/// CV1800B/SG2002) does not signal completion by clearing CSFTRST; it raises
/// GRSTCTL.CSFTRST_DONE (bit 29), after which software must clear CSFTRST and
/// write CSFTRST_DONE back.  Waiting only for bit 0 to clear leaves the newer
/// core stuck in soft reset, so no USB device ever enumerates.
fn softResetCore() void {
    const rev = rd(GSNPSID) & 0xffff;
    _ = waitRegSet(GRSTCTL, GRSTCTL_AHBIDLE, 200000);
    wr(GRSTCTL, rd(GRSTCTL) | GRSTCTL_CSFTRST);
    if (rev < DWC2_CORE_REV_4_20A) {
        _ = waitRegClear(GRSTCTL, GRSTCTL_CSFTRST, 200000);
    } else {
        _ = waitRegSet(GRSTCTL, GRSTCTL_CSFTRST_DONE, 200000);
        var greset = rd(GRSTCTL);
        greset &= ~GRSTCTL_CSFTRST;
        greset |= GRSTCTL_CSFTRST_DONE;
        wr(GRSTCTL, greset);
    }
    _ = waitRegSet(GRSTCTL, GRSTCTL_AHBIDLE, 200000);
    delayUs(100);
}

fn coreInit() void {
    softResetCore();

    // Select the UTMI+ PHY interface and data width reported by GHWCFG4,
    // mirroring Linux's dwc2_set_cv182x_params()/dwc2_hs_phy_init().  The
    // CV182x PHY is 16-bit; "8 or 16" (field value 2) is treated as 16-bit.
    const hwcfg4 = rd(GHWCFG4);
    const utmi_width = (hwcfg4 >> 14) & 0x3;
    const phy_is_16 = utmi_width != 0;

    var usbcfg = rd(GUSBCFG);
    const usbcfg_old = usbcfg;
    usbcfg &= ~(GUSBCFG_ULPI_UTMI_SEL | GUSBCFG_PHYIF16);
    if (phy_is_16) usbcfg |= GUSBCFG_PHYIF16;
    usbcfg &= ~GUSBCFG_USBTRDTIM_MASK;
    usbcfg |= (if (phy_is_16) @as(u32, 5) else 9) << 10;
    if (usbcfg != usbcfg_old) {
        wr(GUSBCFG, usbcfg);
        softResetCore();
        usbcfg = rd(GUSBCFG);
    }

    // Linux dwc2_phy_init(): for a UTMI PHY clear the ULPI-only FSLS and
    // clock-suspend bits AFTER the post-PHY-configuration core reset.
    usbcfg = rd(GUSBCFG);
    usbcfg &= ~(GUSBCFG_ULPI_FS_LS | GUSBCFG_ULPI_CLK_SUSP_M);
    // dwc2_hsotg_core_init_disconnected(): TOUTCAL = 7, drop HNP/SRP and force
    // device mode (preserving the selected PHY width and turnaround time).
    usbcfg &= ~(GUSBCFG_FORCEHOSTMODE | GUSBCFG_HNPCAP | GUSBCFG_SRPCAP |
        GUSBCFG_TOUTCAL_MASK);
    usbcfg |= GUSBCFG_FORCEDEVMODE | 7;
    wr(GUSBCFG, usbcfg);
    delayUs(100);

    // Put the core into the disconnected state while it is configured.
    wr(DCTL, rd(DCTL) | DCTL_SFTDISCON);
    delayUs(100);

    // Program all dedicated device FIFOs.  The core has 3072 words of FIFO
    // RAM (reported by GHWCFG3); our layout uses fifo_end words starting at 0.
    wr(GRXFSIZ, rx_fifo_words);
    wr(GNPTXFSIZ, np_tx_start | (np_tx_words << 16));
    wr(DPTXFSIZN(1), ep1_tx_start | (ep1_tx_words << 16));
    wr(DPTXFSIZN(2), ep2_tx_start | (ep2_tx_words << 16));
    wr(DPTXFSIZN(3), ep3_tx_start | (ep3_tx_words << 16));
    wr(DPTXFSIZN(4), ep4_tx_start | (ep4_tx_words << 16));
    wr(DPTXFSIZN(5), ep5_tx_start | (ep5_tx_words << 16));
    wr(DPTXFSIZN(6), ep6_tx_start | (ep6_tx_words << 16));
    const total_words = (rd(GHWCFG3) >> 16) & 0xffff;
    wr(GDFIFOCFG, (total_words & 0xffff) | (fifo_end << 16));
    flushFifos();

    // Clear interrupt status and configure masks like Linux's non-DMA gadget
    // init.  We still poll raw status registers instead of taking IRQ 30.
    wr(GOTGINT, 0xffffffff);
    wr(GINTSTS, 0xffffffff);
    wr(GINTMSK, 0);
    wr(DAINTMSK, 0);
    wr(DIEPMSK, 0);
    wr(DOEPMSK, 0);

    // High-speed capable device, 1 endpoint-mismatch count.
    wr(DCFG, DCFG_DEVSPD_HS | DCFG_EPMISCNT_1);

    // Slave FIFO mode without DMA; enable global interrupts and FIFO-empty
    // level signalling (as Linux's non-DMA path does) so the core updates all
    // endpoint/RX status bits we poll.
    wr(GAHBCFG, GAHBCFG_GLBL_INTR_EN | GAHBCFG_NP_TXF_EMP_LVL |
        GAHBCFG_P_TXF_EMP_LVL);
    wr(DIEPMSK, DIEPMSK_INIT);
    wr(DOEPMSK, DOEPMSK_INIT);
    wr(DAINTMSK, DAINTMSK_INIT);
    wr(GINTMSK, GINTMSK_INIT);

    // DWC2 power-on programming done handshake.
    wr(DCTL, rd(DCTL) | DCTL_PWRONPRGDONE);
    delayUs(10);
    wr(DCTL, rd(DCTL) & ~DCTL_PWRONPRGDONE);

    // Arm EP0 for SETUP, clear global NAKs, keep soft-disconnect asserted for
    // at least 3 ms so the host sees a clean attach, then connect.
    ep0ArmSetup();
    wr(DCTL, rd(DCTL) | DCTL_CGOUTNAK | DCTL_CGNPINNAK);
    delayMs(3);
    wr(DCTL, rd(DCTL) & ~DCTL_SFTDISCON);
}

pub fn init() void {
    rndis.init(platform.net_mac);

    // Do not touch the controller unless the CV1800B/SG2002 clock/PHY setup is in use.
    if (!platform.use_dwc2_rndis) return;

    phyClockResetInit();

    const id = rd(GSNPSID);
    log.info("DWC2 core id {x}", .{id});
    if (id == 0 or id == 0xffffffff) {
        log.err("DWC2 not responding; RNDIS gadget disabled", .{});
        return;
    }

    coreInit();
    present = true;
    log.info("DWC2 {s} gadget initialized (mac {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2})", .{
        if (usb_ncm) "NCM" else "RNDIS",
        platform.net_mac[0],
        platform.net_mac[1],
        platform.net_mac[2],
        platform.net_mac[3],
        platform.net_mac[4],
        platform.net_mac[5],
    });
}

pub fn getMac() ?[6]u8 {
    return platform.net_mac;
}

pub fn tx(frame: []const u8) bool {
    if (!platform.use_dwc2_rndis or !present or !dataEndpointsActive()) return false;
    if (tx_count >= tx_slots) return false;
    const slot = &txq[tx_tail];
    const n = if (usb_ncm) blk: {
        const len = ncm.wrapFrame(frame, ncm_seq, slot.data[0..]) orelse return false;
        ncm_seq +%= 1;
        break :blk len;
    } else rndis.wrapFrame(frame, slot.data[0..]) orelse return false;
    slot.len = n;
    tx_tail = (tx_tail + 1) % tx_slots;
    tx_count += 1;
    // Actual USB transfer happens in poll() (called from the timer tick).
    return true;
}

pub fn poll(cb: *const fn (frame: []const u8) void) void {
    if (!platform.use_dwc2_rndis or !present) return;

    rx_callback = cb;

    pollBusEvents();

    // Endpoint IN completions for control endpoint.
    if (rd(DIEPINT(0)) & (DXEPINT_XFERCOMPL | DXEPINT_EPDISBLD | DXEPINT_AHBERR) != 0) {
        const ints = rd(DIEPINT(0));
        if (ints & DXEPINT_XFERCOMPL != 0) {
            handleEp0InComplete();
        } else {
            wr(DIEPINT(0), ints);
        }
    }
    // Clear stray OUT endpoint status (setup detection happens via RXFIFO).
    if (rd(DOEPINT(0)) != 0) {
        const ints = rd(DOEPINT(0));
        wr(DOEPINT(0), ints);
    }
    if (rd(DOEPINT(2)) != 0) {
        const ints = rd(DOEPINT(2));
        wr(DOEPINT(2), ints);
    }
    // NCM interrupt IN notification endpoint completion / link-up retry.
    if (usb_ncm and configured) {
        if (ncm_notify_stage == .done and ncm_alt == 0) {
            if (ncm_notify_retry > 0) {
                ncm_notify_retry -= 1;
            } else {
                startNcmNotify();
            }
        }
        const notify_ints = rd(DIEPINT(1));
        if (notify_ints != 0) {
            wr(DIEPINT(1), notify_ints);
            if (notify_ints & DXEPINT_XFERCOMPL != 0) {
                handleNcmNotifyComplete();
            }
        }
    }

    handleRxFifo();
    if (dataEndpointsActive()) {
        pollBulkTx();
    }
}
