const param = @import("../param.zig");
const platform = @import("../platform.zig");
const riscv = @import("../riscv.zig");
const Context = @import("context.zig").Context;
const Cpu = @import("Cpu.zig");
const Process = @import("Process.zig");
const trap = @import("../trap.zig");
const led = @import("../driver/led.zig");

extern fn swtch(a: *Context, b: *Context) void;

/// Per-CPU process scheduler.
/// Each CPU calls scheduler() after setting itself up.
/// Scheduler never returns.  It loops, doing:
///  - choose a process to run.
///  - swtch to start running that process.
///  - eventually that process transfers control
///    via swtch back to the scheduler.
pub fn scheduler() void {
    const cpu = Cpu.current();

    cpu.proc = null;
    while (true) {
        // The most recent process to run may have had interrupts
        // turned off; enable them to avoid a deadlock if all
        // processes are waiting.
        riscv.intrOn();
        if (platform.is_duo) {
            led.poll();
            // Polled clock fallback: service 10 ms kernel ticks from the
            // scheduler as well, so wakeups and networking/USB keep working
            // even if SBI timer interrupts stop re-arming after the first event.
            trap.pollClock();
        }

        var found = false;
        for (&Process.procs) |*proc| {
            proc.lock.acquire();
            defer proc.lock.release();

            if (proc.state == .runnable) {
                // Switch to chosen process.  It is the process's job
                // to release its lock and then reacquire it
                // before jumping back to us.
                proc.state = .running;
                cpu.proc = proc;
                swtch(&cpu.context, &proc.context);

                // Process is done running for now.
                // It should have changed its p->state before coming back.
                cpu.proc = null;
                found = true;
            }
        }

        if (!found) {
            riscv.intrOn();
            if (platform.is_duo) {
                // Do not sleep in wfi forever: loop back and poll the clock.
                continue;
            }
            // nothing to run; stop running on this core until an interrupt.
            asm volatile ("wfi");
        }
    }
}

/// Switch to scheduler.  Must hold only p->lock
/// and have changed proc->state. Saves and restores
/// intena because intena is a property of this
/// kernel thread, not this CPU. It should
/// be proc->intena and proc->noff, but that would
/// break in the few places where a lock is held but
/// there's no process.
pub fn sched() void {
    const proc = Process.current() catch @panic(
        "sched() called without a current process",
    );

    if (!proc.lock.holding())
        @panic("sched() called without holding process lock");
    if (Cpu.current().interrupt.nested_counter != 1)
        @panic("sched() called with nested_counter != 1");
    if (proc.state == .running)
        @panic("sched() called with process running");
    if (riscv.intrGet())
        @panic("sched() called with interrupts enabled");

    const interrupt_state = Cpu.current().interrupt.is_enabled;
    swtch(&proc.context, &Cpu.current().context);
    Cpu.current().interrupt.is_enabled = interrupt_state;
}
