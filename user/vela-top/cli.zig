//! Command-line parsing (pure, no I/O) and help text.

const std = @import("std");

pub const version = "0.1.0";
pub const default_delay_ms: u32 = 1000;
pub const min_delay_ms: u32 = 100;
pub const max_delay_ms: u32 = 10000;
pub const delay_step_ms: u32 = 100;

pub const Options = struct {
    once: bool = false,
    delay_ms: u32 = default_delay_ms,
    /// 0 means run until quit.
    iterations: u64 = 0,
    no_color: bool = false,
};

pub const ParseErrorKind = enum {
    unknown_option,
    missing_value,
    invalid_value,
    unexpected_argument,
};

pub const ParseError = struct {
    kind: ParseErrorKind,
    arg: []const u8,
};

pub const ParseResult = union(enum) {
    run: Options,
    help,
    version,
    err: ParseError,
};

fn parseDelay(text: []const u8) ?u32 {
    const v = std.fmt.parseUnsigned(u32, text, 10) catch return null;
    if (v < min_delay_ms or v > max_delay_ms) return null;
    return v;
}

fn parseIterations(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    return std.fmt.parseUnsigned(u64, text, 10) catch return null;
}

fn takeValue(args: []const []const u8, index: *usize, inline_value: ?[]const u8) ?[]const u8 {
    if (inline_value) |v| return v;
    if (index.* + 1 >= args.len) return null;
    index.* += 1;
    return args[index.*];
}

/// Parse arguments *excluding* argv[0].
pub fn parse(args: []const []const u8) ParseResult {
    var opts: Options = .{};
    var i: usize = 0;
    var end_of_options = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!end_of_options and std.mem.eql(u8, arg, "--")) {
            end_of_options = true;
            continue;
        }
        if (end_of_options or arg.len == 0 or arg[0] != '-') {
            return .{ .err = .{ .kind = .unexpected_argument, .arg = arg } };
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return .help;
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) return .version;
        if (std.mem.eql(u8, arg, "--once")) {
            opts.once = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-color")) {
            opts.no_color = true;
            continue;
        }

        // Options with values, both `--opt value` and `--opt=value`.
        var name = arg;
        var inline_value: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            name = arg[0..eq];
            inline_value = arg[eq + 1 ..];
        }

        if (std.mem.eql(u8, name, "--delay")) {
            const value = takeValue(args, &i, inline_value) orelse
                return .{ .err = .{ .kind = .missing_value, .arg = "--delay" } };
            opts.delay_ms = parseDelay(value) orelse
                return .{ .err = .{ .kind = .invalid_value, .arg = value } };
        } else if (std.mem.eql(u8, name, "--iterations")) {
            const value = takeValue(args, &i, inline_value) orelse
                return .{ .err = .{ .kind = .missing_value, .arg = "--iterations" } };
            opts.iterations = parseIterations(value) orelse
                return .{ .err = .{ .kind = .invalid_value, .arg = value } };
        } else {
            return .{ .err = .{ .kind = .unknown_option, .arg = arg } };
        }
    }
    return .{ .run = opts };
}

/// Step the refresh interval up (`faster`) or down, clamped to the valid range.
pub fn adjustDelay(current: u32, faster: bool) u32 {
    const clamped = std.math.clamp(current, min_delay_ms, max_delay_ms);
    if (faster) {
        const next = clamped +| delay_step_ms;
        return @min(next, max_delay_ms);
    }
    if (clamped <= min_delay_ms + delay_step_ms) return min_delay_ms;
    return clamped - delay_step_ms;
}

pub const help_text =
    \\vela-top — a Vela OS terminal system monitor written in Zig
    \\
    \\Usage: vela-top [options]
    \\
    \\Options:
    \\  --once                Print a single frame and exit (no alternate screen)
    \\  --delay <ms>          Refresh interval in milliseconds (default 1000, range 100..10000)
    \\  --iterations <n>      Number of frames to render before exiting (default 0 = forever;
    \\                        n = 1 prints one frame and exits)
    \\  --no-color            Disable 24-bit color output
    \\  -h, --help            Show this help and exit
    \\  -V, --version         Show version and exit
    \\
    \\Keys (interactive mode):
    \\  q / Q / Esc / Ctrl-C  Quit
    \\  p / Space             Pause / resume sampling
    \\  r                     Reset history graphs
    \\  + / -                 Adjust refresh interval
    \\  h / ?                 Toggle help overlay
    \\  Ctrl-L                Force full redraw
    \\
    \\When stdout is not a terminal (or --once / --iterations 1 is used), vela-top
    \\prints one frame without the alternate screen and exits. Color is enabled
    \\only when stdout is a terminal and NO_COLOR is not set.
    \\
;

test "cli defaults" {
    const r = parse(&.{});
    switch (r) {
        .run => |o| {
            try std.testing.expect(!o.once);
            try std.testing.expectEqual(@as(u32, 1000), o.delay_ms);
            try std.testing.expectEqual(@as(u64, 0), o.iterations);
            try std.testing.expect(!o.no_color);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "cli parses all options in both forms" {
    const r = parse(&.{ "--once", "--no-color", "--delay=250", "--iterations", "3" });
    switch (r) {
        .run => |o| {
            try std.testing.expect(o.once);
            try std.testing.expect(o.no_color);
            try std.testing.expectEqual(@as(u32, 250), o.delay_ms);
            try std.testing.expectEqual(@as(u64, 3), o.iterations);
        },
        else => return error.TestUnexpectedResult,
    }
    const r2 = parse(&.{ "--delay", "100", "--iterations=1" });
    switch (r2) {
        .run => |o| {
            try std.testing.expectEqual(@as(u32, 100), o.delay_ms);
            try std.testing.expectEqual(@as(u64, 1), o.iterations);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(ParseResult.help, parse(&.{"--help"}));
    try std.testing.expectEqual(ParseResult.help, parse(&.{"-h"}));
    try std.testing.expectEqual(ParseResult.version, parse(&.{"--version"}));
    try std.testing.expectEqual(ParseResult.version, parse(&.{"-V"}));
}

test "cli rejects bad input" {
    switch (parse(&.{"--bogus"})) {
        .err => |e| try std.testing.expectEqual(ParseErrorKind.unknown_option, e.kind),
        else => return error.TestUnexpectedResult,
    }
    switch (parse(&.{"--delay"})) {
        .err => |e| try std.testing.expectEqual(ParseErrorKind.missing_value, e.kind),
        else => return error.TestUnexpectedResult,
    }
    switch (parse(&.{ "--delay", "50" })) {
        .err => |e| try std.testing.expectEqual(ParseErrorKind.invalid_value, e.kind),
        else => return error.TestUnexpectedResult,
    }
    switch (parse(&.{"--delay=10001"})) {
        .err => |e| try std.testing.expectEqual(ParseErrorKind.invalid_value, e.kind),
        else => return error.TestUnexpectedResult,
    }
    switch (parse(&.{"--delay=abc"})) {
        .err => |e| try std.testing.expectEqual(ParseErrorKind.invalid_value, e.kind),
        else => return error.TestUnexpectedResult,
    }
    switch (parse(&.{"--iterations=-1"})) {
        .err => |e| try std.testing.expectEqual(ParseErrorKind.invalid_value, e.kind),
        else => return error.TestUnexpectedResult,
    }
    switch (parse(&.{"file.txt"})) {
        .err => |e| try std.testing.expectEqual(ParseErrorKind.unexpected_argument, e.kind),
        else => return error.TestUnexpectedResult,
    }
    // --once after --help is irrelevant: help wins immediately.
    try std.testing.expectEqual(ParseResult.help, parse(&.{ "--help", "--bogus" }));
}

test "delay adjustment clamps" {
    try std.testing.expectEqual(@as(u32, 1100), adjustDelay(1000, true));
    try std.testing.expectEqual(@as(u32, 900), adjustDelay(1000, false));
    try std.testing.expectEqual(@as(u32, 10000), adjustDelay(9950, true));
    try std.testing.expectEqual(@as(u32, 100), adjustDelay(150, false));
    try std.testing.expectEqual(@as(u32, 100), adjustDelay(100, false));
    try std.testing.expectEqual(@as(u32, 10000), adjustDelay(10000, true));
}
