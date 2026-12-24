const std = @import("std");

const memlayout = @import("../memlayout.zig");
const platform = @import("../platform.zig");
const Cpu = @import("../process/Cpu.zig");

const log = std.log.scoped(.plic);

pub fn init() void {
    if (!platform.use_plic) return;

    // set desired IRQ priorities non-zero (otherwise disabled)
    @as(
        *volatile u32,
        @ptrFromInt(memlayout.plic + memlayout.uart0_irq * 4),
    ).* = 1;
    @as(
        *volatile u32,
        @ptrFromInt(memlayout.plic + memlayout.virtio0_irq * 4),
    ).* = 1;

    log.info("PLIC initialized", .{});
}

pub fn initHardwareThread() void {
    if (!platform.use_plic) return;

    const hart = Cpu.id();

    // set enable bits for this hart's S-mode for the uart and virtio disk.
    @as(
        *volatile u32,
        @ptrFromInt(memlayout.plicSEnable(hart)),
    ).* = (1 << memlayout.uart0_irq) | (1 << memlayout.virtio0_irq);

    // set this hart's S-mode priority threshold to 0.
    @as(*volatile u32, @ptrFromInt(memlayout.plicSPriority(hart))).* = 0;
}

/// Ask the PLIC what interrupt we should serve.
pub fn claim() u32 {
    const hart = Cpu.id();
    const irq_ptr: *volatile u32 = @ptrFromInt(memlayout.plicSClaim(hart));
    return irq_ptr.*;
}

/// Tell the PLIC we've served this IRQ.
pub fn complete(irq: u32) void {
    const hart = Cpu.id();
    const irq_ptr: *volatile u32 = @ptrFromInt(memlayout.plicSClaim(hart));
    irq_ptr.* = irq;
}
