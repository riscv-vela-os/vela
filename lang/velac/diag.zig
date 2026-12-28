//! Diagnostics sink.  The compiler core never writes to files directly: the
//! platform entry point supplies callbacks for diagnostic output.
const std = @import("std");
const util = @import("util.zig");

pub const Allocator = util.Allocator;

pub const Writer = struct {
    ctx: *anyopaque,
    writeFn: *const fn (ctx: *anyopaque, bytes: []const u8) void,

    pub fn write(self: Writer, bytes: []const u8) void {
        self.writeFn(self.ctx, bytes);
    }
};

pub const Diag = struct {
    alloc: Allocator,
    writer: Writer,
    source_name: []const u8 = "<input>",
    error_count: u32 = 0,
    max_errors: u32 = 32,

    pub fn print(self: *Diag, bytes: []const u8) void {
        self.writer.write(bytes);
    }

    pub fn errorAt(self: *Diag, line: u32, col: u32, msg: []const u8) void {
        self.error_count += 1;
        if (self.error_count > self.max_errors) {
            if (self.error_count == self.max_errors + 1) self.writeRaw("velac: too many errors, stopping\n");
            return;
        }
        var l1: [12]u8 = undefined;
        var l2: [12]u8 = undefined;
        self.writeRaw("velac: ");
        self.writeRaw(self.source_name);
        self.writeRaw(":");
        self.writeRaw(util.fmtU64(&l1, line));
        self.writeRaw(":");
        self.writeRaw(util.fmtU64(&l2, col));
        self.writeRaw(": error: ");
        self.writeRaw(msg);
        self.writeRaw("\n");
    }

    pub fn errorNoPos(self: *Diag, msg: []const u8) void {
        self.error_count += 1;
        self.writeRaw("velac: error: ");
        self.writeRaw(msg);
        self.writeRaw("\n");
    }

    fn writeRaw(self: *Diag, bytes: []const u8) void {
        self.writer.write(bytes);
    }

    pub fn failed(self: *const Diag) bool {
        return self.error_count > 0;
    }
};
