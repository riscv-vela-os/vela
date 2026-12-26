//! vela-ed entry point for Vela OS: CLI parsing, terminal lifecycle and the
//! input/render event loop.  Modal editing logic lives in editor.zig.

const std = @import("std");
const sys = @import("vela_sys.zig");
const alloc_mod = @import("vela_alloc.zig");
const editor_mod = @import("editor.zig");
const Editor = editor_mod.Editor;
const input = @import("input.zig");
const render = @import("render.zig");
const screen_mod = @import("screen.zig");
const Screen = screen_mod.Screen;
const terminal = @import("terminal.zig");
const file_mod = @import("file.zig");

pub const panic = std.debug.FullPanic(terminal.panicHandler);

const VERSION = "0.1.0";
const ESC_TIMEOUT_MS: i32 = 30;

const usage_text =
    \\Usage: vela-ed [OPTIONS] [FILE]
    \\
    \\A Vim-inspired modal terminal text editor written in Zig.
    \\
    \\Options:
    \\  -R, --readonly    open the file in read-only mode (:w! overrides)
    \\  -h, --help        show this help and exit
    \\  -v, --version     show version and exit
    \\  --                treat the next argument as a file name
    \\
    \\Inside the editor press :help for key bindings and commands.
    \\
;

fn writeFdAll(fd: i32, bytes: []const u8) void {
    _ = sys.writeAll(fd, bytes);
}

fn printErr(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch blk: {
        break :blk "vela-ed: error\n";
    };
    writeFdAll(2, msg);
}

fn syncSize(screen: *Screen) !void {
    const sz = terminal.getSize();
    if (sz.rows != screen.rows or sz.cols != screen.cols) {
        try screen.resize(sz.rows, sz.cols);
    }
}

fn present(screen: *Screen, ed: *Editor, frame: *std.ArrayList(u8)) !void {
    try syncSize(screen);
    const cursor = render.draw(screen, ed);
    try screen.serialize(frame, screen.alloc, cursor, cursor != null);
    try terminal.writeAll(frame.items);
}

fn run(argc: usize, argv: [*][*:0]u8) u8 {
    const alloc = alloc_mod.allocator();

    var path: ?[]const u8 = null;
    var readonly = false;
    var no_more_opts = false;
    var i: usize = 1;
    while (i < argc) : (i += 1) {
        const a: []const u8 = std.mem.span(argv[i]);
        if (!no_more_opts and std.mem.eql(u8, a, "--")) {
            no_more_opts = true;
            continue;
        }
        if (!no_more_opts and a.len > 1 and a[0] == '-') {
            if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
                writeFdAll(1, usage_text);
                return 0;
            }
            if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
                writeFdAll(1, "vela-ed " ++ VERSION ++ "\n");
                return 0;
            }
            if (std.mem.eql(u8, a, "--readonly") or std.mem.eql(u8, a, "-R")) {
                readonly = true;
                continue;
            }
            printErr("vela-ed: unknown option '{s}'\n\n", .{a});
            writeFdAll(2, usage_text);
            return 2;
        }
        if (path != null) {
            printErr("vela-ed: too many arguments (only one file is supported)\n\n", .{});
            writeFdAll(2, usage_text);
            return 2;
        }
        path = a;
    }

    if (!terminal.isTty()) {
        printErr("vela-ed: standard input and output must be connected to a terminal\n", .{});
        return 1;
    }

    var ed = Editor.create(alloc, path, readonly) catch |err| {
        printErr("vela-ed: cannot open '{s}': {s}\n", .{ path orelse "", file_mod.describeError(err) });
        return 1;
    };
    defer ed.deinit();
    if (path == null) {
        ed.setMessage("Vela Ed " ++ VERSION ++ " - :help for help", .{});
    }

    terminal.enter() catch |err| {
        printErr("vela-ed: cannot initialize terminal: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer terminal.leave();

    const start_size = terminal.getSize();
    var screen = Screen.init(alloc, start_size.rows, start_size.cols) catch {
        printErr("vela-ed: out of memory\n", .{});
        return 1;
    };
    defer screen.deinit();
    var decoder = input.Decoder.init(alloc);
    defer decoder.deinit();
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(alloc);

    present(&screen, &ed, &frame) catch {};

    var buf: [512]u8 = undefined;
    var fatal_error = false;
    while (!ed.quit_requested and !fatal_error) {
        if (decoder.pendingLen() == 0) {
            const n = terminal.readInput(&buf, 500) catch |err| switch (err) {
                error.EndOfStream => break,
                else => break,
            };
            if (n == 0) {
                // Timeout: refresh only if the window size changed.
                const sz = terminal.getSize();
                if (sz.rows != screen.rows or sz.cols != screen.cols) {
                    present(&screen, &ed, &frame) catch break;
                }
                continue;
            }
            decoder.feed(buf[0..n]) catch {
                fatal_error = true;
                break;
            };
        }

        while (!ed.quit_requested and !fatal_error) {
            while (decoder.next(false)) |key| {
                ed.handleKey(key) catch {
                    fatal_error = true;
                    break;
                };
                if (ed.quit_requested) break;
            }
            if (ed.quit_requested or fatal_error) break;
            if (decoder.pendingLen() == 0) break;
            const n2 = terminal.readInput(&buf, ESC_TIMEOUT_MS) catch 0;
            if (n2 == 0) {
                if (decoder.next(true)) |key| {
                    ed.handleKey(key) catch {
                        fatal_error = true;
                        break;
                    };
                }
                continue;
            }
            decoder.feed(buf[0..n2]) catch {
                fatal_error = true;
                break;
            };
        }
        if (ed.quit_requested or fatal_error) break;

        present(&screen, &ed, &frame) catch break;
    }
    return if (fatal_error) 1 else 0;
}

pub export fn main(argc: usize, argv: [*][*:0]u8) callconv(.c) noreturn {
    const code = run(argc, argv);
    sys.exit(code);
}
