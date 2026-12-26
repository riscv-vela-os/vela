const std = @import("std");

const assert = @import("diag.zig").assert;
const disk = @import("driver/disk.zig");
const led = @import("driver/led.zig");
const plic = @import("driver/plic.zig");
const platform = @import("platform.zig");
const uart = @import("driver/uart.zig");
const SpinLock = @import("lock/SpinLock.zig");
const memlayout = @import("memlayout.zig");
const net = @import("net/net.zig");
const Cpu = @import("process/Cpu.zig");
const Process = @import("process/Process.zig");
const riscv = @import("riscv.zig");
const syscall = @import("sys/syscall.zig");

const log = std.log.scoped(.trap);

// trampoline.S
const trampoline = @extern(*u8, .{ .name = "trampoline" });
extern fn userVec() void;
extern fn userRet() void;

// in kernelvec.S, calls kernelTrap().
extern fn kernelVec() void;

// SBI TIME extension, implemented in asm/entry_s.S.
extern fn sbiSetTimer(stime: u64) void;

const InterruptSource = enum { unknown, external_device, timer };

pub var ticks_lock: SpinLock = undefined;
pub var ticks: u32 = 0;

pub fn init() void {
    ticks_lock.init("time");
    clock_next = riscv.time.read() +% platform.tick_cycles;
    log.info("Trap initialized", .{});
}

/// Absolute `time` CSR value of the next 10 ms clock tick.  Shared between the
/// hardware timer interrupt and the scheduler's polled fallback.
var clock_next: u64 = 0;

fn stieEnable() void {
    riscv.sie.write(riscv.sie.read() | @intFromEnum(riscv.SieValue.stie));
}

fn stieDisable() void {
    riscv.sie.write(riscv.sie.read() & ~@intFromEnum(riscv.SieValue.stie));
}

fn armTimer(deadline: u64) void {
    if (platform.use_sbi_timer) {
        // Match Linux's riscv_clock_next_event: enable STIE before asking SBI
        // to program the next compare.  This avoids losing timer interrupts on
        // environments that leave STIP/STIE in an unexpected state after a
        // trap.
        stieEnable();
        sbiSetTimer(deadline);
    } else {
        riscv.stimecmp.write(deadline);
    }
}

/// Perform one 10 ms clock tick.  Must run on CPU 0 with timer interrupts
/// masked (either inside the trap handler or inside pollClock()).
fn doClockTick() void {
    ticks_lock.acquire();
    ticks +%= 1;
    Process.wakeUp(@intFromPtr(&ticks));
    ticks_lock.release();

    // Polled serial console and virtio disk on platforms without PLIC IRQs.
    if (!platform.use_plic) {
        uart.poll();
        if (platform.use_virtio_disk) disk.intr();
    }

    // Networking is always polled from the clock tick.
    net.poll();
}

/// set up to take exceptions and traps while in the kernel
pub fn initHardwareThread() void {
    riscv.stvec.write(@intFromPtr(&kernelVec));
}

/// Handle an interrupt, exception, or system call from user space.
/// called from trampoline.S
pub fn userTrap() callconv(.c) void {
    // must from user mode
    assert(riscv.sstatus.read() & @intFromEnum(riscv.SStatusValue.spp) == 0);

    // send interrupt and exceptions to kernelTrap(),
    // since we're now in the kernel.
    riscv.stvec.write(@intFromPtr(&kernelVec));

    const proc = Process.current() catch unreachable;
    const trap_frame = proc.trap_frame.?;

    // Keep the Duo heartbeat independent of the SBI timer tick. This path
    // runs on every syscall/interrupt from user space.
    led.poll();

    // save user program counter
    trap_frame.epc = riscv.sepc.read();

    var interrupt_source: InterruptSource = .unknown;

    if (riscv.scause.read() == 8) {
        // system call

        if (proc.isKilled()) Process.exit(-1);

        // spec points to the ecall instruction,
        // but we want to return to the next instruction.
        trap_frame.epc += 4;

        // an interrupt will change sepc, scause, and sstatus,
        // so enable only now that we're done with those registers.
        riscv.intrOn();

        syscall.syscall() catch {};
    } else {
        interrupt_source = detectInterruptSource();

        if (interrupt_source == .unknown) {
            log.err("usertrap(): unexpected scause {x}, pid={d}, sepc={x}, stval={x}\n", .{
                riscv.scause.read(),
                proc.pid,
                riscv.sepc.read(),
                riscv.stval.read(),
            });
            proc.setKilled();
        }
    }

    if (proc.isKilled()) Process.exit(-1);

    // Charge one 10 ms tick to the running process, then give up the CPU.
    if (interrupt_source == .timer) {
        proc.chargeCpuTick();
        Process.yield();
    }

    userTrapRet();
}

/// return to user space
pub fn userTrapRet() callconv(.c) void {
    const proc = Process.current() catch unreachable;
    assert(proc.page_table != null);

    // we're about to switch the destination of traps from
    // kernelTrap() to userTrap(), so turn off interrupts until
    // we're back in user space, where userTrap() is correct.
    riscv.intrOff();

    // send syscalls, interrupts, and exceptions to uservec in trampoline.S
    const trampoline_uservec_addr: u64 = memlayout.trampoline + (@intFromPtr(
        &userVec,
    ) - @intFromPtr(
        trampoline,
    ));
    riscv.stvec.write(trampoline_uservec_addr);

    // set up trapframe values that uservec will need when
    // the process next traps into the kernel.
    const trap_frame = proc.trap_frame.?;
    trap_frame.kernel_satp = riscv.satp.read(); // kernel page table
    trap_frame.kernel_sp =
        proc.kernel_stack_virtual_addr + memlayout.kernel_stack_pages * riscv.pg_size; // reset kernel stack to stack top
    trap_frame.kernel_trap = @intFromPtr(&userTrap);
    trap_frame.kernel_hartid = riscv.tp.read(); // hartid for Cpu.id()

    // set up the registers that trampoline.S's sret will use
    // to get to user space.

    // set S Previous Privilege mode to User.
    var sstatus = riscv.sstatus.read();
    sstatus &= ~@intFromEnum(riscv.SStatusValue.spp); // clear SPP to 0 for user mode
    sstatus |= @intFromEnum(riscv.SStatusValue.spie); // enable interrupts in user mode
    riscv.sstatus.write(sstatus);

    // set S Exception Program Counter to the saved user PC.
    riscv.sepc.write(trap_frame.epc);

    // tell trampoline.S the user page table switch to.
    const satp = riscv.makeSatp(proc.page_table.?);

    // Make freshly written user instructions visible to instruction fetch
    // before returning to user mode (required on real C906 hardware; QEMU
    // hides missing fences).
    riscv.fenceI();

    // jump to userRet in trampoline.S at the top of memory, which
    // switches to the user page table, restores user registers,
    // and switches to user mode with sret.
    const trampoline_userret = @as(
        *const fn (tp: u64, satp: u64) callconv(.c) void, // callconv is a must here!
        @ptrFromInt(
            memlayout.trampoline +
                (@intFromPtr(&userRet) - @intFromPtr(trampoline)),
        ),
    );
    trampoline_userret(memlayout.trap_frame, satp);
}

pub export fn kernelTrap() callconv(.c) void {
    const sepc = riscv.sepc.read();
    const sstatus = riscv.sstatus.read();
    const scause = riscv.scause.read();

    // must from supervisor mode
    assert(sstatus & @intFromEnum(riscv.SStatusValue.spp) != 0);

    // interrupts should be disabled now
    assert(!riscv.intrGet());

    // Also service the LED for traps taken while running kernel code or idle.
    led.poll();

    const interrupt_source = detectInterruptSource();
    if (interrupt_source == .unknown) {
        // interrupt or trap from an unknown source
        log.err(
            "scause={x}, sepc={x}, stval={x}\n",
            .{ scause, riscv.sepc.read(), riscv.stval.read() },
        );
    } else if (interrupt_source == .timer and Process.currentOrNull() != null) {
        // give up the CPU if this is a timer interrupt.
        Process.yield();
    }

    // the yield() may have caused some traps to occur,
    // so restore trap registers for use by kernelvec.S's sepc instruction.
    riscv.sepc.write(sepc);
    riscv.sstatus.write(sstatus);
}

fn clockIntr() void {
    // Linux's RISC-V timer driver masks STIE while handling the interrupt and
    // enables it again just before programming the next SBI timer event.
    if (platform.use_sbi_timer) stieDisable();

    const cpu0 = Cpu.id() == 0;
    if (cpu0) {
        const now = riscv.time.read();
        if (clock_next == 0 or @as(i64, @bitCast(now -% clock_next)) >= 0) {
            clock_next = now +% platform.tick_cycles;
            doClockTick();
        }
    }

    const deadline = if (cpu0 and clock_next != 0)
        clock_next
    else
        riscv.time.read() +% platform.tick_cycles;
    armTimer(deadline);
}

/// Polled clock fallback for the Duo scheduler idle loop.  Some vendor
/// OpenSBI/CLINT configurations only deliver the first S-mode timer event or
/// stop re-arming from inside the trap.  When the scheduler has nothing to run
/// it calls this routine; once a 10 ms deadline passes it performs the normal
/// clock work (tick wakeups, UART/USB polling) with interrupts masked and tries
/// to arm the hardware timer again. This keeps those services alive even if
/// timer interrupts stop after boot.
pub fn pollClock() void {
    if (!platform.is_duo or Cpu.id() != 0) return;

    if (clock_next != 0) {
        const now = riscv.time.read();
        if (@as(i64, @bitCast(now -% clock_next)) < 0) return;
    }

    riscv.intrDisablePush();
    defer riscv.intrDisablePop();

    const now = riscv.time.read();
    if (clock_next != 0 and @as(i64, @bitCast(now -% clock_next)) < 0) return;

    clock_next = now +% platform.tick_cycles;
    doClockTick();
    // Keep trying to revive the hardware timer as well.  If it starts firing
    // again, clock_next prevents double ticks.
    armTimer(clock_next);
}

pub fn detectInterruptSource() InterruptSource {
    const scause = riscv.scause.read();

    if (scause == 0x8000000000000009 and platform.use_plic) {
        // this is a supervisor external interrupt, via PLIC.

        // irq indicates which device interrupted.
        const irq = plic.claim();

        if (irq == memlayout.uart0_irq) {
            uart.intr();
        } else if (irq == memlayout.virtio0_irq) {
            disk.intr();
        } else if (irq > 0) {
            log.err("unexpected interrupt irq={d}\n", .{irq});
        }

        // the PLIC allows each device to raise at most one
        // interrupt at a time; tell the PLIC the device is
        // now allowed to interrupt again.
        if (irq > 0) plic.complete(irq);

        return .external_device;
    } else if (scause == 0x8000000000000005) {
        // timer interrupt.
        clockIntr();
        return .timer;
    } else {
        return .unknown;
    }
}
