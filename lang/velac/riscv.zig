//! RV64IM instruction encoders and opcode constants.
const std = @import("std");
const util = @import("util.zig");

pub const zero: u8 = 0;
pub const ra: u8 = 1;
pub const sp: u8 = 2;
pub const t0: u8 = 5;
pub const t1: u8 = 6;
pub const t2: u8 = 7;
pub const s0: u8 = 8;
pub const s1: u8 = 9;
pub const a0: u8 = 10;
pub const a7: u8 = 17;
pub const s2: u8 = 18;
pub const s11: u8 = 27;
pub const t3: u8 = 28;
pub const t4: u8 = 29;
pub const t5: u8 = 30;
pub const t6: u8 = 31;

pub const op_lui: u32 = 0x37;
pub const op_auipc: u32 = 0x17;
pub const op_jal: u32 = 0x6f;
pub const op_jalr: u32 = 0x67;
pub const op_branch: u32 = 0x63;
pub const op_load: u32 = 0x03;
pub const op_store: u32 = 0x23;
pub const op_opimm: u32 = 0x13;
pub const op_op: u32 = 0x33;
pub const op_opimm32: u32 = 0x1b;
pub const op_op32: u32 = 0x3b;
pub const op_system: u32 = 0x73;

pub const funct3_beq: u32 = 0;
pub const funct3_bne: u32 = 1;
pub const funct3_blt: u32 = 4;
pub const funct3_bge: u32 = 5;
pub const funct3_bltu: u32 = 6;
pub const funct3_bgeu: u32 = 7;

pub const funct3_lb: u32 = 0;
pub const funct3_lh: u32 = 1;
pub const funct3_lw: u32 = 2;
pub const funct3_ld: u32 = 3;
pub const funct3_lbu: u32 = 4;
pub const funct3_lhu: u32 = 5;
pub const funct3_lwu: u32 = 6;

pub const funct3_sb: u32 = 0;
pub const funct3_sh: u32 = 1;
pub const funct3_sw: u32 = 2;
pub const funct3_sd: u32 = 3;

pub const ecall_insn: u32 = 0x0000_0073;

pub fn encR(funct7: u32, rs2: u8, rs1: u8, funct3: u32, rd: u8, opcode: u32) u32 {
    return ((funct7 & 0x7f) << 25) | (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) | ((funct3 & 7) << 12) | (@as(u32, rd) << 7) | (opcode & 0x7f);
}
pub fn encI(imm: i32, rs1: u8, funct3: u32, rd: u8, opcode: u32) u32 {
    const u: u32 = @bitCast(imm);
    return ((u & 0xfff) << 20) | (@as(u32, rs1) << 15) | ((funct3 & 7) << 12) | (@as(u32, rd) << 7) | (opcode & 0x7f);
}
pub fn encS(imm: i32, rs2: u8, rs1: u8, funct3: u32, opcode: u32) u32 {
    const u: u32 = @bitCast(imm);
    const hi = (u >> 5) & 0x7f;
    const lo = u & 0x1f;
    return (hi << 25) | (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) | ((funct3 & 7) << 12) | (lo << 7) | (opcode & 0x7f);
}
pub fn encB(imm: i32, rs2: u8, rs1: u8, funct3: u32, opcode: u32) u32 {
    const u: u32 = @bitCast(imm);
    const b12 = (u >> 12) & 1;
    const b10_5 = (u >> 5) & 0x3f;
    const b4_1 = (u >> 1) & 0xf;
    const b11 = (u >> 11) & 1;
    return (b12 << 31) | (b10_5 << 25) | (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) | ((funct3 & 7) << 12) | (b4_1 << 8) | (b11 << 7) | (opcode & 0x7f);
}
pub fn encU(imm20: u32, rd: u8, opcode: u32) u32 {
    return ((imm20 & 0xfffff) << 12) | (@as(u32, rd) << 7) | (opcode & 0x7f);
}
pub fn encJ(imm: i32, rd: u8, opcode: u32) u32 {
    const u: u32 = @bitCast(imm);
    const b20 = (u >> 20) & 1;
    const b10_1 = (u >> 1) & 0x3ff;
    const b11 = (u >> 11) & 1;
    const b19_12 = (u >> 12) & 0xff;
    return (b20 << 31) | (b10_1 << 21) | (b11 << 20) | (b19_12 << 12) | (@as(u32, rd) << 7) | (opcode & 0x7f);
}

pub const Code = struct {
    alloc: util.Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(alloc: util.Allocator) Code {
        return .{ .alloc = alloc };
    }
    pub fn pos(self: *const Code) u64 {
        return self.buf.items.len;
    }
    pub fn emit32(self: *Code, ins: u32) util.Error!u64 {
        const off: u64 = self.buf.items.len;
        var b: [4]u8 = undefined;
        b[0] = @truncate(ins);
        b[1] = @truncate(ins >> 8);
        b[2] = @truncate(ins >> 16);
        b[3] = @truncate(ins >> 24);
        self.buf.appendSlice(self.alloc, &b) catch return error.OutOfMemory;
        return off;
    }
    pub fn patch32(self: *Code, off: u64, ins: u32) void {
        const i: usize = @intCast(off);
        if (i + 4 > self.buf.items.len) return;
        self.buf.items[i] = @truncate(ins);
        self.buf.items[i + 1] = @truncate(ins >> 8);
        self.buf.items[i + 2] = @truncate(ins >> 16);
        self.buf.items[i + 3] = @truncate(ins >> 24);
    }
};
