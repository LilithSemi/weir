//! TCP with one listener and one connection. The stack gives each segment to
//! `input` and calls `output` at the end of each poll. A SYN from a new peer
//! takes the place of the current connection only when the current peer does
//! not answer a keepalive probe.

const std = @import("std");
const ipv4 = @import("ipv4.zig");
const copy = @import("copy.zig");

const Ip4 = ipv4.Ip4;
const assert = std.debug.assert;

pub const protocol = @backingInt(ipv4.Protocol.tcp);
pub const header_len = 20;
pub const rx_window = 64 * 1024;
pub const tx_buf_len = 64 * 1024;
pub const mss = 1460;
/// The MSS of RFC 1122 for a peer that sends no MSS option.
pub const default_mss = 536;
pub const min_mss = 64;
pub const max_in_flight = 8;
pub const rto_ms = 200;
pub const max_tries = 8;
pub const arp_retry_ms = 100;
pub const iss_step = 64000;
/// The time that the current peer has to answer the probe before a new peer takes over.
pub const probe_ms = 1000;
/// A peer that misses the auth deadline cannot connect again for this long.
pub const auth_lock_ms = 5000;

const max_window = std.math.maxInt(u16);
const idle = std.math.maxInt(u64);

pub const flag = struct {
    pub const fin: u8 = 0x01;
    pub const syn: u8 = 0x02;
    pub const rst: u8 = 0x04;
    pub const psh: u8 = 0x08;
    pub const ack: u8 = 0x10;
};

/// True when `a` comes before `b` in the wrapping sequence space.
pub fn seqLt(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}

pub fn Ring(comptime size: usize) type {
    comptime {
        if (!std.math.isPowerOfTwo(size)) @compileError("the ring size must be a power of two");
    }
    return struct {
        const Self = @This();

        bytes: [size]u8,
        head: usize,
        len: usize,

        pub fn clear(self: *Self) void {
            self.head = 0;
            self.len = 0;
        }

        pub fn free(self: *const Self) usize {
            return size - self.len;
        }

        pub fn push(self: *Self, byte: u8) void {
            assert(self.len < size);
            self.bytes[(self.head + self.len) % size] = byte;
            self.len += 1;
        }

        pub fn pop(self: *Self) ?u8 {
            if (self.len == 0) return null;
            const byte = self.bytes[self.head];
            self.drop(1);
            return byte;
        }

        /// Copies as much of `data` as fits and gives the count.
        pub fn write(self: *Self, data: []const u8) usize {
            const n = @min(data.len, self.free());
            const tail = (self.head + self.len) % size;
            const first = @min(n, size - tail);
            copy.copy(self.bytes[tail..][0..first], data[0..first]);
            copy.copy(self.bytes[0 .. n - first], data[first..n]);
            self.len += n;
            return n;
        }

        /// Copies `data` past the end of the ring, but the ring length stays
        /// until `commit`. Gives the sum of `data` as `copy.copySum` does.
        pub fn stage(self: *Self, data: []const u8) u16 {
            assert(data.len <= self.free());
            const tail = (self.head + self.len) % size;
            const first = @min(data.len, size - tail);
            const a = copy.copySum(self.bytes[tail..][0..first], data[0..first]);
            const b = copy.copySum(self.bytes[0 .. data.len - first], data[first..]);
            var sum: u32 = @as(u32, a) + if (first % 2 == 1) @byteSwap(b) else b;
            sum = (sum & 0xffff) + (sum >> 16);
            return @intCast((sum & 0xffff) + (sum >> 16));
        }

        pub fn commit(self: *Self, n: usize) void {
            assert(n <= self.free());
            self.len += n;
        }

        pub fn drop(self: *Self, n: usize) void {
            assert(n <= self.len);
            self.head = (self.head + n) % size;
            self.len -= n;
        }

        /// The `n` bytes at `offset` from the head, in two parts because the ring wraps.
        pub fn slices(self: *const Self, offset: usize, n: usize) [2][]const u8 {
            assert(offset + n <= self.len);
            const start = (self.head + offset) % size;
            const first = @min(n, size - start);
            return .{ self.bytes[start..][0..first], self.bytes[0 .. n - first] };
        }
    };
}

pub const Segment = struct {
    sport: u16,
    dport: u16,
    seq: u32,
    ack: u32,
    flags: u8,
    window: u16,
    mss: ?u16,
    data: []const u8,

    pub fn has(self: Segment, f: u8) bool {
        return self.flags & f != 0;
    }

    /// The sequence space of the segment. SYN and FIN each take one number.
    pub fn len(self: Segment) u32 {
        var n: u32 = @intCast(self.data.len);
        if (self.has(flag.syn)) n += 1;
        if (self.has(flag.fin)) n += 1;
        return n;
    }
};

fn pseudoHeader(src: Ip4, dst: Ip4, len: u16) [12]u8 {
    var buf: [12]u8 = undefined;
    buf[0..4].* = src;
    buf[4..8].* = dst;
    buf[8] = 0;
    buf[9] = protocol;
    std.mem.writeInt(u16, buf[10..12], len, .big);
    return buf;
}

/// Null when the segment is short or its checksum is bad.
pub fn parse(src: Ip4, dst: Ip4, bytes: []const u8) ?Segment {
    const offset = dataOffset(bytes) orelse return null;
    const pseudo = pseudoHeader(src, dst, @intCast(bytes.len));
    if (ipv4.checksum(&.{ &pseudo, bytes }, 0) != 0) return null;
    return fields(bytes, offset);
}

fn dataOffset(bytes: []const u8) ?usize {
    if (bytes.len < header_len or bytes.len > std.math.maxInt(u16)) return null;
    const offset = @as(usize, bytes[12] >> 4) * 4;
    if (offset < header_len or offset > bytes.len) return null;
    return offset;
}

fn fields(bytes: []const u8, offset: usize) Segment {
    return .{
        .sport = std.mem.readInt(u16, bytes[0..2], .big),
        .dport = std.mem.readInt(u16, bytes[2..4], .big),
        .seq = std.mem.readInt(u32, bytes[4..8], .big),
        .ack = std.mem.readInt(u32, bytes[8..12], .big),
        .flags = bytes[13],
        .window = std.mem.readInt(u16, bytes[14..16], .big),
        .mss = parseMss(bytes[header_len..offset]),
        .data = bytes[offset..],
    };
}

fn parseMss(options: []const u8) ?u16 {
    var at: usize = 0;
    while (at < options.len) {
        switch (options[at]) {
            0 => return null,
            1 => at += 1,
            else => {
                if (at + 1 >= options.len) return null;
                const len = options[at + 1];
                if (len < 2 or at + len > options.len) return null;
                if (options[at] == 2 and len == 4) return std.mem.readInt(u16, options[at + 2 ..][0..2], .big);
                at += len;
            },
        }
    }
    return null;
}

pub const Header = struct {
    sport: u16,
    dport: u16,
    seq: u32,
    ack: u32,
    flags: u8,
    window: u16,
    mss: ?u16 = null,
};

/// Writes the header with its checksum over `data` and gives the bytes of the header.
pub fn writeHeader(buf: *[header_len + 4]u8, src: Ip4, dst: Ip4, header: Header, data: [2][]const u8) []const u8 {
    const len: usize = if (header.mss != null) header_len + 4 else header_len;
    std.mem.writeInt(u16, buf[0..2], header.sport, .big);
    std.mem.writeInt(u16, buf[2..4], header.dport, .big);
    std.mem.writeInt(u32, buf[4..8], header.seq, .big);
    std.mem.writeInt(u32, buf[8..12], header.ack, .big);
    buf[12] = @intCast(len / 4 << 4);
    buf[13] = header.flags;
    std.mem.writeInt(u16, buf[14..16], header.window, .big);
    buf[16..20].* = .{ 0, 0, 0, 0 };
    if (header.mss) |value| {
        buf[20] = 2;
        buf[21] = 4;
        std.mem.writeInt(u16, buf[22..24], value, .big);
    }
    const pseudo = pseudoHeader(src, dst, @intCast(len + data[0].len + data[1].len));
    std.mem.writeInt(u16, buf[16..18], ipv4.checksum(&.{ &pseudo, buf[0..len], data[0], data[1] }, 0), .big);
    return buf[0..len];
}

const no_data: [2][]const u8 = .{ &.{}, &.{} };

fn sendReset(stack: anytype, dst: Ip4, sport: u16, dport: u16, seq: u32, ack: u32, flags: u8) void {
    var buf: [header_len + 4]u8 = undefined;
    const header = writeHeader(&buf, stack.sourceIp(), dst, .{
        .sport = sport,
        .dport = dport,
        .seq = seq,
        .ack = ack,
        .flags = flags,
        .window = 0,
    }, no_data);
    _ = stack.sendIp(dst, protocol, &.{header});
}

/// The RFC 793 reply to a segment that has no connection.
fn resetFor(stack: anytype, src: Ip4, seg: Segment) void {
    if (seg.has(flag.rst)) return;
    if (seg.has(flag.ack)) {
        sendReset(stack, src, seg.dport, seg.sport, seg.ack, 0, flag.rst);
    } else {
        sendReset(stack, src, seg.dport, seg.sport, 0, seg.seq +% seg.len(), flag.rst | flag.ack);
    }
}

pub const State = enum { closed, listen, syn_received, established, close_wait, last_ack };

pub const Conn = struct {
    state: State,
    port: u16,
    peer: Ip4,
    peer_port: u16,
    snd_una: u32,
    snd_nxt: u32,
    rcv_nxt: u32,
    peer_window: u32,
    rx: Ring(rx_window),
    tx: Ring(tx_buf_len),
    rto_at: u64,
    tries: u8,
    iss: u32,
    generation: u32,
    next_iss: u32,
    irs: u32,
    peer_mss: u16,
    /// The clock that the stack reads at the start of each poll.
    now: u64,
    ack_now: bool,
    /// In-order segments that came in after the last ACK, and if one came in this poll.
    unacked: u8,
    fresh: bool,
    snd_wl1: u32,
    snd_wl2: u32,
    adv_window: u32,
    /// The most window to advertise. A link that holds few frames sets it
    /// lower, so a burst from the peer does not overflow its receive ring.
    window_cap: u16,
    /// The data of the segment in `input` that is in the ring past its length.
    staged: usize,
    arp_retry_at: u64,
    /// Set by the user of the connection when the peer proved who it is. A
    /// peer that did not gets no probe. A SYN from a new peer takes its place
    /// at once if it sent no bytes, and gets an RST if it did.
    authed: bool,
    /// When set, a connection that is not `authed` this long after the
    /// handshake gets an RST. It stays across connections.
    auth_ms: ?u64,
    auth_by: u64,
    /// The address of the last peer that missed the auth deadline. Its SYNs get
    /// an RST until `locked_until`. It stays across connections.
    locked: Ip4,
    locked_until: u64,
    /// The end of the time for the answer to a keepalive probe, or `idle`
    /// when no probe is out. The SYN that caused the probe is from
    /// `waiting` at `waiting_port`, and its RST needs the ACK `waiting_ack`.
    probe_until: u64,
    waiting: Ip4,
    waiting_port: u16,
    waiting_ack: u32,

    pub fn init(self: *Conn) void {
        self.state = .closed;
        self.port = 0;
        self.iss = 0;
        self.next_iss = 0;
        self.generation = 0;
        self.auth_ms = null;
        self.locked = ipv4.any;
        self.locked_until = 0;
        self.now = 0;
        self.window_cap = max_window;
        self.staged = 0;
        self.clearConnection();
    }

    pub fn listen(self: *Conn, port: u16, iss: u32) void {
        self.port = port;
        self.next_iss = iss;
        self.toListen();
    }

    /// Aborts a connection that is not `authed` at its deadline, and locks its
    /// peer. Call it after the user read what came in, so a peer whose proof
    /// waits in `rx` is not aborted.
    pub fn checkAuth(self: *Conn, stack: anytype) void {
        switch (self.state) {
            .closed, .listen, .syn_received => return,
            .established, .close_wait, .last_ack => {},
        }
        if (self.authed or self.now < self.auth_by) return;
        self.locked = self.peer;
        self.locked_until = self.now + auth_lock_ms;
        self.abort(stack);
    }

    /// Sends an RST to the peer and goes back to listen.
    pub fn abort(self: *Conn, stack: anytype) void {
        switch (self.state) {
            .closed, .listen => return,
            .syn_received, .established, .close_wait, .last_ack => {},
        }
        sendReset(stack, self.peer, self.port, self.peer_port, self.snd_una, 0, flag.rst);
        self.toListen();
    }

    pub fn rxByte(self: *Conn) ?u8 {
        return self.rx.pop();
    }

    pub fn txFree(self: *Conn) u32 {
        return switch (self.state) {
            .established, .close_wait => @intCast(self.tx.free()),
            .closed, .listen, .syn_received, .last_ack => 0,
        };
    }

    pub fn txByte(self: *Conn, b: u8) void {
        assert(self.txFree() > 0);
        self.tx.push(b);
    }

    fn clearConnection(self: *Conn) void {
        self.peer = ipv4.any;
        self.peer_port = 0;
        self.snd_una = 0;
        self.snd_nxt = 0;
        self.rcv_nxt = 0;
        self.peer_window = 0;
        self.rx.clear();
        self.tx.clear();
        self.rto_at = idle;
        self.tries = 0;
        self.irs = 0;
        self.peer_mss = default_mss;
        self.ack_now = false;
        self.unacked = 0;
        self.fresh = false;
        self.snd_wl1 = 0;
        self.snd_wl2 = 0;
        self.adv_window = 0;
        self.arp_retry_at = 0;
        self.authed = false;
        self.auth_by = idle;
        self.probe_until = idle;
        self.waiting = ipv4.any;
        self.waiting_port = 0;
        self.waiting_ack = 0;
    }

    fn toListen(self: *Conn) void {
        self.clearConnection();
        self.state = .listen;
    }

    fn accept(self: *Conn, src: Ip4, seg: Segment) void {
        self.clearConnection();
        self.state = .syn_received;
        self.generation +%= 1;
        self.iss = self.next_iss;
        self.next_iss = self.iss +% iss_step +% @as(u32, @truncate(self.now));
        self.snd_una = self.iss;
        self.snd_nxt = self.iss;
        self.peer = src;
        self.peer_port = seg.sport;
        self.irs = seg.seq;
        self.rcv_nxt = seg.seq +% 1;
        self.peer_window = seg.window;
        self.snd_wl1 = seg.seq;
        self.snd_wl2 = self.iss;
        self.peer_mss = std.math.clamp(seg.mss orelse default_mss, min_mss, mss);
    }

    fn windowField(self: *const Conn) u16 {
        return @intCast(@min(self.rx.free(), self.window_cap));
    }

    /// The data of a segment that comes in order goes into the ring as the
    /// checksum is computed, so the data is read one time. `inputData`
    /// commits it. Other segments get the full check of `parse`.
    fn parseStaged(self: *Conn, src: Ip4, dst: Ip4, bytes: []const u8) ?Segment {
        const offset = dataOffset(bytes) orelse return null;
        const data = bytes[offset..];
        const in_order = self.state == .established and data.len > 0 and data.len <= self.rx.free() and
            std.mem.readInt(u32, bytes[4..8], .big) == self.rcv_nxt and
            std.mem.eql(u8, &src, &self.peer) and
            std.mem.readInt(u16, bytes[0..2], .big) == self.peer_port and
            std.mem.readInt(u16, bytes[2..4], .big) == self.port;
        if (!in_order) return parse(src, dst, bytes);
        const sum = self.rx.stage(data);
        const pseudo = pseudoHeader(src, dst, @intCast(bytes.len));
        // The pseudo header and the TCP header have an even length, so the data sum adds as it is.
        if (ipv4.checksum(&.{ &pseudo, bytes[0..offset] }, sum) != 0) return null;
        self.staged = data.len;
        return fields(bytes, offset);
    }

    pub fn input(self: *Conn, stack: anytype, src: Ip4, bytes: []const u8) void {
        self.staged = 0;
        const seg = self.parseStaged(src, stack.sourceIp(), bytes) orelse {
            stack.drops.tcp +%= 1;
            return;
        };
        if (self.state == .closed or seg.dport != self.port) return resetFor(stack, src, seg);
        const locked = self.now < self.locked_until and std.mem.eql(u8, &src, &self.locked);
        if (locked and seg.has(flag.syn) and !seg.has(flag.ack)) return resetFor(stack, src, seg);
        if (self.state == .listen) {
            if (seg.has(flag.rst)) return;
            if (seg.has(flag.ack)) return resetFor(stack, src, seg);
            if (seg.has(flag.syn)) self.accept(src, seg);
            return;
        }
        if (!std.mem.eql(u8, &src, &self.peer) or seg.sport != self.peer_port) {
            if (seg.has(flag.syn) and !seg.has(flag.ack) and !seg.has(flag.rst)) {
                self.synFromNewPeer(stack, src, seg);
            } else {
                resetFor(stack, src, seg);
            }
            return;
        }
        if (seg.has(flag.rst)) {
            if (seg.seq -% self.rcv_nxt < @max(self.adv_window, 1)) self.toListen();
            return;
        }
        if (seg.has(flag.syn)) {
            // A new ISN on the same port means that the peer lost the old connection.
            if (seg.seq != self.irs) return self.accept(src, seg);
            if (self.state == .syn_received) {
                self.snd_nxt = self.snd_una;
            } else {
                self.ack_now = true;
            }
            return;
        }
        if (!seg.has(flag.ack)) return;
        if (self.probe_until != idle) self.refuseWaiting(stack);
        if (!self.acceptable(seg)) return self.dupAck(stack);
        if (!self.inputAck(stack, src, seg)) return;
        self.inputData(stack, seg);
    }

    /// A live peer that is `authed` keeps its connection. The first SYN from a new peer sends a
    /// keepalive probe (RFC 1122 4.2.3.6) and is ignored. A peer that does not
    /// answer in `probe_ms` is dead, and a SYN in the next `probe_ms` takes over.
    fn synFromNewPeer(self: *Conn, stack: anytype, src: Ip4, seg: Segment) void {
        switch (self.state) {
            .closed, .listen => unreachable,
            // The current peer is in the handshake, so the new peer waits.
            .syn_received => return resetFor(stack, src, seg),
            .last_ack => return self.takeOver(stack, src, seg),
            .established, .close_wait => if (!self.authed) {
                // A peer that sent bytes can be in the middle of its HELLO.
                if (self.rcv_nxt != self.irs +% 1) return resetFor(stack, src, seg);
                return self.takeOver(stack, src, seg);
            },
        }
        // A probe that got no answer marks the peer dead for `probe_ms` only.
        // A SYN after that time sends a new probe.
        const dead = self.probe_until != idle and self.now >= self.probe_until and
            self.now - self.probe_until < probe_ms;
        if (dead) return self.takeOver(stack, src, seg);
        if (self.probe_until == idle or self.now >= self.probe_until) {
            self.probe_until = idle;
            // One before `snd_una` is outside the peer window also with data in
            // flight, so the peer must answer with an ACK.
            if (self.sendAt(stack, self.snd_una -% 1, flag.ack, no_data, null)) self.probe_until = self.now + probe_ms;
        }
        self.waiting = src;
        self.waiting_port = seg.sport;
        self.waiting_ack = seg.seq +% seg.len();
    }

    fn takeOver(self: *Conn, stack: anytype, src: Ip4, seg: Segment) void {
        sendReset(stack, self.peer, self.port, self.peer_port, self.snd_una, 0, flag.rst);
        self.accept(src, seg);
    }

    /// The current peer answered, so the SYN that caused the probe gets an RST.
    fn refuseWaiting(self: *Conn, stack: anytype) void {
        sendReset(stack, self.waiting, self.port, self.waiting_port, 0, self.waiting_ack, flag.rst | flag.ack);
        self.probe_until = idle;
    }

    /// The RFC 793 test that the segment is in the receive window. With a
    /// closed window, a segment at `rcv_nxt` still comes in for its ACK.
    fn acceptable(self: *const Conn, seg: Segment) bool {
        const window: u32 = self.windowField();
        const start = seg.seq -% self.rcv_nxt;
        if (window == 0) return start == 0;
        const len = seg.len();
        if (len == 0) return start < window;
        const end = (seg.seq +% len -% 1) -% self.rcv_nxt;
        return start < window or end < window;
    }

    /// A duplicate ACK goes at once, so the peer can count them for a fast retransmit.
    fn dupAck(self: *Conn, stack: anytype) void {
        if (self.now < self.arp_retry_at or !self.send(stack, flag.ack, no_data, null)) self.ack_now = true;
    }

    /// False when the rest of the segment must not be used.
    fn inputAck(self: *Conn, stack: anytype, src: Ip4, seg: Segment) bool {
        if (seqLt(self.snd_una, seg.ack) and !seqLt(self.snd_nxt, seg.ack)) {
            const acked = seg.ack -% self.snd_una;
            switch (self.state) {
                .closed, .listen => unreachable,
                .syn_received => {
                    self.state = .established;
                    if (self.auth_ms) |ms| self.auth_by = self.now + ms;
                },
                .established, .close_wait => self.tx.drop(acked),
                .last_ack => {
                    self.toListen();
                    return false;
                },
            }
            self.snd_una = seg.ack;
            self.tries = 0;
            self.rto_at = if (self.snd_nxt == self.snd_una) idle else self.now + rto_ms;
        } else if (self.state == .syn_received) {
            resetFor(stack, src, seg);
            return false;
        } else if (seqLt(self.snd_nxt, seg.ack)) {
            self.ack_now = true;
            return false;
        }
        // The window of an older segment or ACK must not replace a newer one.
        const newer = seqLt(self.snd_wl1, seg.seq) or (self.snd_wl1 == seg.seq and !seqLt(seg.ack, self.snd_wl2));
        if (!seqLt(seg.ack, self.snd_una) and newer) {
            self.peer_window = seg.window;
            self.snd_wl1 = seg.seq;
            self.snd_wl2 = seg.ack;
            // The peer is alive while it acks the probes into its closed window.
            if (self.peer_window == 0) self.tries = 0;
        }
        return true;
    }

    fn inputData(self: *Conn, stack: anytype, seg: Segment) void {
        const fin = seg.has(flag.fin);
        if (seg.data.len == 0 and !fin) return;
        if (self.state != .established) {
            self.ack_now = true;
            return;
        }
        var data = seg.data;
        if (seqLt(seg.seq, self.rcv_nxt)) {
            // Cut off the bytes that came before.
            const skip: usize = self.rcv_nxt -% seg.seq;
            if (skip > data.len or (skip == data.len and !fin)) return self.dupAck(stack);
            data = data[skip..];
        } else if (seg.seq != self.rcv_nxt) {
            return self.dupAck(stack);
        }
        const n = if (self.staged == data.len and data.ptr == seg.data.ptr) blk: {
            self.rx.commit(data.len);
            break :blk data.len;
        } else self.rx.write(data);
        self.rcv_nxt +%= @intCast(n);
        if (n < data.len) {
            self.ack_now = true;
            return;
        }
        if (fin) {
            self.rcv_nxt +%= 1;
            self.state = .close_wait;
            self.ack_now = true;
            return;
        }
        if (n == 0) return;
        self.unacked +|= 1;
        self.fresh = true;
        if (seg.has(flag.psh)) self.ack_now = true;
    }

    pub fn output(self: *Conn, stack: anytype) void {
        defer self.fresh = false;
        switch (self.state) {
            .closed, .listen => return,
            .syn_received, .established, .close_wait, .last_ack => {},
        }
        if (self.now < self.arp_retry_at) return;
        if (self.snd_nxt != self.snd_una and self.now >= self.rto_at) {
            self.tries += 1;
            if (self.tries >= max_tries) {
                sendReset(stack, self.peer, self.port, self.peer_port, self.snd_una, 0, flag.rst);
                self.toListen();
                return;
            }
            self.snd_nxt = self.snd_una;
        }
        switch (self.state) {
            .closed, .listen => unreachable,
            .syn_received => if (self.snd_nxt == self.snd_una) {
                if (self.send(stack, flag.syn | flag.ack, no_data, self.peer_mss)) self.advance(1);
            },
            .established => self.sendData(stack),
            .close_wait => {
                self.sendData(stack);
                // The FIN waits until the server reads all and the peer acks all.
                if (self.tx.len == 0 and self.rx.len == 0 and self.send(stack, flag.fin | flag.ack, no_data, null)) {
                    self.advance(1);
                    self.state = .last_ack;
                }
            },
            .last_ack => if (self.snd_nxt == self.snd_una) {
                if (self.send(stack, flag.fin | flag.ack, no_data, null)) self.advance(1);
            },
        }
        if (self.ackDue()) _ = self.send(stack, flag.ack, no_data, null);
    }

    fn sendData(self: *Conn, stack: anytype) void {
        const limit = @min(self.peer_window, max_in_flight * @as(u32, self.peer_mss));
        var segments: usize = 0;
        while (segments < max_in_flight) : (segments += 1) {
            const flight = self.snd_nxt -% self.snd_una;
            const unsent = @as(u32, @intCast(self.tx.len)) - flight;
            if (unsent == 0) return;
            var room = limit -| flight;
            // A probe of one byte into a closed window, so a lost window update does not stop the connection.
            if (room == 0 and flight == 0) room = 1;
            if (room == 0) return;
            const n = @min(unsent, room, self.peer_mss);
            const flags = if (n == unsent) flag.ack | flag.psh else flag.ack;
            if (!self.send(stack, flags, self.tx.slices(flight, n), null)) return;
            self.advance(n);
        }
    }

    fn advance(self: *Conn, n: u32) void {
        if (self.snd_nxt == self.snd_una) self.rto_at = self.now + rto_ms;
        self.snd_nxt +%= n;
    }

    fn ackDue(self: *Conn) bool {
        if (self.ack_now or self.unacked >= 2) return true;
        if (self.unacked == 1 and !self.fresh) return true;
        // A window update when the window opens past two segments or past half the cap.
        const window = self.windowField();
        return (self.adv_window < 2 * mss and window >= 2 * mss) or
            (self.adv_window < self.window_cap / 2 and window >= self.window_cap / 2);
    }

    /// Sends a segment at `snd_nxt` with the ACK of `rcv_nxt`.
    fn send(self: *Conn, stack: anytype, flags: u8, data: [2][]const u8, mss_option: ?u16) bool {
        return self.sendAt(stack, self.snd_nxt, flags, data, mss_option);
    }

    fn sendAt(self: *Conn, stack: anytype, seq: u32, flags: u8, data: [2][]const u8, mss_option: ?u16) bool {
        var buf: [header_len + 4]u8 = undefined;
        const window = self.windowField();
        const header = writeHeader(&buf, stack.sourceIp(), self.peer, .{
            .sport = self.port,
            .dport = self.peer_port,
            .seq = seq,
            .ack = self.rcv_nxt,
            .flags = flags,
            .window = window,
            .mss = mss_option,
        }, data);
        const drops = stack.drops.tx;
        if (!stack.sendIp(self.peer, protocol, &.{ header, data[0], data[1] })) {
            // Each ARP miss sends one ARP request, so wait before the next try.
            // A full link tries again on the next poll.
            if (stack.drops.tx == drops) self.arp_retry_at = self.now + arp_retry_ms;
            return false;
        }
        self.ack_now = false;
        self.unacked = 0;
        self.adv_window = window;
        return true;
    }
};

const testing = std.testing;
const core = @import("core.zig");
const eth = @import("eth.zig");
const FakeLink = @import("fake_link.zig").FakeLink;

const TestStack = core.Stack(*FakeLink);
const our_mac: eth.Mac = .{ 0x02, 0, 0, 0, 0, 0x01 };
const peer_mac: eth.Mac = .{ 0x02, 0, 0, 0, 0, 0x10 };
const our_ip: Ip4 = .{ 10, 0, 0, 2 };
const peer_ip: Ip4 = .{ 10, 0, 0, 5 };
const our_port = 7700;
const our_iss: u32 = 1000;
// Near the top of the sequence space, so the tests cross the wrap.
const peer_iss: u32 = 0xffff_f000;

var clock: u64 = 0;

fn readClock() u64 {
    return clock;
}

fn pattern(i: usize) u8 {
    return @truncate(i % 251);
}

/// The other end of the connection, as a test drives it.
const Peer = struct {
    link: FakeLink = .{},
    stack: TestStack = undefined,
    ip: Ip4 = peer_ip,
    port: u16 = 40000,
    /// The next sequence number that the peer sends.
    snd: u32 = peer_iss,
    /// The next sequence number that the peer wants from us.
    rcv: u32 = 0,
    window: u16 = max_window,
    /// The last ACK and window from us.
    acked: u32 = 0,
    our_window: u16 = 0,

    fn init(self: *Peer) void {
        clock = 0;
        self.stack.init(&self.link, our_mac, readClock);
        self.stack.cfg = .{ .ip = our_ip, .prefix = 24, .gw = .{ 10, 0, 0, 1 } };
        self.stack.tcp.listen(our_port, our_iss);
    }

    fn segment(self: *Peer, dport: u16, flags: u8, seq: u32, data: []const u8, mss_option: ?u16) void {
        var buf: [eth.max_frame]u8 = undefined;
        var header_buf: [header_len + 4]u8 = undefined;
        const header = writeHeader(&header_buf, self.ip, our_ip, .{
            .sport = self.port,
            .dport = dport,
            .seq = seq,
            .ack = self.rcv,
            .flags = flags,
            .window = self.window,
            .mss = mss_option,
        }, .{ data, &.{} });
        const at = eth.header_len + ipv4.header_len;
        @memcpy(buf[at..][0..header.len], header);
        @memcpy(buf[at + header.len ..][0..data.len], data);
        const len = header.len + data.len;
        eth.writeHeader(buf[0..eth.header_len], our_mac, peer_mac, .ipv4);
        ipv4.writeHeader(buf[eth.header_len..][0..ipv4.header_len], self.ip, our_ip, protocol, @intCast(len), 1);
        assert(self.link.deliver(buf[0 .. at + len]));
    }

    /// Sends at `snd` and moves `snd` past the segment.
    fn send(self: *Peer, flags: u8, data: []const u8) void {
        self.segment(our_port, flags, self.snd, data, null);
        self.snd +%= @intCast(data.len);
        if (flags & (flag.syn | flag.fin) != 0) self.snd +%= 1;
    }

    /// The next segment from us. The data stays good until 32 more frames are sent.
    fn take(self: *Peer) ?Segment {
        const frame = eth.parse(self.link.take() orelse return null).?;
        assert(std.mem.eql(u8, &frame.dst, &peer_mac));
        const packet = ipv4.parse(frame.payload) catch unreachable;
        assert(packet.protocol == .tcp);
        const seg = parse(packet.src, packet.dst, packet.payload).?;
        if (seg.has(flag.ack)) {
            self.acked = seg.ack;
            self.our_window = seg.window;
        }
        return seg;
    }

    fn connect(self: *Peer, mss_option: u16) !void {
        self.segment(our_port, flag.syn, self.snd, "", mss_option);
        self.snd +%= 1;
        self.stack.poll();
        const syn_ack = self.take().?;
        try testing.expectEqual(flag.syn | flag.ack, syn_ack.flags);
        try testing.expectEqual(self.snd, syn_ack.ack);
        self.rcv = syn_ack.seq +% 1;
        self.send(flag.ack, "");
        self.stack.poll();
        try testing.expectEqual(State.established, self.stack.tcp.state);
        try testing.expectEqual(null, self.take());
    }

    fn conn(self: *Peer) *Conn {
        return &self.stack.tcp;
    }
};

test "a SYN gets a SYN-ACK with our MSS and the free window, and the ACK makes a connection" {
    var peer: Peer = .{};
    peer.init();
    peer.segment(our_port, flag.syn, peer.snd, "", 1400);
    peer.stack.poll();
    try testing.expectEqual(State.syn_received, peer.conn().state);
    const syn_ack = peer.take().?;
    try testing.expectEqual(flag.syn | flag.ack, syn_ack.flags);
    try testing.expectEqual(our_iss, syn_ack.seq);
    try testing.expectEqual(peer_iss +% 1, syn_ack.ack);
    try testing.expectEqual(@as(?u16, 1400), syn_ack.mss);
    try testing.expectEqual(@as(u16, max_window), syn_ack.window);
    try testing.expectEqual(@as(u16, our_port), syn_ack.sport);
    try testing.expectEqual(@as(u16, 40000), syn_ack.dport);
    try testing.expectEqual(null, peer.take());

    peer.snd +%= 1;
    peer.rcv = our_iss +% 1;
    peer.send(flag.ack, "");
    peer.stack.poll();
    try testing.expectEqual(State.established, peer.conn().state);
    try testing.expectEqual(@as(u32, 1), peer.conn().generation);
    try testing.expectEqual(@as(u16, 1400), peer.conn().peer_mss);
    try testing.expectEqual(our_iss +% 1, peer.conn().snd_una);
    try testing.expectEqual(null, peer.take());
}

test "100 KiB in order comes out of rxByte and the window opens again" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    const total = 100 * 1024;
    var sent: usize = 0;
    var got: usize = 0;
    var closed_window = false;
    var reopened = false;
    var rounds: usize = 0;
    while (got < total) : (rounds += 1) {
        try testing.expect(rounds < 200);
        var frames: usize = 0;
        while (frames < 16 and sent < total) : (frames += 1) {
            const right = peer.acked +% peer.our_window;
            const room: usize = right -% peer.snd;
            const n = @min(mss, total - sent, room);
            if (n == 0) break;
            var data: [mss]u8 = undefined;
            for (data[0..n], 0..) |*byte, i| byte.* = pattern(sent + i);
            peer.send(if (sent + n == total) flag.ack | flag.psh else flag.ack, data[0..n]);
            sent += n;
        }
        peer.stack.poll();
        peer.stack.poll();
        while (peer.take()) |seg| try testing.expectEqual(@as(usize, 0), seg.data.len);
        try testing.expectEqual(peer.snd, peer.acked);

        if (!closed_window) {
            // Do not read until the window is nearly shut.
            if (peer.our_window >= 2 * mss) continue;
            closed_window = true;
            try testing.expect(peer.conn().rx.len > rx_window - 2 * mss);
        }
        while (peer.conn().rxByte()) |byte| : (got += 1) try testing.expectEqual(pattern(got), byte);
        peer.stack.poll();
        while (peer.take()) |seg| try testing.expectEqual(@as(usize, 0), seg.data.len);
        if (!reopened) {
            try testing.expectEqual(@as(u16, max_window), peer.our_window);
            reopened = true;
        }
    }
    try testing.expect(closed_window and reopened);
    try testing.expectEqual(@as(usize, total), got);
    try testing.expectEqual(peer.snd, peer.conn().rcv_nxt);
}

test "the advertised window stays at the cap while the ring has more room" {
    var peer: Peer = .{};
    peer.init();
    const cap = 4 * mss;
    peer.conn().window_cap = cap;
    try peer.connect(mss);
    try testing.expectEqual(@as(u16, cap), peer.our_window);
    var data: [mss]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = pattern(i);
    for (0..4) |_| peer.send(flag.ack, &data);
    peer.stack.poll();
    while (peer.take()) |_| {}
    try testing.expectEqual(peer.snd, peer.acked);
    try testing.expectEqual(@as(u16, cap), peer.our_window);
    try testing.expectEqual(@as(usize, cap), peer.conn().rx.len);
}

test "an in-order segment with a bad checksum does not reach the ring" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    var data: [mss]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = pattern(i);
    peer.segment(our_port, flag.ack, peer.snd, &data, null);
    const q = &peer.link.in;
    const slot = (q.head + q.count - 1) % FakeLink.capacity;
    q.bufs[slot][q.lens[slot] - 1] ^= 0x40;
    peer.stack.poll();
    try testing.expectEqual(@as(usize, 0), peer.conn().rx.len);
    try testing.expectEqual(@as(u32, 1), peer.stack.drops.tcp);

    peer.send(flag.ack, &data);
    peer.stack.poll();
    try testing.expectEqual(@as(usize, mss), peer.conn().rx.len);
    for (0..mss) |i| try testing.expectEqual(pattern(i), peer.conn().rxByte().?);
}

test "a lost segment repeats the ACK and the data comes out in order when it comes again" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    var data: [4000]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = pattern(i);
    const start = peer.snd;

    peer.send(flag.ack, data[0..1000]);
    peer.stack.poll();
    try testing.expectEqual(null, peer.take());
    // The second segment is lost.
    peer.snd +%= 1000;
    peer.send(flag.ack, data[2000..3000]);
    peer.stack.poll();
    try testing.expectEqual(start +% 1000, peer.take().?.ack);
    peer.send(flag.ack | flag.psh, data[3000..4000]);
    peer.stack.poll();
    try testing.expectEqual(start +% 1000, peer.take().?.ack);
    try testing.expectEqual(null, peer.take());

    peer.snd = start +% 1000;
    peer.send(flag.ack, data[1000..2000]);
    peer.send(flag.ack, data[2000..3000]);
    peer.send(flag.ack | flag.psh, data[3000..4000]);
    peer.stack.poll();
    try testing.expectEqual(start +% 4000, peer.take().?.ack);
    try testing.expectEqual(null, peer.take());
    for (data) |expected| try testing.expectEqual(expected, peer.conn().rxByte().?);
    try testing.expectEqual(null, peer.conn().rxByte());
}

test "out of order data is dropped and the ACK is sent again" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    const start = peer.snd;
    peer.segment(our_port, flag.ack | flag.psh, start +% 500, "late", null);
    peer.stack.poll();
    const ack = peer.take().?;
    try testing.expectEqual(start, ack.ack);
    try testing.expectEqual(@as(u16, max_window), ack.window);
    try testing.expectEqual(null, peer.conn().rxByte());
    try testing.expectEqual(start, peer.conn().rcv_nxt);

    // Bytes that came before are cut off, and only the new bytes go in.
    peer.send(flag.ack | flag.psh, "ab");
    peer.segment(our_port, flag.ack | flag.psh, start, "abcd", null);
    peer.stack.poll();
    try testing.expectEqual(start +% 4, peer.take().?.ack);
    for ("abcd") |expected| try testing.expectEqual(expected, peer.conn().rxByte().?);
    try testing.expectEqual(null, peer.conn().rxByte());
}

test "10 KiB from txByte goes out in MSS segments and 8 lost ACKs end in a reset and listen" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    const total = 10 * 1024;
    for (0..total) |i| peer.conn().txByte(pattern(i));
    try testing.expectEqual(@as(u32, tx_buf_len - total), peer.conn().txFree());

    var tries: usize = 0;
    while (tries < max_tries) : (tries += 1) {
        if (tries > 0) clock += 199;
        peer.stack.poll();
        if (tries > 0) {
            // The timer has not run out yet.
            try testing.expectEqual(null, peer.take());
            clock += 1;
            peer.stack.poll();
        }
        var at: usize = 0;
        var segments: usize = 0;
        while (peer.take()) |seg| : (segments += 1) {
            try testing.expectEqual(our_iss +% 1 +% @as(u32, @intCast(at)), seg.seq);
            try testing.expectEqual(@min(mss, total - at), seg.data.len);
            try testing.expectEqual(at + seg.data.len == total, seg.has(flag.psh));
            for (seg.data, at..) |byte, i| try testing.expectEqual(pattern(i), byte);
            at += seg.data.len;
        }
        try testing.expectEqual(@as(usize, 8), segments);
        try testing.expectEqual(@as(usize, total), at);
    }
    try testing.expectEqual(State.established, peer.conn().state);
    clock += 200;
    peer.stack.poll();
    const reset = peer.take().?;
    try testing.expectEqual(flag.rst, reset.flags);
    // The peer acked nothing, so its rcv_nxt is our snd_una and an RFC 5961 peer takes this reset.
    try testing.expectEqual(peer.rcv, reset.seq);
    try testing.expectEqual(our_iss +% 1, reset.seq);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(State.listen, peer.conn().state);
    try testing.expectEqual(@as(u32, 0), peer.conn().txFree());
}

test "a peer MSS below ours sets the segment size" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(1000);
    for (0..2500) |i| peer.conn().txByte(pattern(i));
    peer.stack.poll();
    try testing.expectEqual(@as(usize, 1000), peer.take().?.data.len);
    try testing.expectEqual(@as(usize, 1000), peer.take().?.data.len);
    try testing.expectEqual(@as(usize, 500), peer.take().?.data.len);
    try testing.expectEqual(null, peer.take());
}

test "a full peer window stops the data and its ACK sends the rest" {
    var peer: Peer = .{};
    peer.init();
    peer.window = 3000;
    try peer.connect(mss);
    for (0..5000) |i| peer.conn().txByte(pattern(i));
    peer.stack.poll();
    try testing.expectEqual(@as(usize, mss), peer.take().?.data.len);
    try testing.expectEqual(@as(usize, mss), peer.take().?.data.len);
    try testing.expectEqual(@as(usize, 3000 - 2 * mss), peer.take().?.data.len);
    try testing.expectEqual(null, peer.take());

    peer.rcv = our_iss +% 1 +% 3000;
    peer.send(flag.ack, "");
    peer.stack.poll();
    const next = peer.take().?;
    try testing.expectEqual(our_iss +% 1 +% 3000, next.seq);
    try testing.expectEqual(@as(usize, mss), next.data.len);
    try testing.expectEqual(@as(usize, 2000 - mss), peer.take().?.data.len);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(@as(usize, 5000 - 3000), peer.conn().tx.len);
}

test "a closed peer window gets a probe of one byte" {
    var peer: Peer = .{};
    peer.init();
    peer.window = 0;
    try peer.connect(mss);
    for (0..10) |i| peer.conn().txByte(pattern(i));
    peer.stack.poll();
    try testing.expectEqual(@as(usize, 1), peer.take().?.data.len);
    try testing.expectEqual(null, peer.take());
}

test "an RST in the window goes back to listen and one outside is ignored" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.segment(our_port, flag.rst, peer.snd +% rx_window, "", null);
    peer.stack.poll();
    try testing.expectEqual(State.established, peer.conn().state);
    peer.segment(our_port, flag.rst, peer.snd, "", null);
    peer.stack.poll();
    try testing.expectEqual(State.listen, peer.conn().state);
    try testing.expectEqual(null, peer.take());
}

test "a segment to a port with no listener gets an RST by the RFC 793 rules" {
    var peer: Peer = .{};
    peer.init();
    peer.segment(9999, flag.syn, peer_iss, "", mss);
    peer.stack.poll();
    const to_syn = peer.take().?;
    try testing.expectEqual(flag.rst | flag.ack, to_syn.flags);
    try testing.expectEqual(@as(u32, 0), to_syn.seq);
    try testing.expectEqual(peer_iss +% 1, to_syn.ack);

    peer.rcv = 0x1234;
    peer.segment(9999, flag.ack, peer_iss, "abc", null);
    peer.stack.poll();
    const to_ack = peer.take().?;
    try testing.expectEqual(flag.rst, to_ack.flags);
    try testing.expectEqual(@as(u32, 0x1234), to_ack.seq);

    peer.segment(9999, flag.rst, peer_iss, "", null);
    peer.stack.poll();
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(State.listen, peer.conn().state);
}

/// A SYN from port 40001 while the peer at 40000 has the connection.
fn synFromNewPort(peer: *Peer, seq: u32) void {
    peer.port = 40001;
    peer.segment(our_port, flag.syn, seq, "", mss);
    peer.port = 40000;
    peer.stack.poll();
}

fn expectProbe(peer: *Peer, old_snd: u32) !void {
    const probe = peer.take().?;
    try testing.expectEqual(flag.ack, probe.flags);
    try testing.expectEqual(@as(u16, 40000), probe.dport);
    try testing.expectEqual(peer.conn().snd_una -% 1, probe.seq);
    try testing.expectEqual(old_snd, probe.ack);
    try testing.expectEqual(@as(usize, 0), probe.data.len);
}

test "a SYN from a new peer port probes the old peer, and its ACK keeps the connection and resets the new peer" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.conn().authed = true;
    const new_iss: u32 = 0x7000_0000;
    synFromNewPort(&peer, new_iss);
    try expectProbe(&peer, peer.snd);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(@as(u32, 1), peer.conn().generation);

    // The old peer answers the probe with a duplicate ACK.
    peer.send(flag.ack, "");
    peer.stack.poll();
    const reset = peer.take().?;
    try testing.expectEqual(flag.rst | flag.ack, reset.flags);
    try testing.expectEqual(@as(u16, 40001), reset.dport);
    try testing.expectEqual(new_iss +% 1, reset.ack);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(State.established, peer.conn().state);
    try testing.expectEqual(@as(u16, 40000), peer.conn().peer_port);
    try testing.expectEqual(@as(u32, 1), peer.conn().generation);

    // The probe is done, so a SYN after the probe time sends a new probe.
    clock += probe_ms;
    synFromNewPort(&peer, new_iss);
    try expectProbe(&peer, peer.snd);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(@as(u32, 1), peer.conn().generation);
}

test "an old peer that does not answer the probe in 1 s is taken over on the next SYN" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.conn().authed = true;
    // Data in flight shows that the reset has `snd_una` and that the takeover drops the send buffer.
    peer.conn().txByte('x');
    peer.stack.poll();
    _ = peer.take().?;
    const old_snd = peer.snd;
    const new_iss: u32 = 0x7000_0000;
    clock = 5;
    synFromNewPort(&peer, new_iss);
    try expectProbe(&peer, old_snd);

    clock = 5 + probe_ms - 1;
    synFromNewPort(&peer, new_iss);
    // Only the retransmission of the data goes out.
    while (peer.take()) |seg| try testing.expectEqual(flag.ack | flag.psh, seg.flags);
    try testing.expectEqual(@as(u32, 1), peer.conn().generation);

    clock = 5 + probe_ms;
    synFromNewPort(&peer, new_iss);
    const reset = peer.take().?;
    try testing.expectEqual(flag.rst, reset.flags);
    try testing.expectEqual(@as(u16, 40000), reset.dport);
    try testing.expectEqual(our_iss +% 1, reset.seq);
    const syn_ack = peer.take().?;
    try testing.expectEqual(flag.syn | flag.ack, syn_ack.flags);
    try testing.expectEqual(@as(u16, 40001), syn_ack.dport);
    try testing.expectEqual(our_iss +% iss_step, syn_ack.seq);
    try testing.expectEqual(new_iss +% 1, syn_ack.ack);
    try testing.expectEqual(@as(u32, 2), peer.conn().generation);
    try testing.expectEqual(@as(usize, 0), peer.conn().tx.len);
    try testing.expectEqual(null, peer.take());

    peer.port = 40001;
    peer.snd = new_iss +% 1;
    peer.rcv = syn_ack.seq +% 1;
    peer.send(flag.ack, "");
    peer.stack.poll();
    try testing.expectEqual(State.established, peer.conn().state);
    try testing.expectEqual(@as(u16, 40001), peer.conn().peer_port);

    // The old peer gets a reset for its late data.
    peer.port = 40000;
    peer.segment(our_port, flag.ack, old_snd, "old", null);
    peer.stack.poll();
    const stale = peer.take().?;
    try testing.expectEqual(flag.rst, stale.flags);
    try testing.expectEqual(@as(u16, 40000), stale.dport);
    try testing.expectEqual(State.established, peer.conn().state);
}

test "an RST from the old peer after the probe lets the next SYN take over" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.conn().authed = true;
    const new_iss: u32 = 0x7000_0000;
    synFromNewPort(&peer, new_iss);
    try expectProbe(&peer, peer.snd);

    // The RFC 793 reset of a peer that lost the connection has the ACK of the probe as its sequence number.
    peer.segment(our_port, flag.rst, peer.snd, "", null);
    peer.stack.poll();
    try testing.expectEqual(State.listen, peer.conn().state);
    try testing.expectEqual(null, peer.take());

    synFromNewPort(&peer, new_iss);
    const syn_ack = peer.take().?;
    try testing.expectEqual(flag.syn | flag.ack, syn_ack.flags);
    try testing.expectEqual(@as(u16, 40001), syn_ack.dport);
    try testing.expectEqual(@as(u32, 2), peer.conn().generation);
    try testing.expectEqual(null, peer.take());
}

test "a SYN with a new ISN from the same peer port takes over at once" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.segment(our_port, flag.syn, 0x7000_0000, "", mss);
    peer.stack.poll();
    const syn_ack = peer.take().?;
    try testing.expectEqual(flag.syn | flag.ack, syn_ack.flags);
    try testing.expectEqual(@as(u32, 0x7000_0001), syn_ack.ack);
    try testing.expectEqual(@as(u32, 2), peer.conn().generation);
    try testing.expectEqual(null, peer.take());
}

test "a SYN from a new peer port in syn_received gets an RST and the handshake goes on" {
    var peer: Peer = .{};
    peer.init();
    peer.segment(our_port, flag.syn, peer_iss, "", mss);
    peer.stack.poll();
    _ = peer.take().?;
    synFromNewPort(&peer, 0x7000_0000);
    const reset = peer.take().?;
    try testing.expectEqual(flag.rst | flag.ack, reset.flags);
    try testing.expectEqual(@as(u16, 40001), reset.dport);
    try testing.expectEqual(@as(u32, 0x7000_0001), reset.ack);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(State.syn_received, peer.conn().state);
    try testing.expectEqual(@as(u16, 40000), peer.conn().peer_port);
    try testing.expectEqual(@as(u32, 1), peer.conn().generation);
}

test "a SYN long after a probe with no answer sends a new probe and does not take over" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.conn().authed = true;
    const new_iss: u32 = 0x7000_0000;
    synFromNewPort(&peer, new_iss);
    try expectProbe(&peer, peer.snd);

    clock += 2 * probe_ms;
    synFromNewPort(&peer, new_iss);
    try expectProbe(&peer, peer.snd);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(@as(u32, 1), peer.conn().generation);

    // The new probe gets the full time again.
    clock += probe_ms - 1;
    synFromNewPort(&peer, new_iss);
    try testing.expectEqual(null, peer.take());
    clock += 1;
    synFromNewPort(&peer, new_iss);
    try testing.expectEqual(flag.rst, peer.take().?.flags);
    try testing.expectEqual(flag.syn | flag.ack, peer.take().?.flags);
    try testing.expectEqual(@as(u32, 2), peer.conn().generation);
}

test "abort sends an RST at snd_una and goes back to listen" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.conn().txByte('x');
    peer.stack.poll();
    _ = peer.take().?;
    peer.conn().abort(&peer.stack);
    const reset = peer.take().?;
    try testing.expectEqual(flag.rst, reset.flags);
    try testing.expectEqual(our_iss +% 1, reset.seq);
    try testing.expectEqual(State.listen, peer.conn().state);
    try testing.expectEqual(@as(u32, 0), peer.conn().txFree());
}

test "a SYN that comes again in syn_received gets the SYN-ACK again" {
    var peer: Peer = .{};
    peer.init();
    peer.segment(our_port, flag.syn, peer_iss, "", mss);
    peer.stack.poll();
    const first = peer.take().?;
    peer.segment(our_port, flag.syn, peer_iss, "", mss);
    peer.stack.poll();
    const again = peer.take().?;
    try testing.expectEqual(first.seq, again.seq);
    try testing.expectEqual(flag.syn | flag.ack, again.flags);
    try testing.expectEqual(@as(u32, 1), peer.conn().generation);
}

test "a FIN goes to close_wait, our FIN waits for the reads, and its ACK goes back to listen" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.send(flag.ack | flag.psh | flag.fin, "hi");
    peer.stack.poll();
    const ack = peer.take().?;
    try testing.expectEqual(flag.ack, ack.flags);
    try testing.expectEqual(peer.snd, ack.ack);
    try testing.expectEqual(State.close_wait, peer.conn().state);
    try testing.expectEqual(null, peer.take());

    try testing.expectEqual(@as(u8, 'h'), peer.conn().rxByte().?);
    try testing.expectEqual(@as(u8, 'i'), peer.conn().rxByte().?);
    peer.stack.poll();
    const fin = peer.take().?;
    try testing.expectEqual(flag.fin | flag.ack, fin.flags);
    try testing.expectEqual(our_iss +% 1, fin.seq);
    try testing.expectEqual(State.last_ack, peer.conn().state);

    peer.rcv = fin.seq +% 1;
    peer.send(flag.ack, "");
    peer.stack.poll();
    try testing.expectEqual(State.listen, peer.conn().state);
    try testing.expectEqual(null, peer.take());
}

test "one segment gets its ACK on the next poll with no new segment, a push and a second segment get an ACK at once" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.send(flag.ack, "one");
    peer.stack.poll();
    try testing.expectEqual(null, peer.take());
    // No time passes: the empty poll alone sends the ACK.
    peer.stack.poll();
    try testing.expectEqual(peer.snd, peer.take().?.ack);

    peer.send(flag.ack, "two");
    peer.send(flag.ack, "three");
    peer.stack.poll();
    try testing.expectEqual(peer.snd, peer.take().?.ack);
    try testing.expectEqual(null, peer.take());

    peer.send(flag.ack | flag.psh, "four");
    peer.stack.poll();
    try testing.expectEqual(peer.snd, peer.take().?.ack);
    try testing.expectEqual(null, peer.take());
}

test "an ARP miss sends one request and waits 100 ms before the next try" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.stack.arp = .{};
    peer.conn().txByte('x');
    peer.stack.poll();
    try testing.expectEqual(@as(usize, 1), peer.link.sentCount());
    try testing.expectEqual(eth.EtherType.arp, eth.parse(peer.link.take().?).?.type);
    clock += arp_retry_ms - 1;
    peer.stack.poll();
    try testing.expectEqual(@as(usize, 0), peer.link.sentCount());
    clock += 1;
    peer.stack.poll();
    try testing.expectEqual(eth.EtherType.arp, eth.parse(peer.link.take().?).?.type);
    try testing.expectEqual(@as(usize, 0), peer.link.sentCount());

    peer.stack.arp.learn(peer_ip, peer_mac);
    clock += arp_retry_ms;
    peer.stack.poll();
    try testing.expectEqualStrings("x", peer.take().?.data);
}

test "a bad checksum is dropped and counted" {
    var peer: Peer = .{};
    peer.init();
    peer.segment(our_port, flag.syn, peer_iss, "", mss);
    peer.link.in.bufs[0][eth.header_len + ipv4.header_len + 4] ^= 0x01;
    peer.stack.poll();
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(@as(u32, 1), peer.stack.drops.tcp);
    try testing.expectEqual(State.listen, peer.conn().state);
}

test "the sequence compare wraps" {
    try testing.expect(seqLt(0xffff_fff0, 0x10));
    try testing.expect(!seqLt(0x10, 0xffff_fff0));
    try testing.expect(!seqLt(5, 5));
}

test "the ring wraps and gives two slices" {
    var ring: Ring(8) = undefined;
    ring.clear();
    try testing.expectEqual(@as(usize, 6), ring.write("abcdef"));
    ring.drop(5);
    try testing.expectEqual(@as(usize, 7), ring.write("ghijklmnop"));
    try testing.expectEqual(@as(usize, 0), ring.free());
    const parts = ring.slices(1, 6);
    try testing.expectEqualStrings("gh", parts[0]);
    try testing.expectEqualStrings("ijkl", parts[1]);
    try testing.expectEqual(@as(u8, 'f'), ring.pop().?);
}

test "at most 8 segments are in flight and an ACK lets more go" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    for (0..10 * mss) |i| peer.conn().txByte(pattern(i));
    peer.stack.poll();
    try testing.expectEqual(@as(usize, max_in_flight), peer.link.sentCount());
    while (peer.take()) |_| {}
    peer.rcv = our_iss +% 1 +% mss;
    peer.send(flag.ack, "");
    peer.stack.poll();
    try testing.expectEqual(our_iss +% 1 +% 8 * mss, peer.take().?.seq);
    try testing.expectEqual(null, peer.take());
}

test "three out of order segments in one poll give three duplicate ACKs" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    const start = peer.snd;
    peer.segment(our_port, flag.ack, start +% 100, "b", null);
    peer.segment(our_port, flag.ack, start +% 200, "c", null);
    peer.segment(our_port, flag.ack, start +% 300, "d", null);
    peer.stack.poll();
    var acks: usize = 0;
    while (peer.take()) |seg| : (acks += 1) try testing.expectEqual(start, seg.ack);
    try testing.expectEqual(@as(usize, 3), acks);
}

test "a stale segment with a bogus ACK gets a duplicate ACK and its ACK is not used" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    for (0..100) |i| peer.conn().txByte(pattern(i));
    peer.stack.poll();
    _ = peer.take().?;
    const start = peer.snd;
    peer.rcv = our_iss +% 1 +% 100;
    peer.window = 7;
    peer.segment(our_port, flag.ack, start -% 5000, "old", null);
    peer.stack.poll();
    const ack = peer.take().?;
    try testing.expectEqual(start, ack.ack);
    try testing.expectEqual(@as(usize, 0), ack.data.len);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(our_iss +% 1, peer.conn().snd_una);
    try testing.expectEqual(@as(usize, 100), peer.conn().tx.len);
    try testing.expectEqual(@as(u32, max_window), peer.conn().peer_window);
    try testing.expectEqual(null, peer.conn().rxByte());
}

test "an older segment that comes late does not change the peer window" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    const start = peer.snd;
    peer.window = 30000;
    peer.send(flag.ack | flag.psh, "ab");
    peer.send(flag.ack | flag.psh, "cd");
    peer.window = 1000;
    peer.segment(our_port, flag.ack | flag.psh, start, "abcde", null);
    peer.stack.poll();
    try testing.expectEqual(@as(u32, 30000), peer.conn().peer_window);
    try testing.expectEqual(start +% 5, peer.conn().rcv_nxt);
    for ("abcde") |expected| try testing.expectEqual(expected, peer.conn().rxByte().?);
}

test "a SYN from a new peer port takes over at once when the old peer is not authed" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    synFromNewPort(&peer, 0x7000_0000);
    const reset = peer.take().?;
    try testing.expectEqual(flag.rst, reset.flags);
    try testing.expectEqual(@as(u16, 40000), reset.dport);
    const syn_ack = peer.take().?;
    try testing.expectEqual(flag.syn | flag.ack, syn_ack.flags);
    try testing.expectEqual(@as(u16, 40001), syn_ack.dport);
    try testing.expectEqual(@as(u32, 2), peer.conn().generation);
    // The new connection is not authed until its user says so.
    try testing.expect(!peer.conn().authed);
}

test "a connection that is not authed in auth_ms gets an RST, and an authed one stays" {
    var peer: Peer = .{};
    peer.init();
    peer.conn().auth_ms = 2000;
    try peer.connect(mss);
    clock = 1999;
    peer.stack.poll();
    peer.conn().checkAuth(&peer.stack);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(State.established, peer.conn().state);
    clock = 2000;
    peer.stack.poll();
    peer.conn().checkAuth(&peer.stack);
    const reset = peer.take().?;
    try testing.expectEqual(flag.rst, reset.flags);
    try testing.expectEqual(State.listen, peer.conn().state);

    // The peer that missed the deadline is locked, so another address connects.
    peer.ip = .{ 10, 0, 0, 6 };
    peer.snd = 0x7000_0000;
    try peer.connect(mss);
    peer.conn().authed = true;
    clock = 10_000;
    peer.stack.poll();
    peer.conn().checkAuth(&peer.stack);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(State.established, peer.conn().state);
}

test "a SYN from a new peer port gets an RST when the old peer sent bytes but is not authed" {
    var peer: Peer = .{};
    peer.init();
    try peer.connect(mss);
    peer.send(flag.ack | flag.psh, "HE");
    peer.stack.poll();
    _ = peer.take().?;
    synFromNewPort(&peer, 0x7000_0000);
    const reset = peer.take().?;
    try testing.expectEqual(flag.rst | flag.ack, reset.flags);
    try testing.expectEqual(@as(u16, 40001), reset.dport);
    try testing.expectEqual(@as(u32, 0x7000_0001), reset.ack);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(State.established, peer.conn().state);
    try testing.expectEqual(@as(u16, 40000), peer.conn().peer_port);
    try testing.expectEqual(@as(u32, 1), peer.conn().generation);
}

test "a peer that misses the auth deadline gets an RST for each SYN for 5 s, and another address connects at once" {
    var peer: Peer = .{};
    peer.init();
    peer.conn().auth_ms = 2000;
    try peer.connect(mss);
    clock = 2000;
    peer.stack.poll();
    peer.conn().checkAuth(&peer.stack);
    try testing.expectEqual(flag.rst, peer.take().?.flags);
    try testing.expectEqual(State.listen, peer.conn().state);

    clock = 2000 + auth_lock_ms - 1;
    peer.port = 40001;
    peer.segment(our_port, flag.syn, 0x7000_0000, "", mss);
    peer.stack.poll();
    const refused = peer.take().?;
    try testing.expectEqual(flag.rst | flag.ack, refused.flags);
    try testing.expectEqual(@as(u32, 0x7000_0001), refused.ack);
    try testing.expectEqual(State.listen, peer.conn().state);
    try testing.expectEqual(@as(u32, 1), peer.conn().generation);

    peer.ip = .{ 10, 0, 0, 6 };
    peer.snd = 0x7100_0000;
    try peer.connect(mss);
    try testing.expectEqual(@as(u32, 2), peer.conn().generation);

    // The lock also holds while another peer has the connection.
    peer.ip = peer_ip;
    peer.port = 40002;
    peer.segment(our_port, flag.syn, 0x7200_0000, "", mss);
    peer.stack.poll();
    try testing.expectEqual(flag.rst | flag.ack, peer.take().?.flags);
    try testing.expectEqual(@as(u32, 2), peer.conn().generation);

    clock = 2000 + auth_lock_ms;
    peer.conn().authed = true;
    peer.segment(our_port, flag.syn, 0x7200_0000, "", mss);
    peer.stack.poll();
    // The lock is over, so the SYN gets the probe of the authed peer.
    const probe = peer.take().?;
    try testing.expectEqual(flag.ack, probe.flags);
    try testing.expectEqual(@as(u16, 40001), probe.dport);
}

test "checkAuth after the read keeps a peer whose proof came in before the deadline" {
    var peer: Peer = .{};
    peer.init();
    peer.conn().auth_ms = 5000;
    try peer.connect(mss);
    peer.send(flag.ack | flag.psh, "HELLO");
    clock = 6000;
    // The stack polls past the deadline before the user reads, and does not abort.
    peer.stack.poll();
    while (peer.take()) |seg| try testing.expectEqual(flag.ack, seg.flags);
    try testing.expectEqual(State.established, peer.conn().state);
    for ("HELLO") |byte| try testing.expectEqual(byte, peer.conn().rxByte().?);
    peer.conn().authed = true;
    peer.conn().checkAuth(&peer.stack);
    try testing.expectEqual(null, peer.take());
    try testing.expectEqual(State.established, peer.conn().state);

    // With no proof, the same check aborts.
    peer.conn().authed = false;
    peer.conn().checkAuth(&peer.stack);
    try testing.expectEqual(flag.rst, peer.take().?.flags);
    try testing.expectEqual(State.listen, peer.conn().state);
}
