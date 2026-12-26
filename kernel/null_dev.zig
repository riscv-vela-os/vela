//! /dev/null character device (major 2).

const fs = @import("fs/fs.zig");

pub fn read(is_user_dst: bool, dst_addr: u64, len: u32) ?u32 {
    _ = is_user_dst;
    _ = dst_addr;
    _ = len;
    return 0; // EOF
}

pub fn write(is_user_src: bool, src_addr: u64, len: u32) ?u32 {
    _ = is_user_src;
    _ = src_addr;
    return len; // discard
}

pub fn init() void {
    fs.File.device_switches[@intFromEnum(fs.File.DeviceSwitchID.null_dev)] = .{ .read = read, .write = write };
}
