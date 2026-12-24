const std = @import("std");

const build_options = @import("build_options");

const diag = @import("diag.zig");
const main = @import("main.zig");
const memlayout = @import("memlayout.zig");
const param = @import("param.zig");
const platform = @import("platform.zig");
const riscv = @import("riscv.zig");

const chosen_log_level = std.meta.stringToEnum(std.log.Level, build_options.log_level) orelse
    @compileError(std.fmt.comptimePrint("unsupported log level '{s}'", .{build_options.log_level}));

pub const std_options = std.Options{
    .log_level = chosen_log_level,
    .logFn = diag.logFn,
};
pub const panic = std.debug.FullPanic(diag.panicFn);

/// Per-hart boot stack.  The bootstrap path (net init, first process creation,
/// file system setup) needs noticeably more than one page; under-sizing this
/// silently corrupts the BSS below stack0.
pub const boot_stack_size = 16384;
export var stack0: [boot_stack_size * param.n_cpu]u8 align(16) = @splat(0);

/// Set the next supervisor timer interrupt through the SBI TIME extension
/// (EID 0x54494D45, FID 0).  Implemented in asm/entry_s.S because the SBI
/// calling convention uses a0/a1/a6/a7.
extern fn sbiSetTimer(stime: u64) void;
/// SBI system reset (EID 0x53525354) - used by panic/shutdown on S-mode boots.
extern fn sbiShutdown() noreturn;

pub fn shutdown() noreturn {
    if (platform.boot_s_mode) sbiShutdown();
    // QEMU M-mode without SBI: park forever.  The QEMU test harness kills the
    // VM with the monitor escape / timeout.
    while (true) {
        riscv.intrDisablePush();
        asm volatile ("wfi");
    }
}

// ---------------------------------------------------------------------------
// M-mode entry (QEMU `virt` without OpenSBI)
// ---------------------------------------------------------------------------

fn startM() noreturn {
    // set M Previous Privilege mode to Supervisor. for mret.
    var mstatus = riscv.mstatus.read();
    mstatus &= ~(@intFromEnum(riscv.MStatusValue.mpp_machine_or_mask));
    mstatus |= @intFromEnum(riscv.MStatusValue.mpp_supervisor);
    riscv.mstatus.write(mstatus);

    // set M Exception Program Counter to main, for mret.
    riscv.mepc.write(@intFromPtr(&main.main));

    // disable paging for now.
    riscv.satp.write(0);

    // delegate all interrupts and exceptions to supervisor mode.
    riscv.medeleg.write(@as(u64, 0xffff));
    riscv.mideleg.write(@as(u64, 0xffff));
    riscv.sie.write(
        riscv.sie.read() | @intFromEnum(
            riscv.SieValue.seie,
        ) | @intFromEnum(
            riscv.SieValue.stie,
        ) | @intFromEnum(
            riscv.SieValue.ssie,
        ),
    );

    // configure Physical Memory Protection to give supervisor mode
    // access to all of physical memory.
    riscv.pmpaddr0.write(@as(u64, 0x3fffffffffffff));
    riscv.pmpcfg0.write(@as(u64, 0xf));

    // ask for clock interrupts.
    timerInitM();

    // keep each CPU's hartid in its tp register, for cpuid().
    const cpu_id = riscv.mhartid.read();
    riscv.tp.write(cpu_id);

    asm volatile ("mret");

    // should never reach here.
    unreachable;
}

fn timerInitM() void {
    // enable supervisor-mode timer interrupts.
    riscv.mie.write(riscv.mie.read() | @intFromEnum(riscv.SieValue.stie));

    // enable the sstc extension (i.e. simecmp).
    riscv.menvcfg.write(riscv.menvcfg.read() | @as(u64, 1 << 63));

    // allow supervisor to use stimecmp and time.
    riscv.mcounteren.write(riscv.mcounteren.read() | @as(u64, 2));

    // ask for the very first timer interrupt.
    riscv.stimecmp.write(riscv.time.read() + platform.tick_cycles);
}

// ---------------------------------------------------------------------------
// S-mode entry (OpenSBI / U-Boot, used on the Duo 256 and qemu-sbi)
// ---------------------------------------------------------------------------

/// `_entry` in asm/entry_s.S passes the hart id in a0 and the FDT pointer in
/// a1 (standard RISC-V Linux boot protocol).  We do not parse the FDT: the
/// board description is compiled in, which keeps the S-mode boot path tiny and
/// deterministic.
export fn startS(hartid: u64, dtb: u64) callconv(.c) noreturn {
    _ = hartid;
    _ = dtb;

    // S-mode builds are single-hart (the Duo's Linux-capable C906 and QEMU
    // runs with -smp 1).  Always identify as CPU 0 so boot does not depend on
    // which hart number the firmware happened to pass in a0; timer/SBI calls
    // are made by the hart that is actually executing this code.
    riscv.tp.write(0);
    riscv.satp.write(0);

    // Only supervisor timer interrupts are needed before the scheduler starts.
    riscv.sie.write(@intFromEnum(riscv.SieValue.stie));

    // First timer interrupt.
    sbiSetTimer(riscv.time.read() + platform.tick_cycles);

    main.main();
    unreachable;
}

// ---------------------------------------------------------------------------
// Legacy entry symbol used by entry.S (M-mode).
// ---------------------------------------------------------------------------

export fn start() callconv(.c) noreturn {
    if (platform.boot_s_mode) {
        // entry.S is not used on S-mode builds; guard against mis-linking.
        while (true) {}
    }
    startM();
}
