const std = @import("std");
const builtin = std.builtin;

const console = @import("console.zig");
const diag = @import("diag.zig");
const plic = @import("driver/plic.zig");
const disk = @import("driver/disk.zig");
const led = @import("driver/led.zig");
const fs = @import("fs/fs.zig");
const net = @import("net/net.zig");
const null_dev = @import("null_dev.zig");
const kmem = @import("memory/kmem.zig");
const vm = @import("memory/vm.zig");
const Cpu = @import("process/Cpu.zig");
const Process = @import("process/Process.zig");
const scheduler = @import("process/scheduler.zig");
const riscv = @import("riscv.zig");
const trap = @import("trap.zig");
const tty = @import("tty.zig");

const log = std.log.scoped(.main);

var started = false;

pub fn main() callconv(.c) void {
    const cpu_id = Cpu.id();
    if (cpu_id == 0) {
        led.init();
        console.init();
        diag.init();
        // Install the kernel trap vector before enabling paging so faults
        // during VM/process/trap setup are reported instead of silently
        // jumping through a null stvec.
        trap.initHardwareThread();
        kmem.init();
        vm.kvm.init();
        vm.kvm.initHardwareThread();
        Process.init();
        trap.init();
        trap.initHardwareThread();
        plic.init();
        plic.initHardwareThread();
        fs.Buffer.init();
        fs.Inode.init();
        fs.File.init();
        null_dev.init();
        tty.init();
        disk.init();
        net.init();
        Process.userInit();

        log.info("Hardware thread {d} started", .{cpu_id});

        Cpu.registerOnline();
        @atomicStore(
            bool,
            &started,
            true,
            builtin.AtomicOrder.release,
        );
    } else {
        while (@atomicLoad(
            bool,
            &started,
            builtin.AtomicOrder.acquire,
        ) == false) {}
        vm.kvm.initHardwareThread();
        trap.initHardwareThread();
        plic.initHardwareThread();
        Cpu.registerOnline();
        log.info("Hardware thread {d} started", .{cpu_id});
    }

    scheduler.scheduler();
}
