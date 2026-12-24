//! The RCP transport over the TCP connection of the net stack.

const std = @import("std");
const proto = @import("proto.zig");
const tcp = @import("../net/tcp.zig");

/// A send that makes no progress for this long resets the connection, so a
/// peer with a closed window cannot stop the other transports.
pub const stall_ms = 5000;
/// One reply that takes longer than this resets the connection too.
pub const reply_ms = 30_000;

/// A port serves one connection, the one with `generation`. When the stack
/// takes a new connection, the port reads nothing and drops what it sends,
/// until the caller calls `follow` and resets the server.
pub const Port = struct {
    conn: *tcp.Conn,
    stack: *anyopaque,
    poll_fn: *const fn (*anyopaque) void,
    abort_fn: *const fn (*anyopaque) void,
    info_fn: *const fn () proto.Info,
    generation: u32,
    /// The time of the first send with no space in a row, from `conn.now`.
    stall_from: ?u64 = null,
    /// The start of the reply that is in progress.
    reply_from: u64 = 0,

    pub fn follow(p: *Port, generation: u32) void {
        p.generation = generation;
        p.stall_from = null;
    }

    fn current(p: *const Port) bool {
        return p.conn.generation == p.generation;
    }

    fn canSend(p: *const Port) bool {
        return p.current() and switch (p.conn.state) {
            .established, .close_wait => true,
            .closed, .listen, .syn_received, .last_ack => false,
        };
    }

    pub fn txBegin(p: *Port) void {
        p.reply_from = p.conn.now;
        p.stall_from = null;
    }

    /// False when the bytes to send must be dropped. When the send buffer is
    /// full, this polls the stack, so a caller that waits for space does not stop it.
    fn ready(p: *Port) bool {
        if (!p.canSend()) return false;
        if (p.conn.now -% p.reply_from >= reply_ms) {
            p.abort_fn(p.stack);
            return false;
        }
        if (p.conn.txFree() > 0) {
            p.stall_from = null;
            return true;
        }
        const from = p.stall_from orelse p.conn.now;
        p.stall_from = from;
        if (p.conn.now -% from >= stall_ms) {
            p.stall_from = null;
            p.abort_fn(p.stack);
            return false;
        }
        p.poll_fn(p.stack);
        return p.canSend();
    }

    pub fn rxByte(p: *const Port) ?u8 {
        if (!p.current()) return null;
        return p.conn.rxByte();
    }

    pub fn rxRead(p: *const Port, buf: []u8) usize {
        if (!p.current()) return 0;
        const n = @min(buf.len, p.conn.rx.len);
        const parts = p.conn.rx.slices(0, n);
        @memcpy(buf[0..parts[0].len], parts[0]);
        @memcpy(buf[parts[0].len..][0..parts[1].len], parts[1]);
        p.conn.rx.drop(n);
        return n;
    }

    pub fn txFree(p: *Port) u32 {
        if (!p.ready()) return std.math.maxInt(u32);
        return p.conn.txFree();
    }

    /// Waits for space as `txWrite` does. The byte is dropped only after a reset.
    pub fn txByte(p: *Port, b: u8) void {
        while (p.conn.txFree() == 0 or !p.canSend()) {
            if (!p.ready()) return;
        }
        p.conn.txByte(b);
    }

    pub fn txWrite(p: *Port, bytes: []const u8) usize {
        if (!p.ready()) return bytes.len;
        return p.conn.tx.write(bytes);
    }

    pub fn peer(p: *const Port) u32 {
        return std.mem.readInt(u32, &p.conn.peer, .big);
    }

    pub fn info(p: *const Port) proto.Info {
        return p.info_fn();
    }
};
