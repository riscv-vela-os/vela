//! vela-httpd: a small native HTTP/1.1 server for Vela OS.
//!
//! The server uses no libc and no heap allocator.  It is a single-process,
//! non-blocking poll loop with a bounded number of client slots, so a slow or
//! malicious client cannot pin the shell/sshd or exhaust the tiny socket table
//! of a Milk-V Duo running Vela.  Responses always close the connection.

const std = @import("std");
const sys = @import("vela_sys.zig");

pub const version = "1.0.0";
pub const default_port: u16 = 8080;

const max_clients = 4;
const max_request_bytes = 4096;
const request_timeout_ticks: u64 = 500; // 5 seconds (10 ms kernel ticks)
const poll_interval_ticks: i32 = 50; // wake at least every 500 ms for deadlines

const text_plain = "text/plain; charset=utf-8";
const app_json = "application/json; charset=utf-8";
const text_html = "text/html; charset=utf-8";

const usage_text =
    \\Usage: vela-httpd [OPTIONS] [PORT]
    \\
    \\Native HTTP/1.1 server for Vela OS (default port 8080).
    \\
    \\Options:
    \\  --port <port>   Listen port, 1-65535
    \\  -h, --help      Show this help and exit
    \\  -V, --version   Show version and exit
    \\
    \\Endpoints:
    \\  GET /             HTML status page
    \\  GET /health       JSON liveness check
    \\  GET /api/status   JSON memory/filesystem/process statistics
    \\
;

const root_html =
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width,initial-scale=1">
    \\<title>Vela OS</title>
    \\<style>
    \\body{font-family:system-ui,sans-serif;max-width:42rem;margin:3rem auto;padding:0 1rem;line-height:1.55;color:#1f2937;background:#f8fafc}
    \\code{background:#e2e8f0;padding:.1rem .35rem;border-radius:.25rem}
    \\a{color:#2563eb}
    \\li{margin:.35rem 0}
    \\</style>
    \\</head>
    \\<body>
    \\<h1>Vela OS HTTP Server</h1>
    \\<p>Running natively on Milk-V Duo 64M (RISC-V) with Zig.</p>
    \\<ul>
    \\<li><a href="/health"><code>/health</code></a> &mdash; liveness check</li>
    \\<li><a href="/api/status"><code>/api/status</code></a> &mdash; system status JSON</li>
    \\</ul>
    \\<p>Server: <code>vela-httpd 1.0.0</code> &middot; HTTP/1.1 &middot; Connection: close</p>
    \\</body>
    \\</html>
    \\
;

const health_json = "{\"status\":\"ok\",\"service\":\"vela-httpd\",\"version\":\"1.0.0\"}\n";

const Conn = struct {
    fd: i32 = -1,
    len: usize = 0,
    deadline_ticks: u64 = 0,
    buf: [max_request_bytes]u8 = undefined,
};

var conns: [max_clients]Conn = @splat(.{});
var header_buf: [512]u8 = undefined;
var json_buf: [1024]u8 = undefined;

fn writeStderr(msg: []const u8) void {
    _ = sys.writeAll(2, msg);
}

fn writeStdout(msg: []const u8) void {
    _ = sys.writeAll(1, msg);
}

fn parsePort(text: []const u8) ?u16 {
    if (text.len == 0 or text.len > 5) return null;
    var value: u32 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
        value = value * 10 + (c - '0');
        if (value > 65535) return null;
    }
    if (value == 0) return null;
    return @intCast(value);
}

fn findHeaderEnd(data: []const u8) ?usize {
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        if (data[i] == '\r' and i + 3 < data.len and
            data[i + 1] == '\n' and data[i + 2] == '\r' and data[i + 3] == '\n')
        {
            return i + 4;
        }
        if (data[i] == '\n' and i + 1 < data.len and data[i + 1] == '\n') {
            return i + 2;
        }
    }
    return null;
}

fn findLineEnd(data: []const u8) ?usize {
    for (data, 0..) |c, i| {
        if (c == '\r' or c == '\n') return i;
    }
    return null;
}

fn validTarget(target: []const u8) bool {
    if (target.len == 0 or target[0] != '/' or target.len > 2048) return false;
    for (target) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn sendResponse(
    fd: i32,
    status: []const u8,
    content_type: []const u8,
    body: []const u8,
    include_body: bool,
    allow_header: bool,
) void {
    const allow: []const u8 = if (allow_header) "Allow: GET, HEAD\r\n" else "";
    const hdr = std.fmt.bufPrint(
        &header_buf,
        "HTTP/1.1 {s}\r\nServer: vela-httpd/{s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n{s}\r\n",
        .{ status, version, content_type, body.len, allow },
    ) catch return;
    if (!sys.writeAll(fd, hdr)) return;
    if (include_body and body.len > 0) {
        _ = sys.writeAll(fd, body);
    }
}

fn sendError(fd: i32, status: []const u8, body: []const u8, include_body: bool, allow: bool) void {
    sendResponse(fd, status, text_plain, body, include_body, allow);
}

fn buildStatusJson() []const u8 {
    var mi: sys.MemInfo = std.mem.zeroes(sys.MemInfo);
    var fi: sys.FsInfo = std.mem.zeroes(sys.FsInfo);
    if (!sys.meminfo(&mi)) mi = std.mem.zeroes(sys.MemInfo);
    if (!sys.fsinfo(&fi)) fi = std.mem.zeroes(sys.FsInfo);
    const page_size: u64 = 4096;
    const uptime_seconds = mi.uptime_ticks / 100;
    const fs_kind: []const u8 = if ((fi.flags & 1) != 0) "sd0" else "ramfs";
    return std.fmt.bufPrint(
        &json_buf,
        "{{\"service\":\"vela-httpd\",\"version\":\"{s}\",\"hostname\":\"vela\",\"pid\":{d},\"uptime_ticks\":{d},\"uptime_seconds\":{d},\"cpus\":{d},\"processes\":{d},\"memory\":{{\"total_bytes\":{d},\"free_bytes\":{d},\"total_pages\":{d},\"free_pages\":{d}}},\"filesystem\":{{\"kind\":\"{s}\",\"total_blocks\":{d},\"free_blocks\":{d},\"block_size\":{d},\"total_inodes\":{d},\"free_inodes\":{d}}}}}\n",
        .{
            version,
            sys.getpid(),
            mi.uptime_ticks,
            uptime_seconds,
            mi.ncpu,
            mi.nproc,
            mi.total_pages * page_size,
            mi.free_pages * page_size,
            mi.total_pages,
            mi.free_pages,
            fs_kind,
            fi.total_blocks,
            fi.free_blocks,
            fi.block_size,
            fi.total_inodes,
            fi.free_inodes,
        },
    ) catch "{\"error\":\"status formatting failed\"}\n";
}

fn respondToRequest(fd: i32, data: []const u8) void {
    const line_end = findLineEnd(data) orelse {
        sendError(fd, "400 Bad Request", "Bad Request\n", true, false);
        return;
    };
    const line = data[0..line_end];

    var pos: usize = 0;
    const m_start = pos;
    while (pos < line.len and line[pos] != ' ') pos += 1;
    if (pos == m_start or pos >= line.len) {
        sendError(fd, "400 Bad Request", "Bad Request\n", true, false);
        return;
    }
    const method = line[m_start..pos];
    pos += 1;

    const t_start = pos;
    while (pos < line.len and line[pos] != ' ') pos += 1;
    if (pos == t_start or pos >= line.len) {
        sendError(fd, "400 Bad Request", "Bad Request\n", true, false);
        return;
    }
    const target = line[t_start..pos];
    pos += 1;

    const v_start = pos;
    while (pos < line.len and line[pos] != ' ') pos += 1;
    if (pos == v_start or pos != line.len) {
        sendError(fd, "400 Bad Request", "Bad Request\n", true, false);
        return;
    }
    const http_version = line[v_start..pos];

    if (!validTarget(target)) {
        sendError(fd, "400 Bad Request", "Bad Request\n", true, false);
        return;
    }
    if (!std.mem.eql(u8, http_version, "HTTP/1.1") and
        !std.mem.eql(u8, http_version, "HTTP/1.0"))
    {
        sendError(fd, "505 HTTP Version Not Supported", "HTTP Version Not Supported\n", true, false);
        return;
    }

    const is_get = std.mem.eql(u8, method, "GET");
    const is_head = std.mem.eql(u8, method, "HEAD");
    if (!is_get and !is_head) {
        sendError(fd, "405 Method Not Allowed", "Method Not Allowed\n", true, true);
        return;
    }
    const include_body = !is_head;

    const query = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    const path = target[0..query];

    if (std.mem.eql(u8, path, "/")) {
        sendResponse(fd, "200 OK", text_html, root_html, include_body, false);
    } else if (std.mem.eql(u8, path, "/health")) {
        sendResponse(fd, "200 OK", app_json, health_json, include_body, false);
    } else if (std.mem.eql(u8, path, "/api/status")) {
        const body = buildStatusJson();
        sendResponse(fd, "200 OK", app_json, body, include_body, false);
    } else if (std.mem.eql(u8, path, "/favicon.ico")) {
        sendResponse(fd, "204 No Content", "image/x-icon", "", false, false);
    } else {
        sendError(fd, "404 Not Found", "Not Found\n", include_body, false);
    }
}

fn closeConn(c: *Conn) void {
    if (c.fd >= 0) sys.close(c.fd);
    c.fd = -1;
    c.len = 0;
    c.deadline_ticks = 0;
}

fn closeAll() void {
    for (&conns) |*c| closeConn(c);
}

fn handleClient(c: *Conn) void {
    if (c.fd < 0) return;
    if (c.len >= max_request_bytes) {
        sendError(c.fd, "431 Request Header Fields Too Large", "Request Header Fields Too Large\n", true, false);
        closeConn(c);
        return;
    }
    const r = sys.read(c.fd, c.buf[c.len..]);
    if (r <= 0) {
        closeConn(c);
        return;
    }
    c.len += @intCast(r);
    if (findHeaderEnd(c.buf[0..c.len])) |end| {
        respondToRequest(c.fd, c.buf[0..end]);
        closeConn(c);
        return;
    }
    if (c.len >= max_request_bytes) {
        sendError(c.fd, "431 Request Header Fields Too Large", "Request Header Fields Too Large\n", true, false);
        closeConn(c);
    }
}

fn acceptClient(listener: i32) void {
    const fd = sys.accept(listener);
    if (fd < 0) return;
    var slot: ?*Conn = null;
    for (&conns) |*c| {
        if (c.fd < 0) {
            slot = c;
            break;
        }
    }
    if (slot) |c| {
        c.fd = fd;
        c.len = 0;
        c.deadline_ticks = sys.uptimeTicks() + request_timeout_ticks;
    } else {
        sendError(fd, "503 Service Unavailable", "Server busy\n", true, false);
        sys.close(fd);
    }
}

fn runServer(port: u16) u8 {
    const listener = sys.socket(2, 1, 0); // AF_INET, SOCK_STREAM
    if (listener < 0) {
        writeStderr("vela-httpd: socket() failed\n");
        return 1;
    }
    if (!sys.bind(listener, port)) {
        writeStderr("vela-httpd: bind() failed\n");
        sys.close(listener);
        return 1;
    }
    if (!sys.listen(listener, 4)) {
        writeStderr("vela-httpd: listen() failed\n");
        sys.close(listener);
        return 1;
    }

    const banner = std.fmt.bufPrint(&header_buf, "vela-httpd {s} listening on port {d}\n", .{ version, port }) catch "vela-httpd listening\n";
    writeStdout(banner);

    while (true) {
        const now = sys.uptimeTicks();
        for (&conns) |*c| {
            if (c.fd >= 0 and now >= c.deadline_ticks) {
                sendError(c.fd, "408 Request Timeout", "Request Timeout\n", true, false);
                closeConn(c);
            }
        }

        var fds: [1 + max_clients]sys.PollFd = undefined;
        fds[0] = .{ .fd = listener, .events = sys.POLLIN, .revents = 0 };
        for (&conns, 0..) |*c, i| {
            if (c.fd >= 0) {
                fds[1 + i] = .{ .fd = c.fd, .events = sys.POLLIN, .revents = 0 };
            } else {
                fds[1 + i] = .{ .fd = -1, .events = 0, .revents = 0 };
            }
        }

        const ready = sys.poll(&fds, poll_interval_ticks);
        if (ready < 0) {
            closeAll();
            sys.close(listener);
            return 1;
        }
        if (ready == 0) continue;

        if ((fds[0].revents & (sys.POLLIN | sys.POLLERR | sys.POLLHUP)) != 0) {
            acceptClient(listener);
        }
        for (&conns, 0..) |*c, i| {
            if (c.fd < 0) continue;
            const ev = fds[1 + i].revents;
            if (ev != 0) handleClient(c);
        }
    }
}

fn run(argc: usize, argv: [*][*:0]u8) u8 {
    var port: u16 = default_port;
    var have_port = false;
    var i: usize = 1;
    while (i < argc) : (i += 1) {
        const arg = std.mem.span(argv[i]);
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            writeStdout(usage_text);
            return 0;
        }
        if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            writeStdout("vela-httpd " ++ version ++ "\n");
            return 0;
        }
        if (std.mem.eql(u8, arg, "--port")) {
            if (have_port) {
                writeStderr("vela-httpd: port specified more than once\n");
                return 2;
            }
            i += 1;
            if (i >= argc) {
                writeStderr("vela-httpd: --port requires a value\n");
                return 2;
            }
            port = parsePort(std.mem.span(argv[i])) orelse {
                writeStderr("vela-httpd: invalid port (expected 1-65535)\n");
                return 2;
            };
            have_port = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--port=")) {
            if (have_port) {
                writeStderr("vela-httpd: port specified more than once\n");
                return 2;
            }
            port = parsePort(arg["--port=".len..]) orelse {
                writeStderr("vela-httpd: invalid port (expected 1-65535)\n");
                return 2;
            };
            have_port = true;
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') {
            writeStderr("vela-httpd: unknown option\n");
            return 2;
        }
        if (have_port) {
            writeStderr("vela-httpd: unexpected extra argument\n");
            return 2;
        }
        port = parsePort(arg) orelse {
            writeStderr("vela-httpd: invalid port (expected 1-65535)\n");
            return 2;
        };
        have_port = true;
    }
    return runServer(port);
}

pub export fn main(argc: usize, argv: [*][*:0]u8) callconv(.c) noreturn {
    const code = run(argc, argv);
    sys.exit(code);
}
