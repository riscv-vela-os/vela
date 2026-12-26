const std = @import("std");
const mem = std.mem;

const assert = @import("../diag.zig").assert;
const fs = @import("../fs/fs.zig");
const kmem = @import("../memory/kmem.zig");
const vm = @import("../memory/vm.zig");
const param = @import("../param.zig");
const elf = @import("../process/elf.zig");
const Process = @import("../process/Process.zig");
const riscv = @import("../riscv.zig");
const syscall = @import("syscall.zig");
const tty = @import("../tty.zig");

//
// File-system system calls.
// Mostly argument checking, since we don't trust
// user code, and calls into File.zig and fs.zig.
//

const Error = error{
    BadFileDescriptor,
    TooManyOpenFiles,
    TryToLinkDirectory,
    SameDeviceRequired,
    TryToUnlinkDots,
    LookUpFailed,
    TryToUnlinkNotEmptyDir,
    EntryAlreadyExisted,
    InodeAllocFailed,
    InvalidOpenMode,
    PermissionDenied,
    DeviceMajorOutOfRange,
    ChdirOnNonDirectory,
    ArgcOverflow,
    NotATty,
    InvalidIoctl,
    NoTtyAvailable,
    InvalidRename,
    InvalidOffset,
    InvalidSeek,
};

pub fn reserveFileDescriptor(file: *fs.File) !usize {
    const proc = try Process.current();

    for (&proc.opened_files, 0..) |*opened_file, fd| {
        if (opened_file.* == null) {
            opened_file.* = file;
            return fd;
        }
    }

    return Error.TooManyOpenFiles;
}

pub fn dup() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);

    const fd = try reserveFileDescriptor(file);
    _ = file.dup();
    return @intCast(fd);
}

pub fn read() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);

    const addr = syscall.argument.as(u64, 1);
    const len = syscall.argument.as(u32, 2);

    return @intCast(try file.read(
        addr,
        len,
    ));
}

pub fn write() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);

    const addr = syscall.argument.as(u64, 1);
    const len = syscall.argument.as(u32, 2);

    return @intCast(file.write(
        addr,
        len,
    ) catch |e| return e);
}

pub fn close() !u64 {
    var file: *fs.File = undefined;
    var fd: usize = 0;
    try syscall.argument.asOpenedFile(0, &fd, &file);

    const proc = try Process.current();
    proc.opened_files[fd] = null;
    file.close();
    return 0;
}

pub fn fileStat() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);

    const stat_addr: u64 = syscall.argument.as(u64, 1); // user address to struct stat

    try file.stat(stat_addr);
    return 0;
}

/// Create the path new as a link to the same inode as old.
pub fn link() !u64 {
    var new_path_buffer: [param.max_path]u8 = undefined;
    var old_path_buffer: [param.max_path]u8 = undefined;

    const old_path_slice =
        try syscall.argument.asCString(0, &old_path_buffer);
    const new_path_slice =
        try syscall.argument.asCString(1, &new_path_buffer);

    fs.journal.batch.begin();
    defer fs.journal.batch.end();

    // Resolve old path to inode.
    const inode = try fs.path.toInode(old_path_slice);

    inode.lock();
    if (inode.dinode.type == .directory) {
        // Hard link to directories is not allowed
        inode.unlockPut();
        return Error.TryToLinkDirectory;
    }
    inode.dinode.nlink += 1;
    inode.update();
    inode.unlock();

    defer inode.put();

    errdefer {
        // Undo.
        inode.lock();
        inode.dinode.nlink -= 1;
        inode.update();
        inode.unlock();
    }

    // Resolve new path's parent directory.
    var name: [fs.dir_size]u8 = undefined;
    const parent_inode = try fs.path.toParentInode(
        new_path_slice,
        &name,
    );
    parent_inode.lock();
    defer parent_inode.unlockPut();

    if (parent_inode.dev != inode.dev) {
        // Hard link can only be created on the same device.
        return Error.SameDeviceRequired;
    }

    // Also create a new directory entry in the parent directory with
    // the same name that points to the inum of original file.
    try parent_inode.dirLink(
        mem.sliceTo(&name, 0),
        inode.inum,
    );

    return 0;
}

/// Is the directory dp empty except for "." and ".." ?
fn isDirEmpty(dir_inode: *fs.Inode) bool {
    const step = @sizeOf(fs.DirEntry);
    var dir_entry: fs.DirEntry = undefined;
    var offset: u32 = 2 * step;
    while (offset < dir_inode.dinode.size) : (offset += step) {
        assert(
            dir_inode.read(
                false,
                @intFromPtr(&dir_entry),
                offset,
                step,
            ) catch unreachable == step,
        );
        if (dir_entry.inum != 0) return false;
    }
    return true;
}

pub fn unlink() !u64 {
    var path_buffer: [param.max_path]u8 = undefined;
    const path_slice =
        try syscall.argument.asCString(0, &path_buffer);

    var name: [fs.dir_size]u8 = undefined;

    fs.journal.batch.begin();
    defer fs.journal.batch.end();

    var inode: *fs.Inode = undefined;

    {
        // Get parent directory and its name.
        const parent_inode = try fs.path.toParentInode(
            path_slice,
            &name,
        );
        parent_inode.lock();
        defer parent_inode.unlockPut();

        const name_slice: []const u8 = mem.sliceTo(&name, 0);
        if (mem.eql(u8, name_slice, ".") or
            mem.eql(u8, name_slice, ".."))
        {
            // Cannot unlink "." or "..".
            return Error.TryToUnlinkDots;
        }

        var offset: u32 = 0;
        // Lookup inode in directory.
        inode = parent_inode.dirLookUp(name_slice, &offset) orelse {
            return Error.LookUpFailed;
        };

        inode.lock();
        errdefer inode.unlockPut();

        // File-system inconsistency.
        assert(inode.dinode.nlink >= 1);

        if (inode.dinode.type == .directory and !isDirEmpty(inode)) {
            // Directories must be empty before they can be unlinked.
            return Error.TryToUnlinkNotEmptyDir;
        }

        // Clear direcotry entry.
        var dir_entry: fs.DirEntry = undefined;
        const dir_entry_size = @sizeOf(fs.DirEntry);
        @memset(@as([*]u8, @ptrCast(&dir_entry))[0..dir_entry_size], 0);
        assert(
            parent_inode.write(
                false,
                @intFromPtr(&dir_entry),
                offset,
                dir_entry_size,
            ) catch unreachable == dir_entry_size,
        );
        if (inode.dinode.type == .directory) {
            // Update parent directory link count (if directory).
            parent_inode.dinode.nlink -= 1;
            parent_inode.update();
        }
    }

    // Decrement link count of inode being unlinked.
    inode.dinode.nlink -= 1;
    inode.update();
    inode.unlockPut();

    return 0;
}

/// Creates a new file or directory at a given path.
///
/// Return a locked inode.
fn create(path: []const u8, _type: fs.InodeType, major: u16, minor: u16) !*fs.Inode {
    var name: [fs.dir_size]u8 = undefined;

    const parent_inode = try fs.path.toParentInode(
        path,
        &name,
    );
    const name_slice = mem.sliceTo(&name, 0);

    parent_inode.lock();
    if (parent_inode.dirLookUp(name_slice, null)) |inode| {
        // Entry already existed.
        parent_inode.unlockPut();
        inode.lock();
        if (_type == .file and (inode.dinode.type == .file or
            inode.dinode.type == .device))
        {
            // Return existing file.
            return inode;
        } else {
            inode.unlockPut();
            return Error.EntryAlreadyExisted;
        }
    }
    defer parent_inode.unlockPut();

    var inode = fs.Inode.alloc(
        parent_inode.dev,
        _type,
    ) orelse return Error.InodeAllocFailed;

    inode.lock();
    // Initialize allocated inode.
    inode.dinode.major = major;
    inode.dinode.minor = minor;
    inode.dinode.nlink = 1;
    inode.update();

    errdefer {
        // De-allocate inode.
        inode.dinode.nlink = 0;
        inode.update();
        inode.unlockPut();
    }

    if (_type == .directory) { // Create . and .. entries.
        // No inode.dinode.nlink += 1: avoid cyclic ref count.
        try inode.dirLink(".", inode.inum);
        try inode.dirLink("..", parent_inode.inum);
    }

    // Create directory entry in parent directory.
    try parent_inode.dirLink(name_slice, inode.inum);

    if (_type == .directory) {
        // Update parent directory link count (if directory),
        // now that success is guaranteed.
        parent_inode.dinode.nlink += 1; // for ".."
        parent_inode.update();
    }

    return inode;
}

pub fn open() !u64 {
    var path_buffer: [param.max_path]u8 = undefined;
    const path_slice =
        try syscall.argument.asCString(0, &path_buffer);
    const omode: u64 = syscall.argument.as(u64, 1);

    fs.journal.batch.begin();
    defer fs.journal.batch.end();

    var inode: *fs.Inode = undefined;
    if (omode & @intFromEnum(fs.OpenMode.create) != 0) {
        inode = try create(path_slice, .file, 0, 0);
    } else {
        inode = try fs.path.toInode(path_slice);
        inode.lock();
        if (inode.dinode.type == .directory and
            omode != @intFromEnum(fs.OpenMode.read_only))
        {
            // Users are not allowed to open a read-only directory for writing.
            inode.unlockPut();
            return Error.PermissionDenied;
        }
    }
    errdefer inode.put();
    defer inode.unlock();

    if (inode.dinode.type == .device and
        inode.dinode.major >= param.n_dev)
    {
        // Major device number invalid.
        return Error.DeviceMajorOutOfRange;
    }

    // Allocate file structure and file descriptor.
    const file = try fs.File.alloc();
    errdefer file.close();
    const fd = try reserveFileDescriptor(file);

    // Initialize file structure.
    if (inode.dinode.type == .device) {
        file.type = .device;
        file.major = inode.dinode.major;
    } else {
        file.type = .inode;
        file.offset = 0;
    }
    file.inode = inode;
    file.readable = !(omode & @intFromEnum(fs.OpenMode.write_only) != 0);
    file.writable = (omode & @intFromEnum(fs.OpenMode.write_only) != 0) or
        (omode & @intFromEnum(fs.OpenMode.read_write) != 0);

    // Handle truncation.
    if (omode & @intFromEnum(fs.OpenMode.truncate) != 0 and
        inode.dinode.type == .file) inode.truncate();

    return fd;
}

pub fn mkdir() !u64 {
    var path_buffer: [param.max_path]u8 = undefined;
    const path_slice =
        try syscall.argument.asCString(0, &path_buffer);

    fs.journal.batch.begin();
    defer fs.journal.batch.end();

    const inode = try create(path_slice, .directory, 0, 0);
    inode.unlockPut();
    return 0;
}

pub fn mknod() !u64 {
    var path_buffer: [param.max_path]u8 = undefined;
    const path_slice =
        try syscall.argument.asCString(0, &path_buffer);

    const major: u16 = syscall.argument.as(u16, 1);
    const minor: u16 = syscall.argument.as(u16, 2);

    fs.journal.batch.begin();
    defer fs.journal.batch.end();

    const inode = try create(
        path_slice,
        .device,
        major,
        minor,
    );
    inode.unlockPut();
    return 0;
}

pub fn chdir() !u64 {
    var path_buffer: [param.max_path]u8 = undefined;
    const path_slice =
        try syscall.argument.asCString(0, &path_buffer);

    const proc = try Process.current();
    assert(proc.cwd != null);

    var inode: *fs.Inode = undefined;

    {
        fs.journal.batch.begin();
        defer fs.journal.batch.end();

        inode = try fs.path.toInode(path_slice);

        inode.lock();
        errdefer inode.put();
        defer inode.unlock();

        if (inode.dinode.type != .directory) {
            return Error.ChdirOnNonDirectory;
        }
        proc.cwd.?.put();
    }

    proc.cwd = inode;
    return 0;
}

pub fn exec() !u64 {
    var path_buffer: [param.max_path]u8 = undefined;
    const path_slice = try syscall.argument.asCString(0, &path_buffer);

    const uargv: u64 = syscall.argument.as(u64, 1);

    var argv: [param.max_arg]kmem.Page = undefined;
    var argc: usize = 0;

    defer {
        var j = argc;
        while (j > 0) {
            j -= 1;
            kmem.free(argv[j]);
        }
    }

    while (true) {
        if (argc >= argv.len) {
            return Error.ArgcOverflow;
        }

        const uarg =
            try syscall.helpers.copyU64FromCurrentProcess(uargv + @sizeOf(u64) * argc);
        if (uarg == 0) break;

        const page = try kmem.alloc();
        errdefer kmem.free(page);

        _ = try syscall.helpers.copyCStringFromCurrentProcess(uarg, page);

        argv[argc] = page;
        argc += 1;
    }

    return try elf.exec(path_slice, argv[0..argc]);
}

pub fn pipe() !u64 {
    const fd_array: u64 = syscall.argument.as(u64, 0);

    const proc = try Process.current();
    assert(proc.page_table != null);

    var read_file: *fs.File = undefined;
    var write_file: *fs.File = undefined;
    try fs.Pipe.alloc(&read_file, &write_file);
    errdefer read_file.close();
    errdefer write_file.close();

    const fd0: u32 = @intCast(try reserveFileDescriptor(read_file));
    errdefer proc.opened_files[fd0] = null;
    const fd1: u32 = @intCast(try reserveFileDescriptor(write_file));
    errdefer proc.opened_files[fd1] = null;

    try vm.uvm.copyFromKernel(
        proc.page_table.?,
        fd_array,
        @as([*]const u8, @ptrCast(&fd0)),
        @sizeOf(@TypeOf(fd0)),
    );
    try vm.uvm.copyFromKernel(
        proc.page_table.?,
        fd_array + @sizeOf(@TypeOf(fd0)),
        @as([*]const u8, @ptrCast(&fd1)),
        @sizeOf(@TypeOf(fd1)),
    );

    return 0;
}

fn makeTtyFile(t: *tty.Tty, master: bool) !*fs.File {
    const file = try fs.File.alloc();
    errdefer file.close();
    file.* = .{
        .type = .tty,
        .ref = 1,
        .readable = true,
        .writable = true,
        .pipe = null,
        .inode = null,
        .socket = null,
        .tty = t,
        .tty_master = master,
        .offset = 0,
        .major = 0,
    };
    return file;
}

/// pty(int fds[2]) -> fds[0] = master (for sshd), fds[1] = slave (for the shell/tool).
pub fn pty() !u64 {
    const fds_addr = syscall.argument.as(u64, 0);
    const proc = try Process.current();
    const t = tty.create() catch return Error.NoTtyAvailable;

    const master_file = makeTtyFile(t, true) catch |e| {
        tty.closeEndpoint(t, true);
        tty.closeEndpoint(t, false);
        return e;
    };
    const slave_file = makeTtyFile(t, false) catch |e| {
        master_file.close();
        tty.closeEndpoint(t, false);
        return e;
    };
    errdefer slave_file.close();
    errdefer master_file.close();

    const fd0 = try reserveFileDescriptor(master_file);
    errdefer proc.opened_files[fd0] = null;
    const fd1 = try reserveFileDescriptor(slave_file);
    errdefer proc.opened_files[fd1] = null;

    var user_fds = [2]i32{ @intCast(fd0), @intCast(fd1) };
    try vm.uvm.copyFromKernel(proc.page_table.?, fds_addr, @ptrCast(&user_fds), @sizeOf(@TypeOf(user_fds)));
    return 0;
}

/// Minimal Linux-compatible ioctl subset for PTY endpoints (plus FIONBIO).
pub fn ioctl() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);
    const request: u32 = syscall.argument.as(u32, 1);
    const arg: u64 = syscall.argument.as(u64, 2);
    // FIONBIO: used by sshd to drain buffered channel input without ever
    // blocking the SSH protocol loop on a full PTY input ring.
    if (request == 0x5421) {
        const proc = try Process.current();
        var v: i32 = 0;
        try vm.kvm.copyFromUser(proc.page_table.?, @ptrCast(&v), arg, @sizeOf(@TypeOf(v)));
        file.nonblocking = v != 0;
        return 0;
    }
    if (file.type != .tty) return Error.NotATty;
    const handled = tty.ioctl(file.tty.?, file.tty_master, request, arg) catch return Error.InvalidIoctl;
    if (!handled) return Error.InvalidIoctl;
    return 0;
}

fn writeDirEntry(parent: *fs.Inode, offset: u32, name: []const u8, inum: u16) !void {
    var de = fs.DirEntry{ .inum = inum, .name = @splat(0) };
    const n = @min(name.len, de.name.len);
    @memcpy(de.name[0..n], name[0..n]);
    const wrote = try parent.write(
        false,
        @intFromPtr(&de),
        offset,
        @sizeOf(fs.DirEntry),
    );
    if (wrote != @sizeOf(fs.DirEntry)) return Error.LookUpFailed;
}

/// Rename a regular file.  Directory rename is intentionally rejected; this
/// is sufficient for atomic-save workflows and SFTP file renames without the
/// cross-directory ".." and link-count hazards of moving directory trees.
fn renameInParents(
    old_parent: *fs.Inode,
    old_name: []const u8,
    new_parent: *fs.Inode,
    new_name: []const u8,
) !void {
    const same_parent = old_parent == new_parent;
    var first: *fs.Inode = old_parent;
    var second: ?*fs.Inode = null;
    if (same_parent) {
        old_parent.lock();
    } else if (@intFromPtr(old_parent) < @intFromPtr(new_parent)) {
        old_parent.lock();
        new_parent.lock();
        first = old_parent;
        second = new_parent;
    } else {
        new_parent.lock();
        old_parent.lock();
        first = new_parent;
        second = old_parent;
    }
    defer {
        if (second) |s| s.unlock();
        first.unlock();
        old_parent.put();
        new_parent.put();
    }

    if (old_name.len == 0 or new_name.len == 0) return Error.InvalidRename;
    if (mem.eql(u8, old_name, ".") or mem.eql(u8, old_name, "..") or
        mem.eql(u8, new_name, ".") or mem.eql(u8, new_name, ".."))
    {
        return Error.InvalidRename;
    }

    var old_offset: u32 = 0;
    const old_inode = old_parent.dirLookUp(old_name, &old_offset) orelse return Error.LookUpFailed;
    defer old_inode.put();

    old_inode.lock();
    const old_is_dir = old_inode.dinode.type == .directory;
    old_inode.unlock();
    if (old_is_dir) return Error.InvalidRename;

    var dest_offset: u32 = 0;
    var dest_inode: ?*fs.Inode = null;
    if (new_parent.dirLookUp(new_name, &dest_offset)) |di| {
        if (di == old_inode) {
            di.put();
            return; // same path/hard link: POSIX no-op
        }
        di.lock();
        const dest_is_dir = di.dinode.type == .directory;
        di.unlock();
        if (dest_is_dir) {
            di.put();
            return Error.InvalidRename;
        }
        dest_inode = di;
    }
    defer if (dest_inode) |di| di.put();

    if (dest_inode != null) {
        // Overwrite the existing directory entry in place: no directory growth
        // and a single journaled write.
        try writeDirEntry(new_parent, dest_offset, new_name, @intCast(old_inode.inum));
    } else {
        try new_parent.dirLink(new_name, old_inode.inum);
    }

    // Remove the old directory entry (in-place, no allocation).
    try writeDirEntry(old_parent, old_offset, "", 0);

    if (dest_inode) |di| {
        di.lock();
        defer di.unlock();
        if (di.dinode.nlink == 0) return Error.InvalidRename;
        di.dinode.nlink -= 1;
        di.update();
    }
}

pub fn rename() !u64 {
    var old_buf: [param.max_path]u8 = undefined;
    var new_buf: [param.max_path]u8 = undefined;
    const old_slice = try syscall.argument.asCString(0, &old_buf);
    const new_slice = try syscall.argument.asCString(1, &new_buf);

    fs.journal.batch.begin();
    defer fs.journal.batch.end();

    var old_name: [fs.dir_size]u8 = undefined;
    var new_name: [fs.dir_size]u8 = undefined;
    const old_parent = try fs.path.toParentInode(old_slice, &old_name);
    var old_owned = true;
    errdefer if (old_owned) old_parent.put();
    const new_parent = try fs.path.toParentInode(new_slice, &new_name);
    old_owned = false;

    try renameInParents(
        old_parent,
        mem.sliceTo(&old_name, 0),
        new_parent,
        mem.sliceTo(&new_name, 0),
    );
    return 0;
}

/// lseek(fd, offset, whence): minimal seek for regular files (SFTP READ/WRITE
/// need explicit offsets).  whence: 0=SET, 1=CUR, 2=END; offset is signed for
/// CUR/END.
pub fn lseek() !u64 {
    var file: *fs.File = undefined;
    try syscall.argument.asOpenedFile(0, null, &file);
    if (file.type != .inode) return Error.InvalidSeek;
    const off_raw: i64 = syscall.argument.as(i64, 1);
    const whence: u32 = syscall.argument.as(u32, 2);
    const inode = file.inode orelse return Error.InvalidSeek;
    inode.lock();
    defer inode.unlock();
    const size: i64 = @intCast(inode.dinode.size);
    const new_off: i64 = switch (whence) {
        0 => off_raw,
        1 => @as(i64, file.offset) + off_raw,
        2 => size + off_raw,
        else => return Error.InvalidSeek,
    };
    if (new_off < 0 or new_off > @as(i64, std.math.maxInt(u32))) {
        return Error.InvalidOffset;
    }
    file.offset = @intCast(new_off);
    return @intCast(file.offset);
}
