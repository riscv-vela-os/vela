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
const msg_request_failure = 82;
const msg_channel_open = 90;
const msg_channel_open_confirmation = 91;
const msg_channel_open_failure = 92;
const msg_channel_window_adjust = 93;
const msg_channel_data = 94;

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

const max_payload = 16384;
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
// Server
// ---------------------------------------------------------------------------

pub fn Server(comptime Sys: type) type {
    return struct {
        const Self = @This();

        sock: Sys.Fd = undefined,
        password: []const u8 = "",

        // Transport input buffering.
        in_buf: [4096]u8 = undefined,
        in_start: usize = 0,
        in_end: usize = 0,

        // Packet buffers.
        rx_pkt: [pkt_buf_size]u8 = undefined,
        tx_pkt: [pkt_buf_size]u8 = undefined,
        rx_payload_start: usize = 0,
        rx_payload_len: usize = 0,

        // Handshake data kept for the exchange hash.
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

        // Sequence numbers and cipher state.
        send_seq: u32 = 0,
        recv_seq: u32 = 0,
        send_enc: bool = false,
        recv_enc: bool = false,
        send_ctr: AesCtr = undefined,
        recv_ctr: AesCtr = undefined,
        mac_s2c: [32]u8 = undefined,
        mac_c2s: [32]u8 = undefined,

        // Pseudo-random generator for padding bytes.
        rng_state: u64 = 0x243f6a8885a308d3,

        // Auth / channel state.
        authed: bool = false,
        auth_failures: u8 = 0,
        channel_open: bool = false,
        channel_closing: bool = false,
        remote_chan: u32 = 0,
        remote_window: u32 = 0,
        remote_maxpkt: u32 = 0,
        consumed_window: u32 = 0,
        pty: bool = false,
        shell_started: bool = false,
        shell_done: bool = false,
        shell: Sys.Shell = undefined,

        // Scratch buffer for building SSH_MSG_CHANNEL_DATA packets without
        // putting a 16 KiB array on the (small) user stack.
        chan_buf: [max_payload + 32]u8 = undefined,

        // Pending channel output (when the remote window is exhausted).
        out_buf: [8192]u8 = undefined,
        out_off: usize = 0,
        out_len: usize = 0,

        // Line discipline for pty sessions.
        line_buf: [1024]u8 = undefined,
        line_len: usize = 0,
        // Last byte written to the pty output stream was '\r' (so a leading
        // '\n' in the next shell read is already part of CRLF).
        pty_prev_cr: bool = false,

        random_counter: u64 = 0,

        fn nextRandByte(self: *Self) u8 {
            // xorshift64*; only used for packet padding.
            var x = self.rng_state;
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            self.rng_state = x;
            return @truncate((x *% 0x2545F4914F6CDD1D) >> 56);
        }

        // -------------------------------------------------------------------
        // Socket I/O
        // -------------------------------------------------------------------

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

        // -------------------------------------------------------------------
        // Packet layer
        // -------------------------------------------------------------------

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

            const pad: usize = self.rx_pkt[4];
            if (pad < 4 or 1 + pad > plen) return Error.Malformed;
            self.rx_payload_start = 5;
            self.rx_payload_len = plen - 1 - pad;
            return self.rx_pkt[5 .. 5 + self.rx_payload_len];
        }

        // -------------------------------------------------------------------
        // Handshake
        // -------------------------------------------------------------------

        fn readClientBanner(self: *Self) !void {
            // RFC 4253 allows a few non-SSH lines before the identification
            // string; skip them and accept the first SSH-2.0-* line.
            var attempts: usize = 0;
            while (attempts < 4) : (attempts += 1) {
                var len: usize = 0;
                var overflow = false;
                while (true) {
                    const b = try self.readByte();
                    if (b == '\n') break;
                    if (b == '\r') continue;
                    if (len < 255) {
                        self.client_banner[len] = b;
                    } else {
                        overflow = true;
                    }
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

        fn buildServerKexinit(self: *Self, cookie: [16]u8) ![]const u8 {
            var b = Builder.init(self.i_s[0..]);
            try b.putByte(msg_kexinit);
            try b.putRaw(&cookie);
            try b.putString("curve25519-sha256,curve25519-sha256@libssh.org");
            try b.putString("ssh-ed25519");
            try b.putString("aes128-ctr"); // client -> server
            try b.putString("aes128-ctr"); // server -> client
            try b.putString("hmac-sha2-256");
            try b.putString("hmac-sha2-256");
            try b.putString("none");
            try b.putString("none");
            try b.putString(""); // languages c2s
            try b.putString(""); // languages s2c
            try b.putBool(false); // first_kex_packet_follows
            try b.putU32(0);
            self.i_s_len = b.len;
            return self.i_s[0..self.i_s_len];
        }

        fn checkClientKexinit(payload: []const u8) !void {
            var r = Reader.init(payload);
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
            _ = try r.getString(); // lang c2s
            _ = try r.getString(); // lang s2c
            const follows = try r.getBool();
            _ = try r.getU32(); // reserved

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

        fn setupCiphers(self: *Self) void {
            var iv_c2s: [16]u8 = undefined;
            var iv_s2c: [16]u8 = undefined;
            var key_c2s: [16]u8 = undefined;
            var key_s2c: [16]u8 = undefined;
            var mac_c2s: [32]u8 = undefined;
            var mac_s2c: [32]u8 = undefined;
            deriveKey(&self.shared_raw, self.exchange_hash, 'A', self.session_id, &iv_c2s);
            deriveKey(&self.shared_raw, self.exchange_hash, 'B', self.session_id, &iv_s2c);
            deriveKey(&self.shared_raw, self.exchange_hash, 'C', self.session_id, &key_c2s);
            deriveKey(&self.shared_raw, self.exchange_hash, 'D', self.session_id, &key_s2c);
            deriveKey(&self.shared_raw, self.exchange_hash, 'E', self.session_id, &mac_c2s);
            deriveKey(&self.shared_raw, self.exchange_hash, 'F', self.session_id, &mac_s2c);

            self.recv_ctr = AesCtr.init(key_c2s, iv_c2s);
            self.send_ctr = AesCtr.init(key_s2c, iv_s2c);
            self.mac_c2s = mac_c2s;
            self.mac_s2c = mac_s2c;
        }

        fn handshake(self: *Self) !void {
            // 1. Identification strings.
            try self.sendAll(server_banner ++ "\r\n");
            try self.readClientBanner();

            // 2. KEXINIT exchange.
            var cookie: [16]u8 = undefined;
            for (&cookie) |*b| b.* = self.nextRandByte();
            const our_kexinit = try self.buildServerKexinit(cookie);
            try self.sendPacket(our_kexinit);

            const client_kexinit = try self.recvPacket();
            if (client_kexinit[0] != msg_kexinit) return Error.Protocol;
            if (client_kexinit.len > self.i_c.len) return Error.TooBig;
            @memcpy(self.i_c[0..client_kexinit.len], client_kexinit);
            self.i_c_len = client_kexinit.len;
            try checkClientKexinit(self.i_c[0..self.i_c_len]);

            // 3. KEX_ECDH_INIT.
            const init_pkt = try self.recvPacket();
            if (init_pkt.len < 1 or init_pkt[0] != msg_kex_ecdh_init) return Error.Protocol;
            var ir = Reader.init(init_pkt[1..]);
            const q_c_slice = try ir.getString();
            if (q_c_slice.len != 32) return Error.Protocol;
            var q_c: [32]u8 = undefined;
            @memcpy(&q_c, q_c_slice);

            // Ephemeral X25519 key.  Sys.randomSeed() mixes time, pid and a
            // counter; this is a teaching OS without a hardware RNG.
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

            // 4. Exchange hash and signature.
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

            // 5. NEWKEYS.  Server -> client encryption starts right after our
            // NEWKEYS leaves; client -> server encryption starts after we
            // receive the client's NEWKEYS.
            self.setupCiphers();
            var nk = [_]u8{msg_newkeys};
            try self.sendPacket(&nk);
            self.send_enc = true;

            const client_nk = try self.recvPacket();
            if (client_nk.len != 1 or client_nk[0] != msg_newkeys) return Error.Protocol;
            self.recv_enc = true;
        }

        // -------------------------------------------------------------------
        // Rekeying is not supported; if a client asks for it we reply with
        // UNIMPLEMENTED.  OpenSSH only rekeys after ~1 GiB or an hour.
        // -------------------------------------------------------------------

        // -------------------------------------------------------------------
        // Authentication and connection protocol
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
                _ = try r.getBool(); // FALSE = not changing password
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
            // "none", "publickey", wrong password, unknown user: ask for password.
            try self.rejectAuth();
        }

        fn sendChannelOpenFailure(self: *Self, recipient: u32) !void {
            var buf: [64]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_channel_open_failure);
            try b.putU32(recipient);
            try b.putU32(3); // SSH_OPEN_UNKNOWN_CHANNEL_TYPE
            try b.putString("unsupported channel type");
            try b.putString("");
            try self.sendPacket(b.slice());
        }

        fn sendChannelReply(self: *Self, ok: bool) !void {
            var buf: [8]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(if (ok) msg_channel_success else msg_channel_failure);
            try b.putU32(self.remote_chan);
            try self.sendPacket(b.slice());
        }

        fn handleChannelOpen(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            const chan_type = try r.getString();
            const sender = try r.getU32();
            const init_window = try r.getU32();
            const max_pkt = try r.getU32();

            if (self.channel_open or !std.mem.eql(u8, chan_type, "session")) {
                try self.sendChannelOpenFailure(sender);
                return;
            }
            self.channel_open = true;
            self.remote_chan = sender;
            self.remote_window = init_window;
            self.remote_maxpkt = if (max_pkt == 0) 32768 else @min(max_pkt, 16384);

            var buf: [64]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_channel_open_confirmation);
            try b.putU32(sender);
            try b.putU32(0); // our channel number
            try b.putU32(our_channel_window);
            try b.putU32(16384);
            try self.sendPacket(b.slice());
        }

        fn startShell(self: *Self, cmd: ?[]const u8) !void {
            if (self.shell_started) return;
            self.shell = Sys.spawnShell(cmd) catch {
                return Error.SpawnFailed;
            };
            self.shell_started = true;
            self.shell_done = false;
            self.line_len = 0;
            self.pty_prev_cr = false;
            self.out_off = 0;
            self.out_len = 0;
        }

        fn handleChannelRequest(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            const recipient = try r.getU32();
            const req_type = try r.getString();
            const want_reply = try r.getBool();

            if (recipient != 0) {
                if (want_reply) try self.sendChannelReply(false);
                return;
            }

            if (std.mem.eql(u8, req_type, "pty-req")) {
                _ = try r.getString(); // TERM
                _ = try r.getU32(); // cols
                _ = try r.getU32(); // rows
                _ = try r.getU32(); // px
                _ = try r.getU32(); // py
                _ = try r.getString(); // modes
                self.pty = true;
                if (want_reply) try self.sendChannelReply(true);
            } else if (std.mem.eql(u8, req_type, "env")) {
                _ = try r.getString();
                _ = try r.getString();
                if (want_reply) try self.sendChannelReply(true);
            } else if (std.mem.eql(u8, req_type, "shell")) {
                if (self.shell_started) {
                    if (want_reply) try self.sendChannelReply(false);
                    return;
                }
                if (want_reply) try self.sendChannelReply(true);
                try self.startShell(null);
            } else if (std.mem.eql(u8, req_type, "exec")) {
                const cmd = try r.getString();
                if (self.shell_started) {
                    if (want_reply) try self.sendChannelReply(false);
                    return;
                }
                if (want_reply) try self.sendChannelReply(true);
                // Copy the command: spawnShell may need a NUL terminated copy
                // and payload storage is reused by subsequent packets.
                try self.startShell(cmd);
            } else if (std.mem.eql(u8, req_type, "window-change")) {
                _ = try r.getU32();
                _ = try r.getU32();
                _ = try r.getU32();
                _ = try r.getU32();
                if (want_reply) try self.sendChannelReply(true);
            } else if (std.mem.eql(u8, req_type, "signal")) {
                _ = try r.getString();
                if (want_reply) try self.sendChannelReply(false);
            } else {
                if (want_reply) try self.sendChannelReply(false);
            }
        }

        fn sendChannelData(self: *Self, data: []const u8) !void {
            if (!self.channel_open or data.len == 0) return;
            var b = Builder.init(self.chan_buf[0..]);
            try b.putByte(msg_channel_data);
            try b.putU32(self.remote_chan);
            try b.putString(data);
            try self.sendPacket(b.slice());
        }

        /// Flush pending shell output as far as the remote window allows.
        fn flushOutput(self: *Self) !void {
            while (self.out_off < self.out_len) {
                if (!self.channel_open or self.remote_window == 0) return;
                const remaining = self.out_len - self.out_off;
                const maxp = if (self.remote_maxpkt == 0) 8192 else self.remote_maxpkt;
                const chunk: usize = @min(remaining, @min(@as(usize, self.remote_window), @as(usize, maxp)));
                if (chunk == 0) return;
                try self.sendChannelData(self.out_buf[self.out_off .. self.out_off + chunk]);
                self.remote_window -= @intCast(chunk);
                self.out_off += chunk;
            }
            self.out_off = 0;
            self.out_len = 0;
        }

        /// Send small echo bytes from the pty line discipline.  Echo is best
        /// effort: if the remote window is closed it is simply dropped.
        fn echoBytes(self: *Self, data: []const u8) void {
            if (!self.channel_open or self.remote_window == 0) return;
            const maxp = if (self.remote_maxpkt == 0) 8192 else self.remote_maxpkt;
            if (data.len > self.remote_window or data.len > maxp) return;
            self.sendChannelData(data) catch return;
            self.remote_window -= @intCast(data.len);
        }

        fn sendWindowAdjust(self: *Self, bytes: u32) !void {
            var buf: [16]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_channel_window_adjust);
            try b.putU32(self.remote_chan);
            try b.putU32(bytes);
            try self.sendPacket(b.slice());
        }

        fn ptyInput(self: *Self, data: []const u8) void {
            for (data) |raw| {
                switch (raw) {
                    '\r', '\n' => {
                        self.echoBytes("\r\n");
                        if (self.shell_started) {
                            self.line_buf[self.line_len] = '\n';
                            Sys.shellWrite(&self.shell, self.line_buf[0 .. self.line_len + 1]) catch {};
                        }
                        self.line_len = 0;
                    },
                    0x7f, 0x08 => {
                        if (self.line_len > 0) {
                            self.line_len -= 1;
                            self.echoBytes("\x08 \x08");
                        }
                    },
                    0x03 => { // Ctrl-C
                        self.echoBytes("^C\r\n");
                        self.line_len = 0;
                    },
                    0x04 => { // Ctrl-D: EOF on empty line
                        if (self.line_len == 0 and self.shell_started) {
                            Sys.shellCloseWrite(&self.shell);
                        }
                    },
                    else => {
                        if (raw >= 0x20 and raw < 0x7f) {
                            if (self.line_len < self.line_buf.len - 1) {
                                self.line_buf[self.line_len] = raw;
                                self.line_len += 1;
                                self.echoBytes(&.{raw});
                            }
                        }
                    },
                }
            }
        }

        fn handleChannelData(self: *Self, payload: []const u8) !void {
            var r = Reader.init(payload);
            _ = try r.getByte();
            _ = try r.getU32(); // recipient
            const data = try r.getString();

            self.consumed_window +%= @intCast(data.len);
            if (self.consumed_window >= 32768 and self.channel_open) {
                try self.sendWindowAdjust(self.consumed_window);
                self.consumed_window = 0;
            }

            if (!self.shell_started) return;
            if (self.pty) {
                self.ptyInput(data);
            } else {
                Sys.shellWrite(&self.shell, data) catch {};
            }
        }

        fn finishShell(self: *Self) !void {
            if (self.shell_done) return;
            self.shell_done = true;
            Sys.shellCloseWrite(&self.shell);

            // Flush any pending output first.
            self.flushOutput() catch {};

            var buf: [64]u8 = undefined;
            {
                var b = Builder.init(&buf);
                try b.putByte(msg_channel_eof);
                try b.putU32(self.remote_chan);
                try self.sendPacket(b.slice());
            }
            {
                var b = Builder.init(&buf);
                try b.putByte(msg_channel_request);
                try b.putU32(self.remote_chan);
                try b.putString("exit-status");
                try b.putBool(false);
                try b.putU32(0);
                try self.sendPacket(b.slice());
            }
            try self.sendChannelClose();
        }

        fn sendChannelClose(self: *Self) !void {
            if (self.channel_closing) return;
            self.channel_closing = true;
            var buf: [16]u8 = undefined;
            var b = Builder.init(&buf);
            try b.putByte(msg_channel_close);
            try b.putU32(self.remote_chan);
            try self.sendPacket(b.slice());
        }

        fn handlePacket(self: *Self, payload: []const u8, session_done: *bool) !void {
            if (payload.len == 0) return Error.Malformed;
            const msg = payload[0];

            switch (msg) {
                msg_disconnect => {
                    session_done.* = true;
                },
                msg_ignore, msg_debug, msg_unimplemented, msg_ext_info => {},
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
                        session_done.* = true;
                    }
                },
                msg_userauth_request => {
                    try self.handleUserauth(payload);
                },
                msg_global_request => {
                    var r = Reader.init(payload);
                    _ = try r.getByte();
                    _ = try r.getString();
                    const want_reply = try r.getBool();
                    if (want_reply) {
                        const b = [_]u8{msg_request_failure};
                        try self.sendPacket(&b);
                    }
                },
                msg_channel_open => {
                    if (!self.authed) {
                        session_done.* = true;
                        return;
                    }
                    try self.handleChannelOpen(payload);
                },
                msg_channel_window_adjust => {
                    var r = Reader.init(payload);
                    _ = try r.getByte();
                    _ = try r.getU32();
                    const bytes = try r.getU32();
                    self.remote_window = @min(self.remote_window +| bytes, 16 * 1024 * 1024);
                    if (self.channel_open) try self.flushOutput();
                },
                msg_channel_data => {
                    if (self.authed) try self.handleChannelData(payload);
                },
                msg_channel_eof => {
                    if (self.shell_started) Sys.shellCloseWrite(&self.shell);
                },
                msg_channel_close => {
                    if (self.channel_open) {
                        try self.sendChannelClose();
                    }
                    if (self.shell_started and !self.shell_done) Sys.shellKill(&self.shell);
                    session_done.* = true;
                },
                msg_channel_request => {
                    if (self.authed) try self.handleChannelRequest(payload);
                },
                msg_channel_success, msg_channel_failure => {},
                msg_kexinit, msg_newkeys, msg_kex_ecdh_init, msg_kex_ecdh_reply => {
                    // Rekeying is not supported.
                    var buf: [16]u8 = undefined;
                    var b = Builder.init(&buf);
                    try b.putByte(msg_unimplemented);
                    try b.putU32(0);
                    try self.sendPacket(b.slice());
                },
                else => {
                    var buf: [16]u8 = undefined;
                    var b = Builder.init(&buf);
                    try b.putByte(msg_unimplemented);
                    try b.putU32(0);
                    try self.sendPacket(b.slice());
                },
            }
        }

        fn cleanup(self: *Self) void {
            if (self.shell_started) {
                if (!self.shell_done) Sys.shellKill(&self.shell);
                Sys.shellClose(&self.shell);
            }
        }

        /// Clear all per-connection state.  The same Server object is reused
        /// for sequential connections by the single-process xv6 sshd.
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
            self.authed = false;
            self.auth_failures = 0;
            self.channel_open = false;
            self.channel_closing = false;
            self.remote_chan = 0;
            self.remote_window = 0;
            self.remote_maxpkt = 0;
            self.consumed_window = 0;
            self.pty = false;
            self.shell_started = false;
            self.shell_done = false;
            self.out_off = 0;
            self.out_len = 0;
            self.line_len = 0;
            self.pty_prev_cr = false;
        }

        /// Run one SSH connection to completion.  Returns when the client
        /// disconnects, authentication fails fatally, or the session ends.
        pub fn run(self: *Self, sock: Sys.Fd, password: []const u8) void {
            self.reset();
            self.sock = sock;
            self.password = password;
            const seed = Sys.randomSeed();
            self.rng_state = std.mem.readInt(u64, seed[0..8], .little) | 1;

            self.handshake() catch |e| {
                Sys.log("sshd: handshake failed: {s}", .{@errorName(e)});
                self.cleanup();
                return;
            };

            while (true) {
                const want_shell = self.shell_started and !self.shell_done and self.out_off == self.out_len;
                var mask: u8 = 0;
                mask = Sys.poll2(self.sock, if (want_shell) &self.shell else null, -1) catch {
                    break;
                };

                if (mask & 1 != 0) {
                    const payload = self.recvPacket() catch |e| {
                        if (e != Error.Eof) Sys.log("sshd: recv failed: {s}", .{@errorName(e)});
                        break;
                    };
                    var done = false;
                    self.handlePacket(payload, &done) catch |e| {
                        Sys.log("sshd: packet error: {s}", .{@errorName(e)});
                        break;
                    };
                    if (done) break;
                }

                if (mask & 2 != 0) {
                    // Only read shell output when no pending bytes are waiting
                    // for remote window space.  In pty mode reserve half the
                    // buffer for LF -> CRLF expansion.
                    if (self.out_off == self.out_len) {
                        const max_read = if (self.pty) self.out_buf.len / 2 else self.out_buf.len;
                        const n = Sys.shellRead(&self.shell, self.out_buf[0..max_read]) catch 0;
                        if (n == 0) {
                            self.finishShell() catch {};
                        } else {
                            var len = n;
                            if (self.pty) len = expandPtyNewlines(&self.out_buf, n, &self.pty_prev_cr);
                            self.out_off = 0;
                            self.out_len = len;
                            self.flushOutput() catch {};
                        }
                    }
                }

                // A WINDOW_ADJUST or a new packet may have opened the window.
                if (self.out_off < self.out_len) {
                    self.flushOutput() catch {};
                }
            }

            self.cleanup();
        }
    };
}
