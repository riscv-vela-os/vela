//! Native Vela OS entry point for vela-top.
//!
//! Reuses the upstream pure Zig dashboard model, canvas, layout, formatter,
//! history/braille graphs and UI renderer; data collection and terminal I/O
//! are provided by Vela's syscalls (backend.zig / terminal.zig).

const std = @import("std");
const sys = @import("vela_sys.zig");
const alloc_mod = @import("vela_alloc.zig");
const cli = @import("cli.zig");
const model = @import("model.zig");
const history = @import("history.zig");
const canvas = @import("canvas.zig");
const ui = @import("ui.zig");
const keys = @import("keys.zig");
const terminal = @import("terminal.zig");
const backend = @import("backend.zig");

pub const panic = std.debug.FullPanic(terminal.panicHandler);

fn monotonicMs() i64 {
    return @intCast(sys.uptimeTicks() * 10);
}

fn printCliError(e: cli.ParseError) void {
    var buf: [320]u8 = undefined;
    const msg = switch (e.kind) {
        .unknown_option => std.fmt.bufPrint(&buf, "vela-top: unknown option '{s}'\nTry 'vela-top --help' for usage.\n", .{e.arg}),
        .missing_value => std.fmt.bufPrint(&buf, "vela-top: option '{s}' requires a value\nTry 'vela-top --help' for usage.\n", .{e.arg}),
        .invalid_value => std.fmt.bufPrint(&buf, "vela-top: invalid value '{s}'\nTry 'vela-top --help' for usage.\n", .{e.arg}),
        .unexpected_argument => std.fmt.bufPrint(&buf, "vela-top: unexpected argument '{s}'\nTry 'vela-top --help' for usage.\n", .{e.arg}),
    } catch "vela-top: invalid arguments\n";
    _ = terminal.writeAll(2, msg);
}

fn sleepMs(ms: u64) void {
    const ticks: i32 = @intCast(@max(1, (ms + 9) / 10));
    sys.sleepTicks(ticks);
}

fn currentSize(last: *terminal.Size) terminal.Size {
    const s = terminal.resolveSize();
    if (s.rows != last.rows or s.cols != last.cols) last.* = s;
    return last.*;
}

fn runSingleFrame(allocator: std.mem.Allocator, opts: cli.Options, color: bool) u8 {
    backend.reset();
    var snap: model.Snapshot = .{};
    defer snap.deinit(allocator);
    const hist = allocator.create(history.History) catch return 1;
    defer allocator.destroy(hist);
    hist.* = .{};

    backend.collect(allocator, &snap) catch {};
    sleepMs(150);
    backend.collect(allocator, &snap) catch {};
    hist.push(&snap);

    var size = terminal.resolveSize();
    if (size.cols < 1 or size.rows < 1) size = .{ .rows = 24, .cols = 80 };
    var cv = canvas.Canvas.init(allocator, size.cols, size.rows) catch return 1;
    defer cv.deinit(allocator);

    ui.draw(&cv, .{
        .snap = &snap,
        .hist = hist,
        .delay_ms = opts.delay_ms,
        .sample_no = 1,
    });

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    cv.render(&out, allocator, color, false) catch return 1;
    if (!terminal.writeAll(1, out.items)) return 1;
    return 0;
}

fn runInteractive(allocator: std.mem.Allocator, opts: cli.Options, color: bool) u8 {
    backend.reset();
    var snap: model.Snapshot = .{};
    defer snap.deinit(allocator);
    const hist = allocator.create(history.History) catch return 1;
    defer allocator.destroy(hist);
    hist.* = .{};

    var size = terminal.resolveSize();
    var cv = canvas.Canvas.init(allocator, size.cols, size.rows) catch return 1;
    defer cv.deinit(allocator);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    terminal.enterRaw() catch return 1;
    terminal.enterAltScreen();
    defer terminal.leave();

    var delay_ms: u32 = opts.delay_ms;
    var paused = false;
    var help_visible = false;
    var need_render = true;
    var need_sample = true;
    var sample_no: u64 = 0;
    var next_sample_at: i64 = 0;
    var warming_up = true;
    const warmup_delay_ms: i64 = 250;

    while (true) {
        const new_size = terminal.resolveSize();
        if (new_size.rows != size.rows or new_size.cols != size.cols) {
            size = new_size;
            if (size.cols >= 1 and size.rows >= 1) {
                cv.resize(allocator, size.cols, size.rows) catch {};
            }
            need_render = true;
        }

        const now_ms = monotonicMs();
        if (!paused and (need_sample or now_ms >= next_sample_at)) {
            const sample_started = now_ms;
            var collected = true;
            backend.collect(allocator, &snap) catch {
                collected = false;
            };
            if (collected) {
                hist.push(&snap);
                sample_no += 1;
            }
            need_sample = false;
            const interval: i64 = @min(@as(i64, delay_ms), if (warming_up) warmup_delay_ms else @as(i64, delay_ms));
            warming_up = false;
            next_sample_at = sample_started + interval;
            need_render = true;
        }

        if (need_render) {
            ui.draw(&cv, .{
                .snap = &snap,
                .hist = hist,
                .paused = paused,
                .help_visible = help_visible,
                .delay_ms = delay_ms,
                .sample_no = sample_no,
            });
            cv.render(&out, allocator, color, true) catch break;
            if (!terminal.writeAll(1, out.items)) break;
            need_render = false;
        }

        if (opts.iterations != 0 and sample_no >= opts.iterations) break;

        var timeout_ms: i32 = 100;
        if (!paused) {
            const remain = next_sample_at - monotonicMs();
            timeout_ms = if (remain <= 0) 1 else @intCast(@min(remain, 200));
        }
        switch (terminal.pollInput(timeout_ms)) {
            .none => continue,
            .hangup => break,
            .readable => {},
        }

        var keybuf: [64]u8 = undefined;
        var n = terminal.readStdin(&keybuf);
        if (n == 0) break;
        if (keybuf[n - 1] == 0x1b) {
            var tries: usize = 0;
            while (tries < 2 and n < keybuf.len) : (tries += 1) {
                if (terminal.pollInput(15) != .readable) break;
                const more = terminal.readStdin(keybuf[n..]);
                if (more == 0) break;
                n += more;
                if (keybuf[n - 1] != 0x1b) break;
            }
        }
        var parsed: [64]keys.Key = undefined;
        var quit_now = false;
        for (keys.parseKeys(keybuf[0..n], &parsed)) |key| {
            switch (key) {
                .quit => quit_now = true,
                .pause => {
                    paused = !paused;
                    if (!paused) {
                        backend.reset();
                        need_sample = true;
                        next_sample_at = 0;
                        warming_up = true;
                    }
                    need_render = true;
                },
                .reset => {
                    hist.clear();
                    backend.reset();
                    need_sample = true;
                    next_sample_at = 0;
                    warming_up = true;
                    need_render = true;
                },
                .faster => {
                    delay_ms = cli.adjustDelay(delay_ms, true);
                    next_sample_at = @min(next_sample_at, monotonicMs() + @as(i64, @intCast(delay_ms)));
                    need_render = true;
                },
                .slower => {
                    delay_ms = cli.adjustDelay(delay_ms, false);
                    next_sample_at = monotonicMs() + @as(i64, @intCast(delay_ms));
                    need_render = true;
                },
                .help => {
                    help_visible = !help_visible;
                    need_render = true;
                },
                .redraw => need_render = true,
            }
        }
        if (quit_now) break;
    }
    return 0;
}

fn run(argc: usize, argv: [*][*:0]u8) u8 {
    const allocator = alloc_mod.allocator();
    var argbuf: [32][]const u8 = undefined;
    var nargs: usize = 0;
    var i: usize = 1;
    while (i < argc and nargs < argbuf.len) : (i += 1) {
        argbuf[nargs] = std.mem.span(argv[i]);
        nargs += 1;
    }
    switch (cli.parse(argbuf[0..nargs])) {
        .help => {
            _ = terminal.writeAll(1, cli.help_text);
            return 0;
        },
        .version => {
            _ = terminal.writeAll(1, "vela-top " ++ cli.version ++ "\n");
            return 0;
        },
        .err => |e| {
            printCliError(e);
            return 2;
        },
        .run => |opts| {
            const stdout_tty = terminal.isTty(1);
            const stdin_tty = terminal.isTty(0);
            const color = !opts.no_color and stdout_tty and stdin_tty;
            const want_once = opts.once or opts.iterations == 1;
            const interactive = !want_once and stdout_tty and stdin_tty;
            if (!interactive) return runSingleFrame(allocator, opts, color);
            return runInteractive(allocator, opts, color);
        },
    }
}

pub export fn main(argc: usize, argv: [*][*:0]u8) callconv(.c) noreturn {
    const code = run(argc, argv);
    terminal.leave();
    sys.exit(code);
}
