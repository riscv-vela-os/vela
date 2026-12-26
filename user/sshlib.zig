//! Compact SSH-2 server protocol used by the vela `sshd`.
//!
//! Supported algorithms:
//!   kex:        curve25519-sha256, curve25519-sha256@libssh.org
//!   host key:   ssh-ed25519 (fixed demo seed, see HOST_KEY_SEED)
//!   cipher:     aes128-ctr
//!   mac:        hmac-sha2-256
//!   compression:none
//!   auth:       password (single user, configured by the caller)
//!
//! The module is generic over a small `Sys` interface so the exact same code
//! runs in the xv6 user process and in a native host test harness (which is
//! exercised against OpenSSH's `ssh` client).

const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Ed25519 = std.crypto.sign.Ed25519;
const X25519 = std.crypto.dh.X25519;
const Aes128 = std.crypto.core.aes.Aes128;
const AesCtx = std.crypto.core.aes.AesEncryptCtx(Aes128);

pub const server_banner = "SSH-2.0-vela_1.0";

/// Demo host key seed.  It is compiled into the kernel image; this is a
/// teaching OS, not a hardened server.  Replace it to change the fingerprint.
const HOST_KEY_SEED = [32]u8{
    0x78, 0x76, 0x36, 0x2d, 0x7a, 0x69, 0x67, 0x20,
    0x64, 0x75, 0x6f, 0x2d, 0x32, 0x35, 0x36, 0x20,
    0x73, 0x73, 0x68, 0x64, 0x20, 0x68, 0x6f, 0x73,
    0x74, 0x20, 0x6b, 0x65, 0x79, 0x20, 0x76, 0x31,
};

// SSH message numbers (RFC 4251..4254)
const msg_disconnect = 1;
const msg_ignore = 2;
const msg_unimplemented = 3;
const msg_debug = 4;
const msg_service_request = 5;
const msg_service_accept = 6;
const msg_ext_info = 7;
const msg_kexinit = 20;
const msg_newkeys = 21;
const msg_kex_ecdh_init = 30;
const msg_kex_ecdh_reply = 31;
const msg_userauth_request = 50;
const msg_userauth_failure = 51;
const msg_userauth_success = 52;
const msg_global_request = 80;
const msg_request_success = 81;
const msg_request_failure = 82;
const msg_channel_open = 90;
const msg_channel_open_confirmation = 91;
const msg_channel_open_failure = 92;
const msg_channel_window_adjust = 93;
const msg_channel_data = 94;
const msg_channel_extended_data = 95;

/// Expand bare LF bytes to CRLF for pty output (the equivalent of the kernel
/// tty ONLCR flag).  The shell writes to a pipe here, not a real tty, so it
/// emits only "\n"; without "\r" the remote terminal advances down a column
/// without returning to the left margin, producing staircase output.  Runs
/// in place from the end so callers can pass the read buffer directly; at
/// most 2x expansion.  Existing CRLF sequences are left intact, including a
/// CR at the end of the previous chunk.
fn expandPtyNewlines(buf: []u8, n: usize, prev_cr: *bool) usize {
    var extra: usize = 0;
    var last_cr = prev_cr.*;
    for (buf[0..n]) |c| {
        if (c == '\n' and !last_cr) extra += 1;
        last_cr = c == '\r';
    }
    if (extra == 0) {
        prev_cr.* = last_cr;
        return n;
    }
    var src = n;
    var dst = n + extra;
    while (src > 0) {
        src -= 1;
        const c = buf[src];
        if (c == '\n') {
            const before_cr = if (src == 0) prev_cr.* else buf[src - 1] == '\r';
            if (!before_cr) {
                dst -= 1;
                buf[dst] = '\n';
                dst -= 1;
                buf[dst] = '\r';
                continue;
            }
        }
        dst -= 1;
        buf[dst] = c;
    }
    prev_cr.* = last_cr;
    return n + extra;
}

test "pty output expands bare LF to CRLF" {
    var prev = false;
    var a: [32]u8 = undefined;
    @memcpy(a[0..4], "a\nb\n");
    const n1 = expandPtyNewlines(&a, 4, &prev);
    try std.testing.expectEqualStrings("a\r\nb\r\n", a[0..n1]);
    try std.testing.expect(!prev);

    // Existing CRLF must not be doubled.
    var b: [32]u8 = undefined;
    @memcpy(b[0..6], "a\r\nb\r\n");
    const n2 = expandPtyNewlines(&b, 6, &prev);
    try std.testing.expectEqualStrings("a\r\nb\r\n", b[0..n2]);
    try std.testing.expect(!prev);

    // A CR at the end of one read pairs with a leading LF in the next.
    var c: [32]u8 = undefined;
    @memcpy(c[0..2], "x\r");
    const n3 = expandPtyNewlines(&c, 2, &prev);
    try std.testing.expectEqualStrings("x\r", c[0..n3]);
    try std.testing.expect(prev);
    @memcpy(c[0..3], "\ny\n");
    const n4 = expandPtyNewlines(&c, 3, &prev);
    try std.testing.expectEqualStrings("\ny\r\n", c[0..n4]);
    try std.testing.expect(!prev);

    // Consecutive bare LFs each get a CR.
    var d: [16]u8 = undefined;
    @memcpy(d[0..2], "\n\n");
    const n5 = expandPtyNewlines(&d, 2, &prev);
    try std.testing.expectEqualStrings("\r\n\r\n", d[0..n5]);
}
const msg_channel_eof = 96;
const msg_channel_close = 97;
const msg_channel_request = 98;
const msg_channel_success = 99;
const msg_channel_failure = 100;

const max_payload = 32768;
const pkt_buf_size = max_payload + 512;
const our_channel_window: u32 = 256 * 1024;
/// Maximum failed authentication requests per connection before the server
/// sends SSH_MSG_DISCONNECT and closes the session.  Bounds online password
/// guessing on a single TCP connection.
const max_auth_attempts: u8 = 6;

pub const Error = error{
    Eof,
    Malformed,
    Protocol,
    NoCommonAlgorithm,
    TooBig,
    AuthFailed,
    Io,
    SpawnFailed,
    Disconnected,
    WriteFailed,
};

// ---------------------------------------------------------------------------
// Buffer builder / reader
// ---------------------------------------------------------------------------

fn wr32be(dst: []u8, v: u32) void {
    std.mem.writeInt(u32, dst[0..4], v, .big);
}
fn rd32be(src: []const u8) u32 {
    return std.mem.readInt(u32, src[0..4], .big);
}

const Builder = struct {
    buf: []u8,
    len: usize = 0,

    fn init(buf: []u8) Builder {
        return .{ .buf = buf };
    }
    fn putByte(self: *Builder, b: u8) !void {
        if (self.len + 1 > self.buf.len) return Error.TooBig;
        self.buf[self.len] = b;
        self.len += 1;
    }
    fn putU32(self: *Builder, v: u32) !void {
        if (self.len + 4 > self.buf.len) return Error.TooBig;
        wr32be(self.buf[self.len..], v);
        self.len += 4;
    }
    fn putBool(self: *Builder, v: bool) !void {
        try self.putByte(if (v) 1 else 0);
    }
    fn putRaw(self: *Builder, data: []const u8) !void {
        if (self.len + data.len > self.buf.len) return Error.TooBig;
        @memcpy(self.buf[self.len .. self.len + data.len], data);
        self.len += data.len;
    }
    fn putString(self: *Builder, s: []const u8) !void {
        try self.putU32(@intCast(s.len));
        try self.putRaw(s);
    }
    fn slice(self: *const Builder) []const u8 {
        return self.buf[0..self.len];
    }
};

const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn init(buf: []const u8) Reader {
        return .{ .buf = buf };
    }
    fn getByte(self: *Reader) !u8 {
        if (self.pos + 1 > self.buf.len) return Error.Malformed;
        const b = self.buf[self.pos];
        self.pos += 1;
        return b;
    }
    fn getU32(self: *Reader) !u32 {
        if (self.pos + 4 > self.buf.len) return Error.Malformed;
        const v = rd32be(self.buf[self.pos..]);
        self.pos += 4;
        return v;
    }
    fn getBool(self: *Reader) !bool {
        return (try self.getByte()) != 0;
    }
    fn getString(self: *Reader) ![]const u8 {
        const n = try self.getU32();
        if (n > self.buf.len - self.pos) return Error.Malformed;
        const s = self.buf[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }
    fn rest(self: *Reader) []const u8 {
        return self.buf[self.pos..];
    }
};

fn nameListHas(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, name)) return true;
    }
    return false;
}

fn timingSafeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

// ---------------------------------------------------------------------------
// Crypto helpers
// ---------------------------------------------------------------------------

const AesCtr = struct {
    ctx: AesCtx,
    ctr: [16]u8,
    ks: [16]u8 = undefined,
    pos: u8 = 16,

    fn init(key: [16]u8, iv: [16]u8) AesCtr {
        return .{ .ctx = Aes128.initEnc(key), .ctr = iv };
    }

    fn incCtr(self: *AesCtr) void {
        var i: usize = 16;
        while (i > 0) {
            i -= 1;
            self.ctr[i] +%= 1;
            if (self.ctr[i] != 0) break;
        }
    }

    fn xor(self: *AesCtr, data: []u8) void {
        for (data) |*b| {
            if (self.pos == 16) {
                self.ctx.encrypt(&self.ks, &self.ctr);
                self.incCtr();
                self.pos = 0;
            }
            b.* ^= self.ks[self.pos];
            self.pos += 1;
        }
    }
};

/// Encode raw bytes as an SSH mpint (RFC 4251).  Returns the number of bytes
/// written to `out` (0 for the integer zero).
fn mpintBytes(raw: []const u8, out: []u8) usize {
    var first: usize = 0;
    while (first < raw.len and raw[first] == 0) first += 1;
    if (first == raw.len) return 0;
    var n: usize = 0;
    if (raw[first] & 0x80 != 0) {
        out[0] = 0;
        n = 1;
    }
    const rest = raw.len - first;
    @memcpy(out[n .. n + rest], raw[first..]);
    return n + rest;
}

fn hashPutString(h: *Sha256, s: []const u8) void {
    var lenbuf: [4]u8 = undefined;
    wr32be(&lenbuf, @intCast(s.len));
    h.update(&lenbuf);
    h.update(s);
}

fn hashPutMpint(h: *Sha256, raw: []const u8) void {
    var tmp: [64]u8 = undefined;
    const n = mpintBytes(raw, &tmp);
    var lenbuf: [4]u8 = undefined;
    wr32be(&lenbuf, @intCast(n));
    h.update(&lenbuf);
    h.update(tmp[0..n]);
}

/// key = HASH(K || H || letter || session_id).  All derivations we need are at
/// most 32 bytes, so one SHA-256 round is sufficient.
fn deriveKey(shared_raw: []const u8, exchange_hash: [32]u8, letter: u8, session_id: [32]u8, out: []u8) void {
    var h = Sha256.init(.{});
    hashPutMpint(&h, shared_raw);
    h.update(&exchange_hash);
    h.update(&.{letter});
    h.update(&session_id);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    @memcpy(out, digest[0..out.len]);
}

fn randomSalt() [32]u8 {
    // Mixed into the ephemeral key seed via the Sys randomSeed(); nothing
    // secret lives here.
    return .{
        0x9e, 0x37, 0x79, 0xb9, 0x7f, 0x4a, 0x7c, 0x15,
        0xf3, 0x9c, 0xc0, 0x3a, 0x89, 0x8f, 0xe3, 0x5d,
        0x21, 0x53, 0x4e, 0x8b, 0x2c, 0x8e, 0x51, 0x0a,
        0x11, 0x9b, 0x3f, 0x7a, 0xd5, 0x6c, 0x1f, 0x2e,
    };
}

// ---------------------------------------------------------------------------
// Sys interface contract (duck-typed)
// ---------------------------------------------------------------------------
//
// Sys must provide:
//   Fd = i32
//   Shell (opaque to sshlib)
//   readSome(fd, buf) !usize
//   writeAll(fd, data) !void
//   poll(fds: []PollFd, timeout_ms: i32) !void   (fills revents)
//   shellPollFd(sh: *Shell) Fd
//   spawnShell(cmd: ?[]const u8, pty: bool, cols: u32, rows: u32) !Shell
//   shellRead(sh, buf) !usize
//   shellWrite(sh, data) !void
//   shellWriteSome(sh, data) !usize  (may return 0 when the pty/pipe is full)
//   shellEof(sh) void
//   shellCloseWrite(sh) void
//   shellSetWinsize(sh, cols, rows) void
//   shellKill(sh) void
//   shellClose(sh) void
//   randomSeed() [32]u8
//   log(comptime fmt, args) void
//   fileOpen/fileRead/fileWrite/fileSeek/fileClose/fileStat/fileFstat
//   fileUnlink/fileMkdir/fileRmdir/fileRename
//   tcpConnect/tcpListen/tcpAccept/tcpClose

pub const pollin: u16 = 0x0001;
pub const pollout: u16 = 0x0004;
pub const pollhup: u16 = 0x0010;
pub const pollerr: u16 = 0x0008;

pub const PollFd = extern struct {
    fd: i32,
    events: u16,
    revents: u16,
};

pub const FileStat = struct {
    is_dir: bool = false,
    is_reg: bool = true,
    size: u64 = 0,
    ino: u32 = 0,
    nlink: u32 = 1,
};

pub const file_open_read: u32 = 1;
pub const file_open_write: u32 = 2;
pub const file_open_create: u32 = 4;
pub const file_open_trunc: u32 = 8;
pub const file_open_excl: u32 = 16;

const max_channels: usize = 8;
const max_listeners: usize = 4;
const max_poll_fds: usize = 16;
const max_sftp_handles: usize = 12;
const max_path_len: usize = 127;
const local_channel_window: u32 = 65536;
const shell_in_cap: usize = 65536;
const window_adjust_threshold: u32 = 32768;
const max_channel_payload: u32 = 16384;
const max_defer_bytes: usize = 65536;
const sftp_in_cap: usize = 65536;
const max_sftp_packet: u32 = sftp_in_cap - 4;
// A v3 READ request may ask for up to 64 KiB; response needs 13 bytes of
// header/length around the data.  Keep the output ring large enough for one
// maximal response while an earlier one drains.
const max_sftp_read: usize = 65536;
const max_sftp_response: usize = max_sftp_read + 64;
const sftp_out_cap: usize = max_sftp_response * 2;
/// Server-initiated rekey threshold.  Client-initiated rekey (OpenSSH
/// RekeyLimit) is always honoured; this bounds exposure of long-lived keys.
const rekey_bytes_limit: u64 = 1024 * 1024;

// SFTP v3 packet types
const fxp_init = 1;
const fxp_version = 2;
const fxp_open = 3;
const fxp_close = 4;
const fxp_read = 5;
const fxp_write = 6;
const fxp_lstat = 7;
const fxp_fstat = 8;
const fxp_setstat = 9;
const fxp_fsetstat = 10;
const fxp_opendir = 11;
const fxp_readdir = 12;
const fxp_remove = 13;
const fxp_mkdir = 14;
const fxp_rmdir = 15;
const fxp_realpath = 16;
const fxp_stat = 17;
const fxp_rename = 18;
const fxp_readlink = 19;
const fxp_symlink = 20;
const fxp_status = 101;
const fxp_handle = 102;
const fxp_data = 103;
const fxp_name = 104;
const fxp_attrs = 105;
const fxp_extended = 200;

const fx_ok = 0;
const fx_eof = 1;
const fx_no_such_file = 2;
const fx_permission_denied = 3;
const fx_failure = 4;
const fx_bad_message = 5;
const fx_op_unsupported = 8;

const sftp_fxf_read: u32 = 0x1;
const sftp_fxf_write: u32 = 0x2;
const sftp_fxf_append: u32 = 0x4;
const sftp_fxf_creat: u32 = 0x8;
const sftp_fxf_trunc: u32 = 0x10;
const sftp_fxf_excl: u32 = 0x20;

pub fn Server(comptime Sys: type) type {
    return struct {
        const Self = @This();
        const Fd = Sys.Fd;

        const ChannelKind = enum { none, session, direct_tcpip, forwarded_tcpip };
        const SessionSub = enum { none, shell, sftp };

        const Channel = struct {
            active: bool = false,
            kind: ChannelKind = .none,
            local_id: u32 = 0,
            remote_id: u32 = 0,
            remote_window: u32 = 0,
            remote_maxpkt: u32 = 16384,
            consumed_window: u32 = 0,
            open_confirmed: bool = false,
            close_sent: bool = false,
            socket_fd: Fd = -1,
        };

        const Listener = struct {
            used: bool = false,
            fd: Fd = -1,
            port: u16 = 0,
            bind_addr: [64]u8 = undefined,
            bind_len: usize = 0,
        };

        const SftpHandle = struct {
            used: bool = false,
            fd: Fd = -1,
            is_dir: bool = false,
            path: [128]u8 = undefined,
            path_len: usize = 0,
        };

        const PollAction = struct {
            kind: enum { main, shell, shell_in, fwd_socket, listener },
            ch_local_id: u32 = 0,
            listener_idx: usize = 0,
        };

        sock: Fd = undefined,
        password: []const u8 = "",

        // Transport buffering.
        in_buf: [4096]u8 = undefined,
        in_start: usize = 0,
        in_end: usize = 0,

        rx_pkt: [pkt_buf_size]u8 = undefined,
        tx_pkt: [pkt_buf_size]u8 = undefined,
        chan_pkt_buf: [max_channel_payload + 32]u8 = undefined,
        rx_payload_start: usize = 0,
        rx_payload_len: usize = 0,

        // Identification / KEX state.
        client_banner: [256]u8 = undefined,
        client_banner_len: usize = 0,
        i_c: [2048]u8 = undefined,
        i_c_len: usize = 0,
        i_s: [2048]u8 = undefined,
        i_s_len: usize = 0,
        shared_raw: [32]u8 = undefined,
        exchange_hash: [32]u8 = undefined,
        session_id: [32]u8 = undefined,
        have_session_id: bool = false,

        send_seq: u32 = 0,
        recv_seq: u32 = 0,
        send_enc: bool = false,
        recv_enc: bool = false,
        send_ctr: AesCtr = undefined,
        recv_ctr: AesCtr = undefined,
        mac_s2c: [32]u8 = undefined,
        mac_c2s: [32]u8 = undefined,
        pending_send_ctr: AesCtr = undefined,
        pending_recv_ctr: AesCtr = undefined,
        pending_mac_s2c: [32]u8 = undefined,
        pending_mac_c2s: [32]u8 = undefined,
        rng_state: u64 = 0x243f6a8885a308d3,
        random_counter: u64 = 0,
        bytes_since_kex: u64 = 0,

        // Payloads that arrived while a synchronous kex was in progress.
        defer_buf: [max_defer_bytes]u8 = undefined,
        defer_len: usize = 0,

        // Authentication.
        authed: bool = false,
        auth_failures: u8 = 0,
        peer_disconnected: bool = false,

        // Channels.
        channels: [max_channels]Channel = @splat(.{}),
        next_local_id: u32 = 0,
        session_chan_idx: ?usize = null,
        session_sub: SessionSub = .none,
        session_started: bool = false,
        session_finish_sent: bool = false,
        sftp_eof: bool = false,
        session_pty: bool = false,
        session_cols: u32 = 80,
        session_rows: u32 = 24,
        shell: Sys.Shell = undefined,
        shell_started: bool = false,
        shell_done: bool = false,
        shell_exit_status: u32 = 0,
        pty_prev_cr: bool = false,

        // Shell output queue (session channel).
        shell_out: [8192]u8 = undefined,
        shell_out_off: usize = 0,
        shell_out_end: usize = 0,

        // Buffered shell stdin.  Data is accepted up to the advertised
        // channel window and drained into the PTY/pipe without ever blocking
        // the SSH protocol loop; window adjustments are sent only after bytes
        // have actually been accepted by the kernel endpoint.
        shell_in: [shell_in_cap]u8 = undefined,
        shell_in_off: usize = 0,
        shell_in_end: usize = 0,
        shell_eof_pending: bool = false,
        shell_eof_sent: bool = false,

        // Remote port forwarding listeners.
        listeners: [max_listeners]Listener = @splat(.{}),

        // SFTP state and buffers (single session).
        sftp_initialized: bool = false,
        sftp_in_buf: [sftp_in_cap]u8 = undefined,
        sftp_in_off: usize = 0,
        sftp_in_end: usize = 0,
        sftp_out_buf: [sftp_out_cap]u8 = undefined,
        sftp_out_off: usize = 0,
        sftp_out_end: usize = 0,
        sftp_resp: [max_sftp_response]u8 = undefined,
        sftp_io: [max_sftp_read]u8 = undefined,
        sftp_handles: [max_sftp_handles]SftpHandle = @splat(.{}),
        path_buf1: [128]u8 = undefined,
        path_buf2: [128]u8 = undefined,
        long_buf: [192]u8 = undefined,
        dir_name_buf: [16]u8 = undefined,
        dir_de: [16]u8 = undefined,

        // -------------------------------------------------------------------
        // Socket / packet helpers
        // -------------------------------------------------------------------

        fn nextRandByte(self: *Self) u8 {
            var x = self.rng_state;
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            self.rng_state = x;
            return @truncate((x *% 0x2545F4914F6CDD1D) >> 56);
        }

        fn readByte(self: *Self) !u8 {
            if (self.in_start == self.in_end) {
                const n = Sys.readSome(self.sock, self.in_buf[0..]) catch return Error.Io;
                if (n == 0) return Error.Eof;
                self.in_start = 0;
                self.in_end = n;
            }
            const b = self.in_buf[self.in_start];
            self.in_start += 1;
            return b;
        }

        fn readExact(self: *Self, dst: []u8) !void {
            var done: usize = 0;
            while (done < dst.len) {
                if (self.in_start < self.in_end) {
                    const n = @min(dst.len - done, self.in_end - self.in_start);
                    @memcpy(dst[done .. done + n], self.in_buf[self.in_start .. self.in_start + n]);
                    self.in_start += n;
                    done += n;
                } else {
                    const n = Sys.readSome(self.sock, dst[done..]) catch return Error.Io;
                    if (n == 0) return Error.Eof;
                    done += n;
                }
            }
        }

        fn sendAll(self: *Self, data: []const u8) !void {
            Sys.writeAll(self.sock, data) catch return Error.Io;
        }

        fn sendPacket(self: *Self, payload: []const u8) !void {
            if (payload.len > max_payload) return Error.TooBig;
            const block: usize = if (self.send_enc) 16 else 8;
            var pad: usize = block - ((4 + 1 + payload.len) % block);
            if (pad < 4) pad += block;
            const plen = 1 + payload.len + pad;
            const total = 4 + plen;
            if (total + 32 > self.tx_pkt.len) return Error.TooBig;

            wr32be(self.tx_pkt[0..4], @intCast(plen));
            self.tx_pkt[4] = @intCast(pad);
            @memcpy(self.tx_pkt[5 .. 5 + payload.len], payload);
            for (self.tx_pkt[5 + payload.len .. total]) |*b| b.* = self.nextRandByte();

            var send_total = total;
            if (self.send_enc) {
                var mac: [32]u8 = undefined;
                var seqbuf: [4]u8 = undefined;
                wr32be(&seqbuf, self.send_seq);
                var h = HmacSha256.init(&self.mac_s2c);
                h.update(&seqbuf);
                h.update(self.tx_pkt[0..total]);
                h.final(&mac);
                self.send_ctr.xor(self.tx_pkt[0..total]);
                @memcpy(self.tx_pkt[total .. total + 32], &mac);
                send_total += 32;
            }
            try self.sendAll(self.tx_pkt[0..send_total]);
            self.send_seq +%= 1;
            self.bytes_since_kex +|= send_total;
        }

        fn recvPacket(self: *Self) ![]const u8 {
            try self.readExact(self.rx_pkt[0..4]);
            if (self.recv_enc) self.recv_ctr.xor(self.rx_pkt[0..4]);
            const plen: usize = rd32be(self.rx_pkt[0..4]);
            if (plen < 5 or 4 + plen + 32 > self.rx_pkt.len) return Error.Malformed;
            try self.readExact(self.rx_pkt[4 .. 4 + plen]);
            if (self.recv_enc) {
                self.recv_ctr.xor(self.rx_pkt[4 .. 4 + plen]);
                var mac: [32]u8 = undefined;
                try self.readExact(&mac);
                var expected: [32]u8 = undefined;
                var seqbuf: [4]u8 = undefined;
                wr32be(&seqbuf, self.recv_seq);
                var h = HmacSha256.init(&self.mac_c2s);
                h.update(&seqbuf);
                h.update(self.rx_pkt[0 .. 4 + plen]);
                h.final(&expected);
                if (!timingSafeEql(&mac, &expected)) return Error.Malformed;
            }
            self.recv_seq +%= 1;
            self.bytes_since_kex +|= 4 + plen + (if (self.recv_enc) @as(usize, 32) else 0);

            const pad: usize = self.rx_pkt[4];
            if (pad < 4 or 1 + pad > plen) return Error.Malformed;
            self.rx_payload_start = 5;
            self.rx_payload_len = plen - 1 - pad;
            return self.rx_pkt[5 .. 5 + self.rx_payload_len];
        }

        fn deferPayload(self: *Self, payload: []const u8) !void {
            if (self.defer_len + 4 + payload.len > self.defer_buf.len) return Error.TooBig;
            wr32be(self.defer_buf[self.defer_len..][0..4], @intCast(payload.len));
            @memcpy(self.defer_buf[self.defer_len + 4 ..][0..payload.len], payload);
            self.defer_len += 4 + payload.len;
        }

        // -------------------------------------------------------------------
        // Key exchange (initial and rekey)
        // -------------------------------------------------------------------

        fn readClientBanner(self: *Self) !void {
            var attempts: usize = 0;
            while (attempts < 4) : (attempts += 1) {
                var len: usize = 0;
                var overflow = false;
                while (true) {
                    const b = try self.readByte();
                    if (b == '\n') break;
                    if (b == '\r') continue;
                    if (len < 255) self.client_banner[len] = b else overflow = true;
                    len += 1;
                    if (len > 2048) return Error.Protocol;
                }
                if (overflow) return Error.Protocol;
                if (len >= 8 and std.mem.startsWith(u8, self.client_banner[0..len], "SSH-2.0-")) {
                    self.client_banner_len = len;
                    return;
                }
            }
            return Error.Protocol;
        }

        fn buildServerKexinit(self: *Self) ![]const u8 {
            var cookie: [16]u8 = undefined;
            for (&cookie) |*b| b.* = self.nextRandByte();
            var b = Builder.init(self.i_s[0..]);
            try b.putByte(msg_kexinit);
            try b.putRaw(&cookie);
            try b.putString("curve25519-sha256,curve25519-sha256@libssh.org");
            try b.putString("ssh-ed25519");
            try b.putString("aes128-ctr");
            try b.putString("aes128-ctr");
            try b.putString("hmac-sha2-256");
            try b.putString("hmac-sha2-256");
            try b.putString("none");
            try b.putString("none");
            try b.putString("");
            try b.putString("");
            try b.putBool(false);
            try b.putU32(0);
            self.i_s_len = b.len;
            return self.i_s[0..self.i_s_len];
        }

        fn checkClientKexinit(self: *Self) !void {
            var r = Reader.init(self.i_c[0..self.i_c_len]);
            if (try r.getByte() != msg_kexinit) return Error.Protocol;
            var i: usize = 0;
            while (i < 16) : (i += 1) _ = try r.getByte();
            const kex = try r.getString();
            const hostkey = try r.getString();
            const enc_c2s = try r.getString();
            const enc_s2c = try r.getString();
            const mac_c2s = try r.getString();
            const mac_s2c = try r.getString();
            const comp_c2s = try r.getString();
            const comp_s2c = try r.getString();
            _ = try r.getString();
            _ = try r.getString();
            const follows = try r.getBool();
            _ = try r.getU32();

            if (!nameListHas(kex, "curve25519-sha256") and
                !nameListHas(kex, "curve25519-sha256@libssh.org")) return Error.NoCommonAlgorithm;
            if (!nameListHas(hostkey, "ssh-ed25519")) return Error.NoCommonAlgorithm;
            if (!nameListHas(enc_c2s, "aes128-ctr") or !nameListHas(enc_s2c, "aes128-ctr")) return Error.NoCommonAlgorithm;
            if (!nameListHas(mac_c2s, "hmac-sha2-256") or !nameListHas(mac_s2c, "hmac-sha2-256")) return Error.NoCommonAlgorithm;
            if (!nameListHas(comp_c2s, "none") or !nameListHas(comp_s2c, "none")) return Error.NoCommonAlgorithm;
            if (follows) return Error.NoCommonAlgorithm;
        }

        fn computeExchangeHash(self: *Self, k_s: []const u8, q_c: [32]u8, q_s: [32]u8) [32]u8 {
            var h = Sha256.init(.{});
            hashPutString(&h, self.client_banner[0..self.client_banner_len]);
            hashPutString(&h, server_banner);
            hashPutString(&h, self.i_c[0..self.i_c_len]);
            hashPutString(&h, self.i_s[0..self.i_s_len]);
            hashPutString(&h, k_s);
            hashPutString(&h, &q_c);
            hashPutString(&h, &q_s);
            hashPutMpint(&h, &self.shared_raw);
            var out: [32]u8 = undefined;
            h.final(&out);
            return out;
        }

        fn derivePendingKeys(self: *Self) void {
            var iv_c2s: [16]u8 = undefined;
            var iv_s2c: [16]u8 = undefined;
            var key_c2s: [16]u8 = undefined;
            var key_s2c: [16]u8 = undefined;
            deriveKey(&self.shared_raw, self.exchange_hash, 'A', self.session_id, &iv_c2s);
            deriveKey(&self.shared_raw, self.exchange_hash, 'B', self.session_id, &iv_s2c);
            deriveKey(&self.shared_raw, self.exchange_hash, 'C', self.session_id, &key_c2s);
            deriveKey(&self.shared_raw, self.exchange_hash, 'D', self.session_id, &key_s2c);
            deriveKey(&self.shared_raw, self.exchange_hash, 'E', self.session_id, &self.pending_mac_c2s);
            deriveKey(&self.shared_raw, self.exchange_hash, 'F', self.session_id, &self.pending_mac_s2c);
            self.pending_recv_ctr = AesCtr.init(key_c2s, iv_c2s);
            self.pending_send_ctr = AesCtr.init(key_s2c, iv_s2c);
        }

        /// Receive packets until the wanted KEX message arrives.  Non-KEX
        /// payloads (possible in-flight data during a server-initiated rekey)
        /// are preserved in defer_buf and handled after NEWKEYS.
        fn recvKexMessage(self: *Self, wanted_kind: u8) ![]const u8 {
            while (true) {
                const payload = try self.recvPacket();
                if (payload.len == 0) return Error.Malformed;
                const kind = payload[0];
                if (kind == wanted_kind) return payload;
                if (kind == msg_disconnect) {
                    self.peer_disconnected = true;
                    return Error.Disconnected;
                }
                if (kind == msg_ignore or kind == msg_debug) continue;
                if (kind == msg_kexinit or kind == msg_kex_ecdh_init or kind == msg_newkeys or
                    kind == msg_kex_ecdh_reply)
                {
                    return Error.Protocol;
                }
                try self.deferPayload(payload);
            }
        }

        /// Complete one key exchange (initial handshake or rekey).
        /// If `client_kexinit` is non-null the client started this exchange;
        /// otherwise the server sends KEXINIT first (initial handshake or
        /// server-initiated rekey).
        fn runKex(self: *Self, client_kexinit: ?[]const u8, initial: bool) !void {
            if (client_kexinit) |cip| {
                if (cip.len > self.i_c.len) return Error.TooBig;
                @memcpy(self.i_c[0..cip.len], cip);
                self.i_c_len = cip.len;
                try self.checkClientKexinit();
                const our = try self.buildServerKexinit();
                try self.sendPacket(our);
            } else {
                const our = try self.buildServerKexinit();
                try self.sendPacket(our);
                const cip = try self.recvKexMessage(msg_kexinit);
                if (cip.len > self.i_c.len) return Error.TooBig;
                @memcpy(self.i_c[0..cip.len], cip);
                self.i_c_len = cip.len;
                try self.checkClientKexinit();
            }

            const init_pkt = try self.recvKexMessage(msg_kex_ecdh_init);
            var ir = Reader.init(init_pkt[1..]);
            const q_c_slice = try ir.getString();
            if (q_c_slice.len != 32) return Error.Protocol;
            var q_c: [32]u8 = undefined;
            @memcpy(&q_c, q_c_slice);

            const sys_seed = Sys.randomSeed();
            var seed_hash = Sha256.init(.{});
            seed_hash.update(&sys_seed);
            seed_hash.update(&randomSalt());
            self.random_counter +%= 1;
            var ctrbuf: [8]u8 = undefined;
            std.mem.writeInt(u64, &ctrbuf, self.random_counter, .little);
            seed_hash.update(&ctrbuf);
            var eph_seed: [32]u8 = undefined;
            seed_hash.final(&eph_seed);

            const eph = X25519.KeyPair.generateDeterministic(eph_seed) catch return Error.Protocol;
            self.shared_raw = X25519.scalarmult(eph.secret_key, q_c) catch return Error.Protocol;

            const host_kp = Ed25519.KeyPair.generateDeterministic(HOST_KEY_SEED) catch return Error.Protocol;
            const host_pub: [32]u8 = host_kp.public_key.toBytes();

            var ks_buf: [128]u8 = undefined;
            var kb = Builder.init(&ks_buf);
            try kb.putString("ssh-ed25519");
            try kb.putString(&host_pub);
            const k_s = kb.slice();

            self.exchange_hash = self.computeExchangeHash(k_s, q_c, eph.public_key);
            if (!self.have_session_id) {
                self.session_id = self.exchange_hash;
                self.have_session_id = true;
            }
            const sig = host_kp.sign(&self.exchange_hash, null) catch return Error.Protocol;
            const sig_bytes = sig.toBytes();

            var sig_blob_buf: [128]u8 = undefined;
            var sb = Builder.init(&sig_blob_buf);
            try sb.putString("ssh-ed25519");
            try sb.putString(&sig_bytes);

            var reply_buf: [512]u8 = undefined;
            var rb = Builder.init(&reply_buf);
            try rb.putByte(msg_kex_ecdh_reply);
            try rb.putString(k_s);
            try rb.putString(&eph.public_key);
            try rb.putString(sb.slice());
            try self.sendPacket(rb.slice());

            self.derivePendingKeys();

            // NEWKEYS is sent under the old keys, then the new send keys take
            // effect.  The peer's NEWKEYS is still received under the old keys.
            var nk = [_]u8{msg_newkeys};
            try self.sendPacket(&nk);
            self.send_ctr = self.pending_send_ctr;
            self.mac_s2c = self.pending_mac_s2c;
            self.send_enc = true;

            const client_nk = try self.recvKexMessage(msg_newkeys);
            if (client_nk.len != 1 or client_nk[0] != msg_newkeys) return Error.Protocol;
            self.recv_ctr = self.pending_recv_ctr;
            self.mac_c2s = self.pending_mac_c2s;
            self.recv_enc = true;
            self.bytes_since_kex = 0;
            if (!initial) {
                Sys.log("sshd: rekey complete (kex #{d}, tx_seq={d}, rx_seq={d})", .{
                    self.random_counter, self.send_seq, self.recv_seq,
                });
            }
        }

        // -------------------------------------------------------------------
        // Channel helpers
        // -------------------------------------------------------------------

        fn activeSessionIndex(self: *Self) ?usize {
            const idx = self.session_chan_idx orelse return null;
            if (idx >= self.channels.len or !self.channels[idx].active) return null;
            return idx;
        }

        fn sessionChannel(self: *Self) ?*Channel {
            const idx = self.activeSessionIndex() orelse return null;
            return &self.channels[idx];
        }

        fn findChannelByLocal(self: *Self, id: u32) ?usize {
            for (&self.channels, 0..) |*ch, i| {
                if (ch.active and ch.local_id == id) return i;
            }
            return null;
        }

        fn allocChannel(self: *Self, kind: ChannelKind) ?usize {
            for (&self.channels, 0..) |*ch, i| {
                if (!ch.active) {
                    ch.* = .{
                        .active = true,
                        .kind = kind,
                        .local_id = self.next_local_id,
                    };
                    self.next_local_id +%= 1;
                    return i;
                }
            }
            return null;
        }

        fn sendChannelOpenFailure(self: *Self, sender: u32, reason: u32, desc: []const u8) !void {
            var buf: [192]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_channel_open_failure);
            try b.putU32(sender);
            try b.putU32(reason);
            try b.putString(desc);
            try b.putString("");
            try self.sendPacket(b.slice());
        }

        fn sendChannelOpen(self: *Self, ch: *Channel, addr: []const u8, port: u16, origin_addr: []const u8, origin_port: u16) !void {
            var buf: [256]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_channel_open);
            try b.putString("forwarded-tcpip");
            try b.putU32(ch.local_id);
            try b.putU32(local_channel_window);
            try b.putU32(max_channel_payload);
            try b.putString(addr);
            try b.putU32(port);
            try b.putString(origin_addr);
            try b.putU32(origin_port);
            try self.sendPacket(b.slice());
        }

        fn sendChannelReplyFor(self: *Self, ch: *Channel, ok: bool) !void {
            var buf: [8]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(if (ok) msg_channel_success else msg_channel_failure);
            try b.putU32(ch.remote_id);
            try self.sendPacket(b.slice());
        }

        fn sendChannelRequestStatus(self: *Self, ch: *Channel, kind: u8, code: u32) !void {
            var buf: [32]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(kind);
            try b.putU32(ch.remote_id);
            try b.putString("exit-status");
            try b.putBool(false);
            try b.putU32(code);
            try self.sendPacket(b.slice());
        }

        fn sendChannelEof(self: *Self, ch: *Channel) !void {
            if (ch.close_sent) return;
            var buf: [8]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_channel_eof);
            try b.putU32(ch.remote_id);
            try self.sendPacket(b.slice());
        }

        fn sendChannelClose(self: *Self, ch: *Channel) !void {
            if (ch.close_sent) return;
            ch.close_sent = true;
            var buf: [8]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_channel_close);
            try b.putU32(ch.remote_id);
            try self.sendPacket(b.slice());
        }

        fn sendWindowAdjustFor(self: *Self, ch: *Channel, bytes: u32) !void {
            var buf: [12]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_channel_window_adjust);
            try b.putU32(ch.remote_id);
            try b.putU32(bytes);
            try self.sendPacket(b.slice());
        }

        fn noteChannelConsumed(self: *Self, idx: usize, bytes: u32) !void {
            const ch = &self.channels[idx];
            if (!ch.active or bytes == 0) return;
            ch.consumed_window +|= bytes;
            if (ch.consumed_window >= window_adjust_threshold and ch.open_confirmed) {
                const adj = ch.consumed_window;
                ch.consumed_window = 0;
                try self.sendWindowAdjustFor(ch, adj);
            }
        }

        fn sendChannelDataFull(self: *Self, ch: *Channel, data: []const u8) !void {
            const maxp = if (ch.remote_maxpkt == 0) 8192 else ch.remote_maxpkt;
            var off: usize = 0;
            while (off < data.len) {
                const n: usize = @min(data.len - off, @min(@as(usize, ch.remote_window), @as(usize, maxp)));
                if (n == 0) return Error.TooBig; // caller must have checked window
                var b = Builder.init(&self.chan_pkt_buf);
                try b.putByte(msg_channel_data);
                try b.putU32(ch.remote_id);
                try b.putString(data[off .. off + n]);
                try self.sendPacket(b.slice());
                ch.remote_window -= @intCast(n);
                off += n;
            }
        }

        /// Send a channel data packet only if the complete `data` fits in the
        /// peer window and one packet; returns true when sent.
        fn sendChannelDataOne(self: *Self, ch: *Channel, data: []const u8) !bool {
            if (data.len == 0) return true;
            const maxp = if (ch.remote_maxpkt == 0) 8192 else ch.remote_maxpkt;
            if (data.len > ch.remote_window or data.len > maxp) return false;
            var b = Builder.init(&self.chan_pkt_buf);
            try b.putByte(msg_channel_data);
            try b.putU32(ch.remote_id);
            try b.putString(data);
            try self.sendPacket(b.slice());
            ch.remote_window -= @intCast(data.len);
            return true;
        }

        // -------------------------------------------------------------------
        // Session / shell
        // -------------------------------------------------------------------

        fn cleanupSftp(self: *Self) void {
            for (&self.sftp_handles) |*h| {
                if (h.used) {
                    Sys.fileClose(h.fd);
                    h.used = false;
                    h.fd = -1;
                }
            }
            self.sftp_initialized = false;
            self.sftp_in_off = 0;
            self.sftp_in_end = 0;
            self.sftp_out_off = 0;
            self.sftp_out_end = 0;
            self.sftp_eof = false;
        }

        fn cleanupSession(self: *Self) void {
            if (self.shell_started) {
                if (!self.shell_done) Sys.shellKill(&self.shell);
                Sys.shellClose(&self.shell);
                self.shell_started = false;
                self.shell_done = false;
            }
            self.cleanupSftp();
            self.session_sub = .none;
            self.session_started = false;
            self.session_finish_sent = false;
            self.shell_out_off = 0;
            self.shell_out_end = 0;
            self.shell_in_off = 0;
            self.shell_in_end = 0;
            self.shell_eof_pending = false;
            self.shell_eof_sent = false;
            self.session_pty = false;
            self.session_cols = 80;
            self.session_rows = 24;
            self.pty_prev_cr = false;
        }

        fn freeChannel(self: *Self, idx: usize) void {
            if (idx >= self.channels.len) return;
            const ch = &self.channels[idx];
            if (!ch.active) return;
            if (self.session_chan_idx != null and self.session_chan_idx.? == idx) {
                self.cleanupSession();
                self.session_chan_idx = null;
            }
            if (ch.socket_fd >= 0) {
                Sys.tcpClose(ch.socket_fd);
                ch.socket_fd = -1;
            }
            ch.* = .{};
        }

        fn startSessionShell(self: *Self, cmd: ?[]const u8) !void {
            if (self.session_started) return Error.Protocol;
            self.shell = Sys.spawnShell(cmd, self.session_pty, self.session_cols, self.session_rows) catch {
                return Error.SpawnFailed;
            };
            self.shell_started = true;
            self.shell_done = false;
            self.shell_exit_status = 0;
            self.session_started = true;
            self.session_sub = .shell;
            self.session_finish_sent = false;
            self.shell_out_off = 0;
            self.shell_out_end = 0;
            self.shell_in_off = 0;
            self.shell_in_end = 0;
            self.shell_eof_pending = false;
            self.shell_eof_sent = false;
            self.pty_prev_cr = false;
        }

        fn startSessionSftp(self: *Self) !void {
            if (self.session_started) return Error.Protocol;
            self.cleanupSftp();
            self.session_started = true;
            self.session_sub = .sftp;
            self.session_finish_sent = false;
            self.sftp_eof = false;
        }

        fn flushShellOutput(self: *Self) !void {
            const idx = self.activeSessionIndex() orelse return;
            const ch = &self.channels[idx];
            const maxp = if (ch.remote_maxpkt == 0) 8192 else ch.remote_maxpkt;
            while (self.shell_out_off < self.shell_out_end and ch.remote_window > 0) {
                const remain = self.shell_out_end - self.shell_out_off;
                const n: usize = @min(remain, @min(@as(usize, ch.remote_window), @as(usize, maxp)));
                if (n == 0) break;
                try self.sendChannelDataFull(ch, self.shell_out[self.shell_out_off .. self.shell_out_off + n]);
                self.shell_out_off += n;
            }
            if (self.shell_out_off == self.shell_out_end) {
                self.shell_out_off = 0;
                self.shell_out_end = 0;
            }
            if (self.shell_done and self.shell_out_off == self.shell_out_end and !self.session_finish_sent) {
                try self.sendChannelEof(ch);
                try self.sendChannelRequestStatus(ch, msg_channel_request, self.shell_exit_status);
                try self.sendChannelClose(ch);
                self.session_finish_sent = true;
            }
        }

        fn compactSftpOut(self: *Self) void {
            if (self.sftp_out_off == 0) return;
            if (self.sftp_out_off == self.sftp_out_end) {
                self.sftp_out_off = 0;
                self.sftp_out_end = 0;
                return;
            }
            const remain = self.sftp_out_end - self.sftp_out_off;
            std.mem.copyForwards(u8, self.sftp_out_buf[0..remain], self.sftp_out_buf[self.sftp_out_off..self.sftp_out_end]);
            self.sftp_out_off = 0;
            self.sftp_out_end = remain;
        }

        fn sftpOutRoom(self: *Self, need: usize) bool {
            if (self.sftp_out_off > 0) self.compactSftpOut();
            return self.sftp_out_buf.len - self.sftp_out_end >= need;
        }

        fn flushSftpOutput(self: *Self) !void {
            const idx = self.activeSessionIndex() orelse return;
            const ch = &self.channels[idx];
            if (!ch.open_confirmed) return;
            const maxp = if (ch.remote_maxpkt == 0) 8192 else ch.remote_maxpkt;
            while (self.sftp_out_off < self.sftp_out_end and ch.remote_window > 0) {
                const remain = self.sftp_out_end - self.sftp_out_off;
                const n: usize = @min(remain, @min(@as(usize, ch.remote_window), @as(usize, maxp)));
                if (n == 0) break;
                try self.sendChannelDataFull(ch, self.sftp_out_buf[self.sftp_out_off .. self.sftp_out_off + n]);
                self.sftp_out_off += n;
            }
            if (self.sftp_out_off == self.sftp_out_end) {
                self.sftp_out_off = 0;
                self.sftp_out_end = 0;
            }
        }

        fn flushSessionOutput(self: *Self) !void {
            switch (self.session_sub) {
                .shell => try self.flushShellOutput(),
                .sftp => {
                    try self.flushSftpOutput();
                    try self.maybeFinishSftp();
                },
                .none => {},
            }
        }

        fn maybeFinishSftp(self: *Self) !void {
            if (self.session_sub != .sftp or !self.sftp_eof or self.session_finish_sent) return;
            const idx = self.activeSessionIndex() orelse return;
            if (self.sftp_in_off != self.sftp_in_end) return;
            if (self.sftp_out_off != self.sftp_out_end) return;
            const ch = &self.channels[idx];
            if (!ch.open_confirmed) return;
            self.session_finish_sent = true;
            try self.sendChannelEof(ch);
            try self.sendChannelRequestStatus(ch, msg_channel_request, 0);
            try self.sendChannelClose(ch);
        }

        fn compactShellIn(self: *Self) void {
            if (self.shell_in_off == 0)
                return;
            if (self.shell_in_off == self.shell_in_end) {
                self.shell_in_off = 0;
                self.shell_in_end = 0;
                return;
            }
            const remain = self.shell_in_end - self.shell_in_off;
            std.mem.copyForwards(u8, self.shell_in[0..remain], self.shell_in[self.shell_in_off..self.shell_in_end]);
            self.shell_in_off = 0;
            self.shell_in_end = remain;
        }

        /// Drain as much buffered stdin as the PTY/pipe accepts without
        /// blocking.  Only bytes accepted by the kernel count against the SSH
        /// channel window, so a slow/non-reading program cannot deadlock the
        /// protocol loop or let a peer overflow the queue.
        fn flushShellInput(self: *Self, idx: usize) !void {
            if (!self.shell_started or self.shell_done)
                return;
            while (self.shell_in_off < self.shell_in_end) {
                const slice = self.shell_in[self.shell_in_off..self.shell_in_end];
                const n = Sys.shellWriteSome(&self.shell, slice) catch break;
                if (n == 0)
                    break;
                self.shell_in_off += n;
                try self.noteChannelConsumed(idx, @intCast(n));
            }
            if (self.shell_in_off == self.shell_in_end) {
                self.shell_in_off = 0;
                self.shell_in_end = 0;
            }
            if (self.shell_in_off == self.shell_in_end and self.shell_eof_pending and !self.shell_eof_sent) {
                if (self.session_pty) {
                    const eof = [_]u8{0x04};
                    const n = Sys.shellWriteSome(&self.shell, &eof) catch 0;
                    if (n == 1)
                        self.shell_eof_sent = true;
                } else {
                    Sys.shellEof(&self.shell);
                    self.shell_eof_sent = true;
                }
            }
        }

        fn sessionInput(self: *Self, idx: usize, data: []const u8) !void {
            switch (self.session_sub) {
                .none => {
                    // Not started yet: ignore bytes (or client typed ahead).
                },
                .shell => {
                    if (!self.shell_started)
                        return;
                    if (self.shell_in_off > 0)
                        self.compactShellIn();
                    if (data.len > shell_in_cap - self.shell_in_end)
                        return Error.Protocol;
                    @memcpy(self.shell_in[self.shell_in_end..][0..data.len], data);
                    self.shell_in_end += data.len;
                    try self.flushShellInput(idx);
                },
                .sftp => {
                    try self.sftpInput(idx, data);
                },
            }
        }

        // -------------------------------------------------------------------
        // SFTP helpers
        // -------------------------------------------------------------------

        fn sftpStatus(self: *Self, id: u32, code: u32, msg: []const u8) !void {
            var b = Builder.init(self.sftp_resp[0..]);
            b.len = 4;
            try b.putByte(fxp_status);
            try b.putU32(id);
            try b.putU32(code);
            try b.putString(msg);
            try b.putString("");
            wr32be(self.sftp_resp[0..4], @intCast(b.len - 4));
            try self.sftpQueue(b.slice());
        }

        fn sftpQueue(self: *Self, data: []const u8) !void {
            if (!self.sftpOutRoom(data.len)) return Error.TooBig;
            @memcpy(self.sftp_out_buf[self.sftp_out_end..][0..data.len], data);
            self.sftp_out_end += data.len;
        }

        fn appendAttrs(self: *Self, b: *Builder, st: FileStat) !void {
            _ = self;
            try b.putU32(0x0f);
            try b.putU32(@intCast(st.size >> 32));
            try b.putU32(@truncate(st.size));
            try b.putU32(0);
            try b.putU32(0);
            const mode: u32 = if (st.is_dir) 0o040755 else 0o100644;
            try b.putU32(mode);
            try b.putU32(0);
            try b.putU32(0);
        }

        fn defaultStat(is_dir: bool, size: u64) FileStat {
            return .{ .is_dir = is_dir, .is_reg = !is_dir, .size = size };
        }

        /// Normalize a SFTP path against the session root "/".  Rejects NUL
        /// bytes and paths longer than Vela's 127-byte path limit.
        fn resolvePath(raw: []const u8, out: *[128]u8) ?[]const u8 {
            if (std.mem.indexOfScalar(u8, raw, 0) != null) return null;
            var olen: usize = 0;
            out[0] = '/';
            olen = 1;
            var i: usize = 0;
            while (i < raw.len) {
                while (i < raw.len and raw[i] == '/') i += 1;
                if (i >= raw.len) break;
                const start = i;
                while (i < raw.len and raw[i] != '/') i += 1;
                const seg = raw[start..i];
                if (seg.len == 1 and seg[0] == '.') continue;
                if (seg.len == 2 and seg[0] == '.' and seg[1] == '.') {
                    if (olen > 1) {
                        if (olen > 1) olen -= 1;
                        while (olen > 1 and out[olen - 1] != '/') olen -= 1;
                        if (olen > 1) olen -= 1;
                    }
                    continue;
                }
                if (olen > 1) {
                    if (olen + 1 >= out.len) return null;
                    out[olen] = '/';
                    olen += 1;
                }
                if (olen + seg.len >= out.len) return null;
                @memcpy(out[olen .. olen + seg.len], seg);
                olen += seg.len;
            }
            if (olen == 0) {
                out[0] = '/';
                olen = 1;
            }
            out[olen] = 0;
            return out[0..olen];
        }

        fn sftpReadString(r: *Reader) ![]const u8 {
            return try r.getString();
        }

        fn sftpBegin(self: *Self, typ: u8, id: u32) !Builder {
            var b = Builder.init(self.sftp_resp[0..]);
            b.len = 4;
            try b.putByte(typ);
            if (typ != fxp_version) try b.putU32(id);
            return b;
        }

        fn sftpFinish(self: *Self, b: *Builder) !void {
            wr32be(self.sftp_resp[0..4], @intCast(b.len - 4));
            try self.sftpQueue(b.slice());
        }

        fn sftpHandleGet(self: *Self, hstr: []const u8) ?*SftpHandle {
            if (hstr.len != 4) return null;
            const id = rd32be(hstr[0..4]);
            if (id == 0 or id > self.sftp_handles.len) return null;
            const h = &self.sftp_handles[id - 1];
            if (!h.used) return null;
            return h;
        }

        fn sftpHandleAlloc(self: *Self, fd: Fd, is_dir: bool, path: []const u8) ?u32 {
            if (path.len > max_path_len) return null;
            for (&self.sftp_handles, 0..) |*h, i| {
                if (!h.used) {
                    h.* = .{
                        .used = true,
                        .fd = fd,
                        .is_dir = is_dir,
                        .path_len = path.len,
                    };
                    @memcpy(h.path[0..path.len], path);
                    return @intCast(i + 1);
                }
            }
            return null;
        }

        fn statPath(self: *Self, path: []const u8) FileStat {
            _ = self;
            return Sys.fileStat(path) catch FileStat{ .is_dir = false, .is_reg = true, .size = 0, .ino = 0, .nlink = 0 };
        }

        fn buildNameEntry(self: *Self, b: *Builder, name: []const u8, st: FileStat) !void {
            try b.putString(name);
            // longname: simple ls -l style, ASCII only.
            const mode_str: []const u8 = if (st.is_dir) "drwxr-xr-x" else "-rw-r--r--";
            if (std.fmt.bufPrint(&self.long_buf, "{s}    1 root     root {d: >10} Jan  1 00:00 {s}", .{ mode_str, st.size, name })) |long| {
                try b.putString(long);
            } else |_| {
                try b.putString(name);
            }
            try self.appendAttrs(b, st);
        }

        fn sftpHandleRequest(self: *Self, typ: u8, body: []const u8) !void {
            var r = Reader.init(body);
            switch (typ) {
                fxp_init => {
                    const ver = r.getU32() catch return Error.Malformed;
                    _ = ver;
                    var b = Builder.init(self.sftp_resp[0..]);
                    b.len = 4;
                    try b.putByte(fxp_version);
                    try b.putU32(3);
                    try self.sftpFinish(&b);
                    self.sftp_initialized = true;
                },
                fxp_realpath => {
                    const id = try r.getU32();
                    const raw = try r.getString();
                    const resolved = resolvePath(raw, &self.path_buf1) orelse {
                        try self.sftpStatus(id, fx_failure, "invalid path");
                        return;
                    };
                    var b = try self.sftpBegin(fxp_name, id);
                    try b.putU32(1);
                    try b.putString(resolved);
                    try b.putString(resolved);
                    try self.appendAttrs(&b, self.statPath(resolved));
                    try self.sftpFinish(&b);
                },
                fxp_stat, fxp_lstat => {
                    const id = try r.getU32();
                    const raw = try r.getString();
                    const path = resolvePath(raw, &self.path_buf1) orelse {
                        try self.sftpStatus(id, fx_failure, "invalid path");
                        return;
                    };
                    const st = Sys.fileStat(path) catch {
                        try self.sftpStatus(id, fx_no_such_file, "no such file");
                        return;
                    };
                    var b = try self.sftpBegin(fxp_attrs, id);
                    try self.appendAttrs(&b, st);
                    try self.sftpFinish(&b);
                },
                fxp_fstat => {
                    const id = try r.getU32();
                    const hstr = try r.getString();
                    const h = self.sftpHandleGet(hstr) orelse {
                        try self.sftpStatus(id, fx_failure, "bad handle");
                        return;
                    };
                    const st = Sys.fileFstat(h.fd) catch {
                        try self.sftpStatus(id, fx_failure, "fstat failed");
                        return;
                    };
                    var b = try self.sftpBegin(fxp_attrs, id);
                    try self.appendAttrs(&b, st);
                    try self.sftpFinish(&b);
                },
                fxp_open => {
                    const id = try r.getU32();
                    const raw = try r.getString();
                    const pflags = try r.getU32();
                    const path = resolvePath(raw, &self.path_buf1) orelse {
                        try self.sftpStatus(id, fx_failure, "invalid path");
                        return;
                    };
                    var flags: u32 = 0;
                    if (pflags & sftp_fxf_read != 0) flags |= file_open_read;
                    if ((pflags & sftp_fxf_write != 0) or (pflags & sftp_fxf_append != 0) or (pflags & sftp_fxf_creat != 0)) flags |= file_open_write;
                    if (pflags & sftp_fxf_creat != 0) flags |= file_open_create;
                    if (pflags & sftp_fxf_trunc != 0) flags |= file_open_trunc;
                    if (pflags & sftp_fxf_excl != 0) flags |= file_open_excl;
                    if (flags & file_open_read == 0 and flags & file_open_write == 0) flags |= file_open_read;
                    if ((pflags & sftp_fxf_excl != 0) and (pflags & sftp_fxf_creat != 0)) {
                        if (Sys.fileStat(path)) |_| {
                            try self.sftpStatus(id, fx_failure, "file exists");
                            return;
                        } else |_| {}
                    }
                    const fd = Sys.fileOpen(path, flags) catch {
                        try self.sftpStatus(id, fx_failure, "open failed");
                        return;
                    };
                    if (self.sftpHandleAlloc(fd, false, path)) |hid| {
                        var b = try self.sftpBegin(fxp_handle, id);
                        var hbytes: [4]u8 = undefined;
                        wr32be(&hbytes, hid);
                        try b.putString(&hbytes);
                        try self.sftpFinish(&b);
                    } else {
                        Sys.fileClose(fd);
                        try self.sftpStatus(id, fx_failure, "too many handles");
                    }
                },
                fxp_opendir => {
                    const id = try r.getU32();
                    const raw = try r.getString();
                    const path = resolvePath(raw, &self.path_buf1) orelse {
                        try self.sftpStatus(id, fx_failure, "invalid path");
                        return;
                    };
                    const fd = Sys.fileOpen(path, file_open_read) catch {
                        try self.sftpStatus(id, fx_no_such_file, "cannot open directory");
                        return;
                    };
                    const st = Sys.fileFstat(fd) catch {
                        Sys.fileClose(fd);
                        try self.sftpStatus(id, fx_failure, "fstat failed");
                        return;
                    };
                    if (!st.is_dir) {
                        Sys.fileClose(fd);
                        try self.sftpStatus(id, fx_failure, "not a directory");
                        return;
                    }
                    if (self.sftpHandleAlloc(fd, true, path)) |hid| {
                        var b = try self.sftpBegin(fxp_handle, id);
                        var hbytes: [4]u8 = undefined;
                        wr32be(&hbytes, hid);
                        try b.putString(&hbytes);
                        try self.sftpFinish(&b);
                    } else {
                        Sys.fileClose(fd);
                        try self.sftpStatus(id, fx_failure, "too many handles");
                    }
                },
                fxp_close => {
                    const id = try r.getU32();
                    const hstr = try r.getString();
                    const h = self.sftpHandleGet(hstr) orelse {
                        try self.sftpStatus(id, fx_failure, "bad handle");
                        return;
                    };
                    Sys.fileClose(h.fd);
                    h.used = false;
                    h.fd = -1;
                    try self.sftpStatus(id, fx_ok, "");
                },
                fxp_read => {
                    const id = try r.getU32();
                    const hstr = try r.getString();
                    const off_hi = try r.getU32();
                    const off_lo = try r.getU32();
                    const off: u64 = (@as(u64, off_hi) << 32) | off_lo;
                    const req_len = try r.getU32();
                    const h = self.sftpHandleGet(hstr) orelse {
                        try self.sftpStatus(id, fx_failure, "bad handle");
                        return;
                    };
                    if (h.is_dir) {
                        try self.sftpStatus(id, fx_failure, "is a directory");
                        return;
                    }
                    if (off > 0xffff_ffff) {
                        try self.sftpStatus(id, fx_failure, "offset too large");
                        return;
                    }
                    const n_req: usize = @min(@as(usize, req_len), max_sftp_read);
                    if (n_req == 0) {
                        var b = try self.sftpBegin(fxp_data, id);
                        try b.putString("");
                        try self.sftpFinish(&b);
                        return;
                    }
                    Sys.fileSeek(h.fd, off) catch {
                        try self.sftpStatus(id, fx_failure, "seek failed");
                        return;
                    };
                    const got = Sys.fileRead(h.fd, self.sftp_io[0..n_req]) catch {
                        try self.sftpStatus(id, fx_failure, "read failed");
                        return;
                    };
                    if (got == 0) {
                        // SFTP v3 signals EOF with SSH_FX_EOF, not an empty
                        // DATA response (OpenSSH clients otherwise retry).
                        try self.sftpStatus(id, fx_eof, "end of file");
                        return;
                    }
                    var b = try self.sftpBegin(fxp_data, id);
                    try b.putString(self.sftp_io[0..got]);
                    try self.sftpFinish(&b);
                },
                fxp_write => {
                    const id = try r.getU32();
                    const hstr = try r.getString();
                    const off_hi = try r.getU32();
                    const off_lo = try r.getU32();
                    const off: u64 = (@as(u64, off_hi) << 32) | off_lo;
                    const data = try r.getString();
                    const h = self.sftpHandleGet(hstr) orelse {
                        try self.sftpStatus(id, fx_failure, "bad handle");
                        return;
                    };
                    if (h.is_dir) {
                        try self.sftpStatus(id, fx_failure, "is a directory");
                        return;
                    }
                    if (off > 0xffff_ffff or @as(u64, off) + data.len > 0xffff_ffff) {
                        try self.sftpStatus(id, fx_failure, "offset too large");
                        return;
                    }
                    Sys.fileSeek(h.fd, off) catch {
                        try self.sftpStatus(id, fx_failure, "seek failed");
                        return;
                    };
                    Sys.fileWrite(h.fd, data) catch {
                        try self.sftpStatus(id, fx_failure, "write failed");
                        return;
                    };
                    try self.sftpStatus(id, fx_ok, "");
                },
                fxp_readdir => {
                    const id = try r.getU32();
                    const hstr = try r.getString();
                    const h = self.sftpHandleGet(hstr) orelse {
                        try self.sftpStatus(id, fx_failure, "bad handle");
                        return;
                    };
                    if (!h.is_dir) {
                        try self.sftpStatus(id, fx_failure, "not a directory");
                        return;
                    }
                    var entries: [12]struct { name: [16]u8, len: usize, st: FileStat } = undefined;
                    var entry_count: usize = 0;
                    while (entry_count < entries.len) {
                        const n = Sys.fileRead(h.fd, self.dir_de[0..]) catch break;
                        if (n < 16) break;
                        const inum = std.mem.readInt(u16, self.dir_de[0..2], .little);
                        if (inum == 0) continue;
                        var name_end: usize = 0;
                        while (name_end < 14 and self.dir_de[2 + name_end] != 0) name_end += 1;
                        const name_slice = self.dir_de[2 .. 2 + name_end];
                        if (name_end == 0 or std.mem.eql(u8, name_slice, ".") or std.mem.eql(u8, name_slice, "..")) continue;
                        entries[entry_count].len = name_end;
                        @memcpy(entries[entry_count].name[0..name_end], name_slice);
                        // Build full path for stat into the scratch path buffer.
                        var fl: usize = h.path_len;
                        if (fl + 2 + name_end >= self.path_buf2.len) {
                            entries[entry_count].st = defaultStat(false, 0);
                        } else {
                            @memcpy(self.path_buf2[0..h.path_len], h.path[0..h.path_len]);
                            if (fl == 0 or self.path_buf2[fl - 1] != '/') {
                                self.path_buf2[fl] = '/';
                                fl += 1;
                            }
                            @memcpy(self.path_buf2[fl .. fl + name_end], name_slice);
                            fl += name_end;
                            entries[entry_count].st = self.statPath(self.path_buf2[0..fl]);
                        }
                        entry_count += 1;
                    }
                    if (entry_count == 0) {
                        try self.sftpStatus(id, fx_eof, "end of directory");
                        return;
                    }
                    var b = try self.sftpBegin(fxp_name, id);
                    try b.putU32(@intCast(entry_count));
                    for (entries[0..entry_count]) |*e| {
                        try self.buildNameEntry(&b, e.name[0..e.len], e.st);
                    }
                    try self.sftpFinish(&b);
                },
                fxp_remove, fxp_mkdir, fxp_rmdir => {
                    const id = try r.getU32();
                    const raw = try r.getString();
                    const path = resolvePath(raw, &self.path_buf1) orelse {
                        try self.sftpStatus(id, fx_failure, "invalid path");
                        return;
                    };
                    if (typ == fxp_mkdir) {
                        Sys.fileMkdir(path) catch {
                            try self.sftpStatus(id, fx_failure, "mkdir failed");
                            return;
                        };
                    } else if (typ == fxp_rmdir) {
                        Sys.fileRmdir(path) catch {
                            try self.sftpStatus(id, fx_failure, "rmdir failed");
                            return;
                        };
                    } else {
                        Sys.fileUnlink(path) catch {
                            try self.sftpStatus(id, fx_failure, "remove failed");
                            return;
                        };
                    }
                    try self.sftpStatus(id, fx_ok, "");
                },
                fxp_rename => {
                    const id = try r.getU32();
                    const raw_old = try r.getString();
                    const raw_new = try r.getString();
                    const old_path = resolvePath(raw_old, &self.path_buf1) orelse {
                        try self.sftpStatus(id, fx_failure, "invalid old path");
                        return;
                    };
                    const new_path = resolvePath(raw_new, &self.path_buf2) orelse {
                        try self.sftpStatus(id, fx_failure, "invalid new path");
                        return;
                    };
                    Sys.fileRename(old_path, new_path) catch {
                        try self.sftpStatus(id, fx_failure, "rename failed");
                        return;
                    };
                    try self.sftpStatus(id, fx_ok, "");
                },
                fxp_setstat, fxp_fsetstat => {
                    const id = try r.getU32();
                    // Parse the target so malformed packets are rejected, then
                    // accept metadata changes we cannot represent as a no-op.
                    if (typ == fxp_setstat) {
                        _ = r.getString() catch return Error.Malformed;
                    } else {
                        const hstr = r.getString() catch return Error.Malformed;
                        if (self.sftpHandleGet(hstr) == null) {
                            try self.sftpStatus(id, fx_failure, "bad handle");
                            return;
                        }
                    }
                    const attrs = try r.getU32();
                    if (attrs & 0x1 != 0) {
                        _ = try r.getU32();
                        _ = try r.getU32();
                    }
                    if (attrs & 0x2 != 0) {
                        _ = try r.getU32();
                        _ = try r.getU32();
                    }
                    if (attrs & 0x4 != 0) _ = try r.getU32();
                    if (attrs & 0x8 != 0) {
                        _ = try r.getU32();
                        _ = try r.getU32();
                    }
                    // Extended attribute pairs are present only when flag
                    // 0x80000000 is set (SFTP v3).
                    if (attrs & 0x8000_0000 != 0) {
                        const ext_count = try r.getU32();
                        var ei: u32 = 0;
                        while (ei < ext_count and ei < 16) : (ei += 1) {
                            _ = try r.getString();
                            _ = try r.getString();
                        }
                        if (ext_count > 16) return Error.Malformed;
                    }
                    try self.sftpStatus(id, fx_ok, "");
                },
                fxp_readlink, fxp_symlink, fxp_extended => {
                    const id = if (typ == fxp_extended) blk: {
                        _ = r.getString() catch break :blk 0;
                        break :blk r.getU32() catch 0;
                    } else blk: {
                        break :blk r.getU32() catch 0;
                    };
                    try self.sftpStatus(id, fx_op_unsupported, "unsupported");
                },
                else => {
                    try self.sftpStatus(0, fx_op_unsupported, "unsupported");
                },
            }
        }

        fn sftpInput(self: *Self, idx: usize, data: []const u8) !void {
            if (self.sftp_in_off > 0) self.sftpCompactInput();
            if (self.sftp_in_end - self.sftp_in_off + data.len > self.sftp_in_buf.len) {
                return Error.TooBig;
            }
            @memcpy(self.sftp_in_buf[self.sftp_in_end..][0..data.len], data);
            self.sftp_in_end += data.len;
            try self.sftpProcess(idx);
        }

        fn sftpCompactInput(self: *Self) void {
            if (self.sftp_in_off == 0) return;
            if (self.sftp_in_off == self.sftp_in_end) {
                self.sftp_in_off = 0;
                self.sftp_in_end = 0;
                return;
            }
            const remain = self.sftp_in_end - self.sftp_in_off;
            std.mem.copyForwards(u8, self.sftp_in_buf[0..remain], self.sftp_in_buf[self.sftp_in_off..self.sftp_in_end]);
            self.sftp_in_off = 0;
            self.sftp_in_end = remain;
        }

        fn sftpProcess(self: *Self, idx: usize) !void {
            if (self.session_sub != .sftp) return;
            while (self.sftp_in_end - self.sftp_in_off >= 4) {
                // Need enough output room for a full maximal response before
                // consuming the next request.
                if (!self.sftpOutRoom(max_sftp_response)) break;
                const base = self.sftp_in_off;
                const plen: usize = rd32be(self.sftp_in_buf[base..][0..4]);
                if (plen < 1 or plen > max_sftp_packet) return Error.Malformed;
                if (self.sftp_in_end - base < 4 + plen) break;
                const typ = self.sftp_in_buf[base + 4];
                const body = self.sftp_in_buf[base + 5 .. base + 4 + plen];
                if (typ != fxp_init and !self.sftp_initialized) {
                    // Client must send INIT first; drop connection cleanly.
                    return Error.Protocol;
                }
                try self.sftpHandleRequest(typ, body);
                self.sftp_in_off = base + 4 + plen;
                try self.noteChannelConsumed(idx, @intCast(4 + plen));
                try self.flushSftpOutput();
            }
            if (self.sftp_in_off == self.sftp_in_end) {
                self.sftp_in_off = 0;
                self.sftp_in_end = 0;
            }
        }

        // -------------------------------------------------------------------
        // Channel open/data/request handling
        // -------------------------------------------------------------------

        fn handleChannelOpen(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            const chan_type = try r.getString();
            const sender = try r.getU32();
            const init_window = try r.getU32();
            const max_pkt = try r.getU32();

            if (std.mem.eql(u8, chan_type, "session")) {
                if (self.session_chan_idx != null) {
                    try self.sendChannelOpenFailure(sender, 4, "only one session is supported");
                    return;
                }
                const idx = self.allocChannel(.session) orelse {
                    try self.sendChannelOpenFailure(sender, 4, "resource shortage");
                    return;
                };
                const ch = &self.channels[idx];
                ch.remote_id = sender;
                ch.remote_window = init_window;
                ch.remote_maxpkt = if (max_pkt == 0) 32768 else @min(max_pkt, max_channel_payload);
                ch.open_confirmed = true;
                self.session_chan_idx = idx;
                self.cleanupSession();

                var buf: [64]u8 = undefined;
                var b = Builder.init(&buf);
                try b.putByte(msg_channel_open_confirmation);
                try b.putU32(sender);
                try b.putU32(ch.local_id);
                try b.putU32(local_channel_window);
                try b.putU32(max_channel_payload);
                try self.sendPacket(b.slice());
                return;
            }
            if (std.mem.eql(u8, chan_type, "direct-tcpip")) {
                const host_raw = r.getString() catch {
                    try self.sendChannelOpenFailure(sender, 2, "malformed request");
                    return;
                };
                const port_u32 = r.getU32() catch {
                    try self.sendChannelOpenFailure(sender, 2, "malformed request");
                    return;
                };
                _ = r.getString() catch {};
                _ = r.getU32() catch {};
                if (port_u32 == 0 or port_u32 > 65535) {
                    try self.sendChannelOpenFailure(sender, 1, "invalid port");
                    return;
                }
                var ip: [4]u8 = undefined;
                if (!parseHost(host_raw, &ip)) {
                    try self.sendChannelOpenFailure(sender, 1, "only IPv4 literal or localhost");
                    return;
                }
                const fd = Sys.tcpConnect(ip, @intCast(port_u32)) catch {
                    try self.sendChannelOpenFailure(sender, 2, "connect failed");
                    return;
                };
                const idx = self.allocChannel(.direct_tcpip) orelse {
                    Sys.tcpClose(fd);
                    try self.sendChannelOpenFailure(sender, 4, "resource shortage");
                    return;
                };
                const ch = &self.channels[idx];
                ch.remote_id = sender;
                ch.remote_window = init_window;
                ch.remote_maxpkt = if (max_pkt == 0) 32768 else @min(max_pkt, max_channel_payload);
                ch.open_confirmed = true;
                ch.socket_fd = fd;

                var buf: [64]u8 = undefined;
                var b = Builder.init(&buf);
                try b.putByte(msg_channel_open_confirmation);
                try b.putU32(sender);
                try b.putU32(ch.local_id);
                try b.putU32(local_channel_window);
                try b.putU32(max_channel_payload);
                try self.sendPacket(b.slice());
                return;
            }
            try self.sendChannelOpenFailure(sender, 3, "unsupported channel type");
        }

        fn parseHost(host: []const u8, out: *[4]u8) bool {
            if (std.mem.eql(u8, host, "localhost")) {
                out.* = .{ 127, 0, 0, 1 };
                return true;
            }
            var parts: [4]u32 = undefined;
            var n: usize = 0;
            var i: usize = 0;
            while (i < host.len) {
                const start = i;
                while (i < host.len and host[i] != '.') i += 1;
                if (i == start or i - start > 3) return false;
                var v: u32 = 0;
                for (host[start..i]) |c| {
                    if (c < '0' or c > '9') return false;
                    v = v * 10 + (c - '0');
                }
                if (v > 255) return false;
                if (n >= 4) return false;
                parts[n] = v;
                n += 1;
                if (i < host.len) {
                    i += 1;
                    if (i == host.len) return false;
                }
            }
            if (n != 4) return false;
            out.* = .{ @intCast(parts[0]), @intCast(parts[1]), @intCast(parts[2]), @intCast(parts[3]) };
            return true;
        }

        fn handleChannelOpenConfirmation(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            const recipient = try r.getU32(); // our local id
            const sender = try r.getU32();
            const window = try r.getU32();
            const max_pkt = try r.getU32();
            const idx = self.findChannelByLocal(recipient) orelse return;
            const ch = &self.channels[idx];
            if (ch.kind != .forwarded_tcpip or ch.open_confirmed) return;
            ch.remote_id = sender;
            ch.remote_window = window;
            ch.remote_maxpkt = if (max_pkt == 0) 32768 else @min(max_pkt, max_channel_payload);
            ch.open_confirmed = true;
        }

        fn handleChannelOpenFailure(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            const recipient = try r.getU32();
            if (self.findChannelByLocal(recipient)) |idx| {
                self.freeChannel(idx);
            }
        }

        fn handleGlobalRequest(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            const req = try r.getString();
            const want_reply = try r.getBool();

            if (std.mem.eql(u8, req, "tcpip-forward")) {
                const bind_addr = try r.getString();
                const port_u32 = try r.getU32();
                if (port_u32 == 0 or port_u32 > 65535 or bind_addr.len > 63) {
                    if (want_reply) try self.sendRequestStatus(false);
                    return;
                }
                const port: u16 = @intCast(port_u32);
                for (&self.listeners) |*l| {
                    if (l.used and l.port == port) {
                        if (want_reply) try self.sendRequestStatus(false);
                        return;
                    }
                }
                var slot: ?*Listener = null;
                for (&self.listeners) |*l| {
                    if (!l.used) {
                        slot = l;
                        break;
                    }
                }
                const l = slot orelse {
                    if (want_reply) try self.sendRequestStatus(false);
                    return;
                };
                const fd = Sys.tcpListen(port) catch {
                    if (want_reply) try self.sendRequestStatus(false);
                    return;
                };
                const chosen = if (bind_addr.len == 0) "0.0.0.0" else bind_addr;
                l.* = .{ .used = true, .fd = fd, .port = port, .bind_len = chosen.len };
                @memcpy(l.bind_addr[0..chosen.len], chosen);
                if (want_reply) try self.sendRequestStatus(true);
            } else if (std.mem.eql(u8, req, "cancel-tcpip-forward")) {
                const bind_addr = try r.getString();
                _ = bind_addr;
                const port_u32 = try r.getU32();
                var found = false;
                if (port_u32 > 0 and port_u32 <= 65535) {
                    for (&self.listeners) |*l| {
                        if (l.used and l.port == @as(u16, @intCast(port_u32))) {
                            Sys.tcpClose(l.fd);
                            l.* = .{};
                            found = true;
                            break;
                        }
                    }
                }
                if (want_reply) try self.sendRequestStatus(found);
            } else {
                if (want_reply) try self.sendRequestStatus(false);
            }
        }

        fn sendRequestStatus(self: *Self, ok: bool) !void {
            const b = [_]u8{if (ok) msg_request_success else msg_request_failure};
            try self.sendPacket(&b);
        }

        fn handleChannelRequest(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            const recipient = try r.getU32();
            const req_type = try r.getString();
            const want_reply = try r.getBool();
            const idx = self.findChannelByLocal(recipient) orelse {
                return;
            };
            const ch = &self.channels[idx];
            if (ch.kind != .session or self.session_chan_idx == null or self.session_chan_idx.? != idx) {
                if (want_reply) try self.sendChannelReplyFor(ch, false);
                return;
            }

            if (std.mem.eql(u8, req_type, "pty-req")) {
                _ = try r.getString(); // TERM
                const cols = try r.getU32();
                const rows = try r.getU32();
                _ = try r.getU32(); // px
                _ = try r.getU32(); // py
                _ = try r.getString(); // modes
                self.session_pty = true;
                self.session_cols = if (cols == 0) 80 else std.math.clamp(cols, 1, 500);
                self.session_rows = if (rows == 0) 24 else std.math.clamp(rows, 1, 200);
                if (self.shell_started and self.session_sub == .shell) {
                    Sys.shellSetWinsize(&self.shell, self.session_cols, self.session_rows);
                }
                if (want_reply) try self.sendChannelReplyFor(ch, true);
            } else if (std.mem.eql(u8, req_type, "env")) {
                _ = try r.getString();
                _ = try r.getString();
                if (want_reply) try self.sendChannelReplyFor(ch, true);
            } else if (std.mem.eql(u8, req_type, "shell")) {
                if (self.session_started) {
                    if (want_reply) try self.sendChannelReplyFor(ch, false);
                    return;
                }
                self.startSessionShell(null) catch {
                    if (want_reply) try self.sendChannelReplyFor(ch, false);
                    return;
                };
                if (want_reply) try self.sendChannelReplyFor(ch, true);
            } else if (std.mem.eql(u8, req_type, "exec")) {
                const cmd = try r.getString();
                if (self.session_started or cmd.len >= 1023) {
                    if (want_reply) try self.sendChannelReplyFor(ch, false);
                    return;
                }
                self.startSessionShell(cmd) catch {
                    if (want_reply) try self.sendChannelReplyFor(ch, false);
                    return;
                };
                if (want_reply) try self.sendChannelReplyFor(ch, true);
            } else if (std.mem.eql(u8, req_type, "subsystem")) {
                const sub = try r.getString();
                if (self.session_started) {
                    if (want_reply) try self.sendChannelReplyFor(ch, false);
                    return;
                }
                if (!std.mem.eql(u8, sub, "sftp")) {
                    if (want_reply) try self.sendChannelReplyFor(ch, false);
                    return;
                }
                self.startSessionSftp() catch {
                    if (want_reply) try self.sendChannelReplyFor(ch, false);
                    return;
                };
                if (want_reply) try self.sendChannelReplyFor(ch, true);
            } else if (std.mem.eql(u8, req_type, "window-change")) {
                const cols = try r.getU32();
                const rows = try r.getU32();
                _ = try r.getU32();
                _ = try r.getU32();
                self.session_cols = if (cols == 0) 80 else std.math.clamp(cols, 1, 500);
                self.session_rows = if (rows == 0) 24 else std.math.clamp(rows, 1, 200);
                if (self.shell_started and self.session_sub == .shell and self.session_pty) {
                    Sys.shellSetWinsize(&self.shell, self.session_cols, self.session_rows);
                }
                if (want_reply) try self.sendChannelReplyFor(ch, true);
            } else if (std.mem.eql(u8, req_type, "signal")) {
                _ = try r.getString();
                if (want_reply) try self.sendChannelReplyFor(ch, false);
            } else {
                if (want_reply) try self.sendChannelReplyFor(ch, false);
            }
        }

        fn handleChannelData(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            const recipient = try r.getU32();
            const data = try r.getString();
            const idx = self.findChannelByLocal(recipient) orelse return;
            const ch = &self.channels[idx];
            if (!ch.open_confirmed) return;
            if (ch.kind == .session) {
                try self.sessionInput(idx, data);
            } else if (ch.kind == .direct_tcpip or ch.kind == .forwarded_tcpip) {
                if (ch.socket_fd >= 0) {
                    Sys.writeAll(ch.socket_fd, data) catch {
                        try self.sendChannelClose(ch);
                        self.freeChannel(idx);
                        return;
                    };
                    try self.noteChannelConsumed(idx, @intCast(data.len));
                }
            }
        }

        fn handleChannelExtendedData(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            const recipient = try r.getU32();
            _ = try r.getU32(); // data_type_code
            const data = try r.getString();
            const idx = self.findChannelByLocal(recipient) orelse return;
            if (self.channels[idx].active) try self.noteChannelConsumed(idx, @intCast(data.len));
        }

        fn handlePacket(self: *Self, payload: []const u8, done: *bool) !void {
            if (payload.len == 0) return Error.Malformed;
            const msg = payload[0];

            switch (msg) {
                msg_disconnect => {
                    self.peer_disconnected = true;
                    done.* = true;
                },
                msg_ignore, msg_debug, msg_unimplemented, msg_ext_info => {},
                msg_kexinit => {
                    try self.runKex(payload, false);
                },
                msg_newkeys, msg_kex_ecdh_init, msg_kex_ecdh_reply => {
                    return Error.Protocol;
                },
                msg_service_request => {
                    var r = Reader.init(payload);
                    _ = try r.getByte();
                    const service = try r.getString();
                    if (std.mem.eql(u8, service, "ssh-userauth")) {
                        var buf: [64]u8 = undefined;
                        var b = Builder.init(&buf);
                        try b.putByte(msg_service_accept);
                        try b.putString("ssh-userauth");
                        try self.sendPacket(b.slice());
                    } else {
                        done.* = true;
                    }
                },
                msg_userauth_request => {
                    try self.handleUserauth(payload);
                },
                msg_global_request => {
                    if (!self.authed) return;
                    try self.handleGlobalRequest(payload);
                },
                msg_channel_open => {
                    if (!self.authed) {
                        done.* = true;
                        return;
                    }
                    try self.handleChannelOpen(payload);
                },
                msg_channel_open_confirmation => {
                    if (self.authed) try self.handleChannelOpenConfirmation(payload);
                },
                msg_channel_open_failure => {
                    if (self.authed) try self.handleChannelOpenFailure(payload);
                },
                msg_channel_window_adjust => {
                    var r = Reader.init(payload);
                    _ = try r.getByte();
                    const recipient = try r.getU32();
                    const bytes = try r.getU32();
                    const idx = self.findChannelByLocal(recipient) orelse return;
                    const ch = &self.channels[idx];
                    ch.remote_window = @min(ch.remote_window +| bytes, 16 * 1024 * 1024);
                    if (ch.kind == .session) {
                        if (self.session_sub == .sftp) try self.sftpProcess(idx);
                        try self.flushSessionOutput();
                        if (self.session_sub == .sftp) try self.maybeFinishSftp();
                    }
                },
                msg_channel_data => {
                    if (self.authed) try self.handleChannelData(payload);
                },
                msg_channel_extended_data => {
                    if (self.authed) try self.handleChannelExtendedData(payload);
                },
                msg_channel_eof => {
                    var r = Reader.init(payload);
                    _ = try r.getByte();
                    const recipient = try r.getU32();
                    const idx = self.findChannelByLocal(recipient) orelse return;
                    const ch = &self.channels[idx];
                    if (ch.kind == .session) {
                        switch (self.session_sub) {
                            .shell => {
                                if (self.shell_started and !self.shell_done) {
                                    self.shell_eof_pending = true;
                                    try self.flushShellInput(idx);
                                }
                            },
                            .sftp => {
                                self.sftp_eof = true;
                                try self.sftpProcess(idx);
                                try self.flushSftpOutput();
                                try self.maybeFinishSftp();
                            },
                            .none => {},
                        }
                    } else if (ch.kind == .direct_tcpip or ch.kind == .forwarded_tcpip) {
                        if (ch.socket_fd >= 0) Sys.tcpShutdownWrite(ch.socket_fd);
                    }
                },
                msg_channel_close => {
                    var r = Reader.init(payload);
                    _ = try r.getByte();
                    const recipient = try r.getU32();
                    if (self.findChannelByLocal(recipient)) |idx| {
                        if (!self.channels[idx].close_sent) {
                            try self.sendChannelClose(&self.channels[idx]);
                        }
                        self.freeChannel(idx);
                    }
                },
                msg_channel_request => {
                    if (self.authed) try self.handleChannelRequest(payload);
                },
                msg_channel_success, msg_channel_failure => {},
                else => {
                    if (self.authed) {
                        var buf: [8]u8 = undefined;
                        var b = Builder.init(&buf);
                        try b.putByte(msg_unimplemented);
                        try b.putU32(0);
                        try self.sendPacket(b.slice());
                    }
                },
            }
        }

        // -------------------------------------------------------------------
        // Authentication
        // -------------------------------------------------------------------

        fn sendAuthFailure(self: *Self) !void {
            var buf: [64]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_userauth_failure);
            try b.putString("password");
            try b.putBool(false);
            try self.sendPacket(b.slice());
        }

        fn sendDisconnect(self: *Self, reason: u32, description: []const u8) !void {
            var buf: [160]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_disconnect);
            try b.putU32(reason);
            try b.putString(description);
            try b.putString("");
            try self.sendPacket(b.slice());
        }

        fn rejectAuth(self: *Self) !void {
            self.auth_failures +|= 1;
            if (self.auth_failures >= max_auth_attempts) {
                try self.sendDisconnect(14, "too many authentication failures");
                return Error.AuthFailed;
            }
            try self.sendAuthFailure();
        }

        fn handleUserauth(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            const user = try r.getString();
            const service = try r.getString();
            const method = try r.getString();

            if (!std.mem.eql(u8, service, "ssh-connection")) {
                try self.rejectAuth();
                return;
            }
            if (std.mem.eql(u8, method, "password")) {
                _ = try r.getBool();
                const pass = try r.getString();
                const user_ok = timingSafeEql(user, "root");
                const pass_ok = timingSafeEql(pass, self.password);
                if (user_ok and pass_ok) {
                    var ok = [_]u8{msg_userauth_success};
                    try self.sendPacket(&ok);
                    self.authed = true;
                    self.auth_failures = 0;
                    return;
                }
            }
            try self.rejectAuth();
        }

        // -------------------------------------------------------------------
        // Polling / event loop
        // -------------------------------------------------------------------

        fn handleShellReadable(self: *Self) !void {
            if (self.session_sub != .shell or !self.shell_started or self.shell_done) return;
            if (self.shell_out_off != self.shell_out_end) return;
            const max_read = if (self.session_pty) self.shell_out.len / 2 else self.shell_out.len;
            const n = Sys.shellRead(&self.shell, self.shell_out[0..max_read]) catch 0;
            if (n == 0) {
                self.shell_done = true;
                self.shell_exit_status = Sys.shellWaitStatus(&self.shell);
                try self.flushSessionOutput();
                return;
            }
            var len = n;
            if (self.session_pty) {
                len = expandPtyNewlines(&self.shell_out, n, &self.pty_prev_cr);
            }
            self.shell_out_off = 0;
            self.shell_out_end = len;
            try self.flushSessionOutput();
        }

        fn handleForwardSocket(self: *Self, idx: usize) !void {
            if (idx >= self.channels.len) return;
            const ch = &self.channels[idx];
            if (!ch.active or ch.socket_fd < 0 or !ch.open_confirmed) return;
            if (ch.remote_window == 0) return;
            const maxp = if (ch.remote_maxpkt == 0) 8192 else ch.remote_maxpkt;
            const want: usize = @min(@as(usize, ch.remote_window), @as(usize, maxp));
            const cap: usize = @min(want, self.chan_pkt_buf.len / 2);
            if (cap == 0) return;

            // Read directly into the channel packet scratch buffer, then
            // build the packet (copying into the same buffer could overlap, so
            // use the SFTP IO scratch region for read data).
            const n = Sys.readSome(ch.socket_fd, self.sftp_io[0..@min(cap, self.sftp_io.len)]) catch 0;
            if (n == 0) {
                try self.sendChannelEof(ch);
                try self.sendChannelClose(ch);
                self.freeChannel(idx);
                return;
            }
            try self.sendChannelDataFull(ch, self.sftp_io[0..n]);
        }

        fn handleListener(self: *Self, lidx: usize) !void {
            if (lidx >= self.listeners.len) return;
            const l = &self.listeners[lidx];
            if (!l.used) return;
            const fd = Sys.tcpAccept(l.fd) catch return;
            const idx = self.allocChannel(.forwarded_tcpip) orelse {
                Sys.tcpClose(fd);
                return;
            };
            const ch = &self.channels[idx];
            ch.socket_fd = fd;
            ch.open_confirmed = false;
            const bind_addr = l.bind_addr[0..l.bind_len];
            // Originator address is not exposed by the minimal socket API;
            // use a deterministic loopback placeholder (clients use it for
            // logging and pass it to local target connections).
            try self.sendChannelOpen(ch, bind_addr, l.port, "127.0.0.1", 0);
        }

        fn drainDeferred(self: *Self, done: *bool) !void {
            while (self.defer_len >= 4 and !done.*) {
                const plen: usize = rd32be(self.defer_buf[0..4]);
                if (4 + plen > self.defer_len) return Error.Malformed;
                const payload_copy = self.defer_buf[4 .. 4 + plen];
                try self.handlePacket(payload_copy, done);
                const remain = self.defer_len - 4 - plen;
                if (remain > 0) std.mem.copyForwards(u8, self.defer_buf[0..remain], self.defer_buf[4 + plen .. self.defer_len]);
                self.defer_len = remain;
            }
        }

        fn handleMainReadable(self: *Self, done: *bool) !void {
            const payload = self.recvPacket() catch |e| {
                if (e != Error.Eof) Sys.log("sshd: recv failed: {s}", .{@errorName(e)});
                done.* = true;
                return;
            };
            try self.handlePacket(payload, done);
            if (!done.*) try self.drainDeferred(done);
        }

        // -------------------------------------------------------------------
        // Public lifecycle
        // -------------------------------------------------------------------

        fn cleanup(self: *Self) void {
            for (&self.channels) |*ch| {
                if (!ch.active) continue;
                if (ch.kind == .session and self.session_chan_idx != null) {
                    // cleanupSession once below
                }
                if (ch.socket_fd >= 0) {
                    Sys.tcpClose(ch.socket_fd);
                    ch.socket_fd = -1;
                }
                ch.active = false;
            }
            self.cleanupSession();
            self.session_chan_idx = null;
            for (&self.listeners) |*l| {
                if (l.used) {
                    Sys.tcpClose(l.fd);
                    l.* = .{};
                }
            }
        }

        /// Clear all per-connection state.  Reused for sequential connections.
        pub fn reset(self: *Self) void {
            self.in_start = 0;
            self.in_end = 0;
            self.rx_payload_start = 0;
            self.rx_payload_len = 0;
            self.client_banner_len = 0;
            self.i_c_len = 0;
            self.i_s_len = 0;
            self.have_session_id = false;
            self.send_seq = 0;
            self.recv_seq = 0;
            self.send_enc = false;
            self.recv_enc = false;
            self.random_counter = 0;
            self.bytes_since_kex = 0;
            self.defer_len = 0;
            self.authed = false;
            self.auth_failures = 0;
            self.peer_disconnected = false;
            self.next_local_id = 0;
            self.session_chan_idx = null;
            self.session_sub = .none;
            self.session_started = false;
            self.session_finish_sent = false;
            self.sftp_eof = false;
            self.session_pty = false;
            self.session_cols = 80;
            self.session_rows = 24;
            self.shell_started = false;
            self.shell_done = false;
            self.shell_exit_status = 0;
            self.pty_prev_cr = false;
            self.shell_out_off = 0;
            self.shell_out_end = 0;
            self.shell_in_off = 0;
            self.shell_in_end = 0;
            self.shell_eof_pending = false;
            self.shell_eof_sent = false;
            self.sftp_initialized = false;
            self.sftp_in_off = 0;
            self.sftp_in_end = 0;
            self.sftp_out_off = 0;
            self.sftp_out_end = 0;
            for (&self.channels) |*ch| ch.* = .{};
            for (&self.listeners) |*l| l.* = .{};
            for (&self.sftp_handles) |*h| h.* = .{};
        }

        pub fn run(self: *Self, sock: Fd, password: []const u8) void {
            self.reset();
            self.sock = sock;
            self.password = password;
            const seed = Sys.randomSeed();
            self.rng_state = std.mem.readInt(u64, seed[0..8], .little) | 1;

            // Initial transport handshake.
            self.sendAll(server_banner ++ "\r\n") catch {
                self.cleanup();
                return;
            };
            self.readClientBanner() catch |e| {
                Sys.log("sshd: handshake failed: {s}", .{@errorName(e)});
                self.cleanup();
                return;
            };
            self.runKex(null, true) catch |e| {
                Sys.log("sshd: handshake failed: {s}", .{@errorName(e)});
                self.cleanup();
                return;
            };

            var done = false;
            while (!done and !self.peer_disconnected) {
                // Server-initiated rekey when the byte threshold is reached.
                if (self.authed and self.bytes_since_kex >= rekey_bytes_limit) {
                    self.runKex(null, false) catch |e| {
                        Sys.log("sshd: rekey failed: {s}", .{@errorName(e)});
                        break;
                    };
                }

                // Drain any packets deferred during the last rekey.
                if (self.defer_len > 0) {
                    self.drainDeferred(&done) catch |e| {
                        Sys.log("sshd: deferred packet error: {s}", .{@errorName(e)});
                        break;
                    };
                    if (done) break;
                }

                self.flushSessionOutput() catch |e| {
                    Sys.log("sshd: flush failed: {s}", .{@errorName(e)});
                    break;
                };
                if (self.session_sub == .sftp) {
                    if (self.activeSessionIndex()) |si| {
                        self.sftpProcess(si) catch |e| {
                            Sys.log("sshd: sftp error: {s}", .{@errorName(e)});
                            break;
                        };
                        self.flushSftpOutput() catch {
                            break;
                        };
                        self.maybeFinishSftp() catch |e| {
                            Sys.log("sshd: sftp finish error: {s}", .{@errorName(e)});
                            break;
                        };
                    }
                }

                var pfds: [max_poll_fds]PollFd = undefined;
                var acts: [max_poll_fds]PollAction = undefined;
                var nfds: usize = 0;
                pfds[nfds] = .{ .fd = self.sock, .events = pollin, .revents = 0 };
                acts[nfds] = .{ .kind = .main };
                nfds += 1;

                if (self.session_sub == .shell and self.shell_started and !self.shell_done) {
                    if (self.activeSessionIndex()) |si| {
                        const ch = &self.channels[si];
                        if (ch.active and ch.open_confirmed) {
                            const want_out = self.shell_out_off == self.shell_out_end and ch.remote_window > 0;
                            const want_in = self.shell_in_off != self.shell_in_end or
                                (self.shell_eof_pending and !self.shell_eof_sent);
                            const out_fd = Sys.shellPollFd(&self.shell);
                            const in_fd = Sys.shellInputPollFd(&self.shell);
                            if (out_fd == in_fd) {
                                if ((want_out or want_in) and nfds < max_poll_fds) {
                                    var sev: u16 = 0;
                                    if (want_out) sev |= pollin;
                                    if (want_in) sev |= pollout;
                                    pfds[nfds] = .{ .fd = out_fd, .events = sev, .revents = 0 };
                                    acts[nfds] = .{ .kind = .shell, .ch_local_id = ch.local_id };
                                    nfds += 1;
                                }
                            } else {
                                if (want_out and nfds < max_poll_fds) {
                                    pfds[nfds] = .{ .fd = out_fd, .events = pollin, .revents = 0 };
                                    acts[nfds] = .{ .kind = .shell, .ch_local_id = ch.local_id };
                                    nfds += 1;
                                }
                                if (want_in and nfds < max_poll_fds) {
                                    pfds[nfds] = .{ .fd = in_fd, .events = pollout, .revents = 0 };
                                    acts[nfds] = .{ .kind = .shell_in, .ch_local_id = ch.local_id };
                                    nfds += 1;
                                }
                            }
                        }
                    }
                }

                for (&self.channels, 0..) |*ch, ci| {
                    if (nfds >= max_poll_fds) break;
                    if (!ch.active or !ch.open_confirmed or ch.socket_fd < 0) continue;
                    if (ch.kind != .direct_tcpip and ch.kind != .forwarded_tcpip) continue;
                    if (ch.remote_window == 0) continue;
                    pfds[nfds] = .{ .fd = ch.socket_fd, .events = pollin, .revents = 0 };
                    acts[nfds] = .{ .kind = .fwd_socket, .ch_local_id = ch.local_id };
                    _ = ci;
                    nfds += 1;
                }
                for (&self.listeners, 0..) |*l, li| {
                    if (nfds >= max_poll_fds) break;
                    if (!l.used) continue;
                    pfds[nfds] = .{ .fd = l.fd, .events = pollin, .revents = 0 };
                    acts[nfds] = .{ .kind = .listener, .listener_idx = li };
                    nfds += 1;
                }

                Sys.poll(pfds[0..nfds], -1) catch |e| {
                    Sys.log("sshd: poll failed: {s}", .{@errorName(e)});
                    break;
                };

                // Main socket first.
                if (pfds[0].revents != 0) {
                    self.handleMainReadable(&done) catch |e| {
                        Sys.log("sshd: packet error: {s}", .{@errorName(e)});
                        break;
                    };
                    if (done) break;
                }

                var ai: usize = 1;
                while (ai < nfds) : (ai += 1) {
                    if (pfds[ai].revents == 0) continue;
                    switch (acts[ai].kind) {
                        .main => {},
                        .shell => {
                            const si = self.activeSessionIndex() orelse continue;
                            if (self.channels[si].local_id != acts[ai].ch_local_id) continue;
                            if ((pfds[ai].revents & pollout) != 0) {
                                self.flushShellInput(si) catch |e| {
                                    Sys.log("sshd: shell write error: {s}", .{@errorName(e)});
                                };
                            }
                            if ((pfds[ai].revents & (pollin | pollhup | pollerr)) != 0) {
                                self.handleShellReadable() catch |e| {
                                    Sys.log("sshd: shell read error: {s}", .{@errorName(e)});
                                };
                            }
                        },
                        .shell_in => {
                            const si = self.activeSessionIndex() orelse continue;
                            if (self.channels[si].local_id != acts[ai].ch_local_id) continue;
                            self.flushShellInput(si) catch |e| {
                                Sys.log("sshd: shell write error: {s}", .{@errorName(e)});
                            };
                        },
                        .fwd_socket => {
                            if (self.findChannelByLocal(acts[ai].ch_local_id)) |ci| {
                                self.handleForwardSocket(ci) catch |e| {
                                    Sys.log("sshd: forward read error: {s}", .{@errorName(e)});
                                };
                            }
                        },
                        .listener => {
                            self.handleListener(acts[ai].listener_idx) catch {};
                        },
                    }
                }
            }

            self.cleanup();
        }
    };
}
