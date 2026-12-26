//! Vela OS file backend for vela-ed.
//!
//! Loading reads the regular file into memory in bounded chunks.  Saving uses
//! the atomic write-then-rename pattern with a sibling temporary file, now
//! backed by Vela's rename(2) syscall (regular files only).

const std = @import("std");
const sys = @import("vela_sys.zig");

pub const MAX_FILE_SIZE: usize = 64 * 1024 * 1024;

pub const SaveOptions = struct {
    force: bool = false,
};

pub const Error = error{
    OutOfMemory,
    FileNotFound,
    IsDir,
    NotRegular,
    NotDir,
    AccessDenied,
    ReadOnlyFileSystem,
    NoSpaceLeft,
    QuotaExceeded,
    NameTooLong,
    FileTooBig,
    Busy,
    AlreadyExists,
    TooManyOpenFiles,
    InvalidArgument,
    IoError,
};

pub fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.FileNotFound => "no such file or directory",
        error.IsDir => "is a directory",
        error.NotRegular => "not a regular file",
        error.NotDir => "not a directory",
        error.AccessDenied => "permission denied",
        error.ReadOnlyFileSystem => "read-only file system",
        error.NoSpaceLeft => "no space left on device",
        error.QuotaExceeded => "disk quota exceeded",
        error.NameTooLong => "file name too long",
        error.FileTooBig => "file too large",
        error.Busy => "text file busy",
        error.AlreadyExists => "file already exists",
        error.TooManyOpenFiles => "too many open files",
        error.InvalidArgument => "invalid argument",
        else => "I/O error",
    };
}

pub const LoadedFile = struct {
    data: []u8,
    mode: u32,
};

var read_chunk: [4096]u8 = undefined;
var temp_counter: u64 = 1;

fn copyPath(path: []const u8, out: *[128]u8) Error![*:0]const u8 {
    if (path.len == 0) return error.FileNotFound;
    if (path.len >= out.len) return error.NameTooLong;
    @memcpy(out[0..path.len], path);
    out[path.len] = 0;
    return @ptrCast(out);
}

fn copyPathSave(path: []const u8, out: *[128]u8) Error![*:0]const u8 {
    if (path.len == 0) return error.InvalidArgument;
    if (path.len >= out.len) return error.NameTooLong;
    @memcpy(out[0..path.len], path);
    out[path.len] = 0;
    return @ptrCast(out);
}

fn pathIsDir(path: []const u8) Error!?bool {
    var pbuf: [128]u8 = undefined;
    const pz = try copyPathSave(path, &pbuf);
    const fd = sys.openZ(pz, sys.O_RDONLY);
    if (fd < 0) return null;
    defer sys.close(fd);
    var st: sys.Stat = undefined;
    if (!sys.fstat(fd, &st)) return error.IoError;
    return st.typ == sys.T_DIR;
}

pub fn fileMode(alloc: std.mem.Allocator, path: []const u8) Error!?u32 {
    _ = alloc;
    if (path.len == 0) return null;
    var pbuf: [128]u8 = undefined;
    const pz = copyPathSave(path, &pbuf) catch return null;
    const fd = sys.openZ(pz, sys.O_RDONLY);
    if (fd < 0) return null;
    defer sys.close(fd);
    var st: sys.Stat = undefined;
    if (!sys.fstat(fd, &st)) return error.IoError;
    if (st.typ == sys.T_DIR) return 0o755;
    return 0o644;
}

pub fn loadFile(alloc: std.mem.Allocator, path: []const u8) Error!LoadedFile {
    if (path.len == 0) return error.FileNotFound;
    var pbuf: [128]u8 = undefined;
    const pz = try copyPath(path, &pbuf);
    const fd = sys.openZ(pz, sys.O_RDONLY);
    if (fd < 0) return error.FileNotFound;
    defer sys.close(fd);

    var st: sys.Stat = undefined;
    if (!sys.fstat(fd, &st)) return error.IoError;
    if (st.typ == sys.T_DIR) return error.IsDir;
    if (st.typ != sys.T_FILE) return error.NotRegular;
    if (st.size > MAX_FILE_SIZE) return error.FileTooBig;

    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    try list.ensureTotalCapacity(alloc, @intCast(st.size));
    while (true) {
        const r = sys.read(fd, &read_chunk);
        if (r < 0) return error.IoError;
        if (r == 0) break;
        const got: usize = @intCast(r);
        if (list.items.len + got > MAX_FILE_SIZE) return error.FileTooBig;
        try list.appendSlice(alloc, read_chunk[0..got]);
    }
    const data = try list.toOwnedSlice(alloc);
    return .{ .data = data, .mode = 0o644 };
}

fn makeTempPath(path: []const u8, out: *[128]u8, nonce: u64) Error!void {
    const slash = std.mem.findScalarLast(u8, path, '/');
    const dir_len: usize = if (slash) |i| i + 1 else 0;
    const prefix = path[0..dir_len];
    var num_buf: [32]u8 = undefined;
    const suffix = std.fmt.bufPrint(&num_buf, ".ve{d}.{d}", .{ sys.getpid(), nonce }) catch return error.NameTooLong;
    if (prefix.len + suffix.len >= out.len) return error.NameTooLong;
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len .. prefix.len + suffix.len], suffix);
    out[prefix.len + suffix.len] = 0;
}

pub fn saveAtomic(alloc: std.mem.Allocator, path: []const u8, data: []const u8, opts: SaveOptions) Error!void {
    _ = opts;
    _ = alloc;
    if (path.len == 0) return error.InvalidArgument;
    if (path[path.len - 1] == '/') return error.IsDir;
    if (data.len > MAX_FILE_SIZE) return error.FileTooBig;

    var pbuf: [128]u8 = undefined;
    const pz = try copyPathSave(path, &pbuf);
    if (try pathIsDir(path)) |is_dir| {
        if (is_dir) return error.IsDir;
    }

    // Write to a fresh sibling temp file, then atomically rename it over the
    // target.  Vela rename() replaces regular files in one journaled batch.
    var tbuf: [128]u8 = undefined;
    var fd: i32 = -1;
    for (0..8) |_| {
        temp_counter +%= 1;
        try makeTempPath(path, &tbuf, temp_counter);
        const tz: [*:0]const u8 = @ptrCast(&tbuf);
        fd = sys.openZ(tz, sys.O_WRONLY | sys.O_CREATE | sys.O_TRUNC);
        if (fd >= 0) break;
    }
    if (fd < 0) return error.IoError;
    var off: usize = 0;
    var ok = true;
    while (off < data.len) {
        const r = sys.write(fd, data[off..]);
        if (r <= 0) {
            ok = false;
            break;
        }
        off += @intCast(r);
    }
    sys.close(fd);
    const tz: [*:0]const u8 = @ptrCast(&tbuf);
    if (!ok) {
        _ = sys.unlinkZ(tz);
        return error.IoError;
    }
    if (!sys.renameZ(tz, pz)) {
        _ = sys.unlinkZ(tz);
        return error.IoError;
    }
}

pub fn uniqueTempPath(alloc: std.mem.Allocator, stem: []const u8) ![]u8 {
    temp_counter +%= 1;
    return std.fmt.allocPrint(alloc, "/vela-ed-{s}-{d}-{d}.tmp", .{ stem, sys.getpid(), temp_counter });
}
