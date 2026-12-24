//! A DHCP client that gets one lease (RFC 2131). It does not renew.

const std = @import("std");
const core = @import("core.zig");
const eth = @import("eth.zig");
const ipv4 = @import("ipv4.zig");
const udp = @import("udp.zig");

const Ip4 = ipv4.Ip4;
const Mac = eth.Mac;
const Config = core.Config;

pub const client_port = 68;
pub const server_port = 67;
pub const discover_interval_ms = 2000;

/// BOOTP relays can drop a message shorter than 300 bytes.
const message_len = 300;
const options_at = 240;
const magic = [4]u8{ 99, 130, 83, 99 };

const opt = struct {
    const pad = 0;
    const mask = 1;
    const router = 3;
    const requested_ip = 50;
    const lease_time = 51;
    const message_type = 53;
    const server_id = 54;
    const parameters = 55;
    const end = 255;
};

const MessageType = enum(u8) {
    discover = 1,
    offer = 2,
    request = 3,
    decline = 4,
    ack = 5,
    nak = 6,
    release = 7,
    inform = 8,
};

pub const Result = union(enum) {
    lease: Config,
    no_lease,
};

const Offer = struct {
    ip: Ip4,
    server: Ip4,
};

fn putOption(buf: []u8, at: *usize, code: u8, value: []const u8) void {
    buf[at.*] = code;
    buf[at.* + 1] = @intCast(value.len);
    @memcpy(buf[at.* + 2 ..][0..value.len], value);
    at.* += 2 + value.len;
}

/// A DISCOVER when `offer` is null, else a REQUEST for the offer.
fn writeMessage(buf: *[message_len]u8, xid: u32, mac: Mac, offer: ?Offer) void {
    buf.* = @splat(0);
    buf[0] = 1;
    buf[1] = 1;
    buf[2] = 6;
    std.mem.writeInt(u32, buf[4..8], xid, .big);
    // Ask the server to broadcast its replies.
    std.mem.writeInt(u16, buf[10..12], 0x8000, .big);
    buf[28..34].* = mac;
    buf[236..240].* = magic;
    var at: usize = options_at;
    if (offer) |o| {
        putOption(buf, &at, opt.message_type, &.{@backingInt(MessageType.request)});
        putOption(buf, &at, opt.requested_ip, &o.ip);
        putOption(buf, &at, opt.server_id, &o.server);
    } else {
        putOption(buf, &at, opt.message_type, &.{@backingInt(MessageType.discover)});
    }
    putOption(buf, &at, opt.parameters, &.{ opt.mask, opt.router });
    buf[at] = opt.end;
}

/// The value of the first option with `code`. Null when it is not there or the options are malformed.
fn findOption(bytes: []const u8, code: u8) ?[]const u8 {
    if (bytes.len < options_at or !std.mem.eql(u8, bytes[236..240], &magic)) return null;
    var at: usize = options_at;
    while (at < bytes.len) {
        const found = bytes[at];
        if (found == opt.end) return null;
        if (found == opt.pad) {
            at += 1;
            continue;
        }
        if (at + 2 > bytes.len) return null;
        const start = at + 2;
        const end = start + bytes[at + 1];
        if (end > bytes.len) return null;
        if (found == code) return bytes[start..end];
        at = end;
    }
    return null;
}

fn findIp(bytes: []const u8, code: u8) ?Ip4 {
    const value = findOption(bytes, code) orelse return null;
    if (value.len < 4) return null;
    return value[0..4].*;
}

const Reply = struct {
    type: MessageType,
    yiaddr: Ip4,
    server: ?Ip4,
    mask: ?Ip4,
    router: ?Ip4,
    lease_s: ?u32,
};

/// Null when the bytes are not a server reply to this client and transaction.
fn parseReply(bytes: []const u8, xid: u32, mac: Mac) ?Reply {
    if (bytes.len < options_at) return null;
    if (bytes[0] != 2 or bytes[1] != 1 or bytes[2] != 6) return null;
    if (std.mem.readInt(u32, bytes[4..8], .big) != xid) return null;
    if (!std.mem.eql(u8, bytes[28..34], &mac)) return null;
    const kind = findOption(bytes, opt.message_type) orelse return null;
    if (kind.len != 1) return null;
    const lease = findOption(bytes, opt.lease_time);
    return .{
        .type = std.enums.fromInt(MessageType, kind[0]) orelse return null,
        .yiaddr = bytes[16..20].*,
        .server = findIp(bytes, opt.server_id),
        .mask = findIp(bytes, opt.mask),
        .router = findIp(bytes, opt.router),
        .lease_s = if (lease) |l| (if (l.len == 4) std.mem.readInt(u32, l[0..4], .big) else null) else null,
    };
}

const Client = struct {
    const Phase = enum { selecting, requesting, bound, failed };

    xid: u32,
    mac: Mac,
    phase: Phase = .selecting,
    offer: Offer = undefined,
    request_due: bool = false,
    lease: Config = undefined,

    fn rx(ctx: *anyopaque, src: Ip4, sport: u16, data: []const u8) void {
        _ = src;
        const self: *Client = @ptrCast(@alignCast(ctx));
        if (sport != server_port) return;
        const reply = parseReply(data, self.xid, self.mac) orelse return;
        switch (self.phase) {
            .selecting => {
                if (reply.type != .offer) return;
                const server = reply.server orelse return;
                self.offer = .{ .ip = reply.yiaddr, .server = server };
                self.phase = .requesting;
                self.request_due = true;
            },
            .requesting => switch (reply.type) {
                .ack => {
                    const mask = reply.mask orelse {
                        self.phase = .failed;
                        return;
                    };
                    const prefix = ipv4.prefixFromMask(mask) orelse {
                        self.phase = .failed;
                        return;
                    };
                    self.lease = .{ .ip = reply.yiaddr, .prefix = prefix, .gw = reply.router orelse ipv4.any };
                    self.phase = .bound;
                },
                .nak => self.phase = .failed,
                .discover, .offer, .request, .decline, .release, .inform => {},
            },
            .bound, .failed => {},
        }
    }
};

fn send(stack: anytype, client: *const Client, offer: ?Offer) bool {
    var buf: [message_len]u8 = undefined;
    writeMessage(&buf, client.xid, client.mac, offer);
    return udp.sendUdp(stack, ipv4.broadcast, client_port, server_port, &buf);
}

/// Clears `stack.cfg`, then gets a lease and sets `stack.cfg` from it. This
/// polls the stack and reads `stack.now_ms` once each poll.
pub fn acquire(stack: anytype, xid: u32, timeout_ms: u64) Result {
    var client: Client = .{ .xid = xid, .mac = stack.mac };
    const saved = stack.udp_rx;
    stack.cfg = null;
    stack.udp_rx = .{ .port = client_port, .ctx = &client, .rx = Client.rx };
    defer {
        stack.udp_rx = saved;
        stack.offered = null;
    }

    const start = stack.now_ms();
    var next_discover: u64 = 0;
    while (true) {
        const elapsed = stack.now_ms() -| start;
        if (elapsed >= timeout_ms) return .no_lease;
        switch (client.phase) {
            .selecting => if (elapsed >= next_discover) {
                _ = send(stack, &client, null);
                next_discover = elapsed + discover_interval_ms;
            },
            .requesting => if (client.request_due) {
                stack.offered = client.offer.ip;
                if (send(stack, &client, client.offer)) client.request_due = false;
            },
            .bound => {
                stack.cfg = client.lease;
                return .{ .lease = client.lease };
            },
            .failed => return .no_lease,
        }
        stack.poll();
    }
}

const testing = std.testing;
const FakeLink = @import("fake_link.zig").FakeLink;

const our_mac: Mac = .{ 0x02, 0, 0, 0, 0, 0x01 };
const server_mac: Mac = .{ 0x02, 0, 0, 0, 0, 0xfe };
const server_ip: Ip4 = .{ 192, 168, 1, 1 };
const offer_ip: Ip4 = .{ 192, 168, 1, 50 };
const test_xid: u32 = 0x1234_5678;

var clock: u64 = 0;

fn stepTime() u64 {
    const now = clock;
    clock += 100;
    return now;
}

/// A link with a DHCP server on the other end that answers as its script says.
const ScriptedLink = struct {
    const Answer = enum { none, ack, nak };

    fake: FakeLink = .{},
    answer: Answer = .ack,
    mask: Ip4 = .{ 255, 255, 255, 0 },
    // Send the ack to the offered address.
    unicast: bool = false,
    wrong_xid_first: bool = false,
    discovers: usize = 0,
    requests: usize = 0,
    requested: ?Ip4 = null,
    requested_server: ?Ip4 = null,

    pub fn send(self: *ScriptedLink, frame: []const u8) bool {
        if (!self.fake.send(frame)) return false;
        const message = clientMessage(frame) orelse return true;
        const kind = findOption(message, opt.message_type) orelse return true;
        const xid = std.mem.readInt(u32, message[4..8], .big);
        switch (std.enums.fromInt(MessageType, kind[0]) orelse return true) {
            .discover => {
                self.discovers += 1;
                if (self.wrong_xid_first and self.discovers == 1) {
                    self.reply(.offer, xid +% 1, .{ 192, 168, 1, 66 });
                } else {
                    self.reply(.offer, xid, offer_ip);
                }
            },
            .request => {
                self.requests += 1;
                self.requested = findIp(message, opt.requested_ip);
                self.requested_server = findIp(message, opt.server_id);
                switch (self.answer) {
                    .none => {},
                    .ack => self.reply(.ack, xid, offer_ip),
                    .nak => self.reply(.nak, xid, ipv4.any),
                }
            },
            .offer, .decline, .ack, .nak, .release, .inform => {},
        }
        return true;
    }

    pub fn recv(self: *ScriptedLink) ?[]u8 {
        return self.fake.recv();
    }

    pub fn release(self: *ScriptedLink) void {
        self.fake.release();
    }

    fn reply(self: *ScriptedLink, kind: MessageType, xid: u32, yiaddr: Ip4) void {
        var message: [message_len]u8 = @splat(0);
        message[0] = 2;
        message[1] = 1;
        message[2] = 6;
        std.mem.writeInt(u32, message[4..8], xid, .big);
        message[16..20].* = yiaddr;
        message[28..34].* = our_mac;
        message[236..240].* = magic;
        var at: usize = options_at;
        putOption(&message, &at, opt.message_type, &.{@backingInt(kind)});
        putOption(&message, &at, opt.server_id, &server_ip);
        if (kind != .nak) {
            putOption(&message, &at, opt.mask, &self.mask);
            putOption(&message, &at, opt.router, &server_ip);
            putOption(&message, &at, opt.lease_time, &.{ 0, 0, 0x0e, 0x10 });
        }
        message[at] = opt.end;

        const unicast = self.unicast and kind == .ack;
        const ip_dst = if (unicast) yiaddr else ipv4.broadcast;
        var buf: [eth.max_frame]u8 = undefined;
        const udp_len = udp.header_len + message.len;
        const segment = buf[eth.header_len + ipv4.header_len ..][0..udp_len];
        @memcpy(segment[udp.header_len..], &message);
        udp.writeHeader(segment[0..udp.header_len], server_ip, ip_dst, server_port, client_port, &message);
        eth.writeHeader(buf[0..eth.header_len], if (unicast) our_mac else eth.broadcast, server_mac, .ipv4);
        ipv4.writeHeader(buf[eth.header_len..][0..ipv4.header_len], server_ip, ip_dst, udp.protocol, @intCast(udp_len), 1);
        std.debug.assert(self.fake.deliver(buf[0 .. eth.header_len + ipv4.header_len + udp_len]));
    }
};

/// The DHCP message in a frame from the client, after checks on its addresses and ports.
fn clientMessage(bytes: []const u8) ?[]const u8 {
    const frame = eth.parse(bytes) orelse return null;
    if (!std.mem.eql(u8, &frame.dst, &eth.broadcast)) return null;
    const packet = ipv4.parse(frame.payload) catch return null;
    if (!std.mem.eql(u8, &packet.src, &ipv4.any) or !std.mem.eql(u8, &packet.dst, &ipv4.broadcast)) return null;
    const datagram = udp.parse(packet.src, packet.dst, packet.payload) orelse return null;
    if (datagram.sport != client_port or datagram.dport != server_port) return null;
    return datagram.data;
}

fn scriptedStack(stack: anytype, link: anytype) void {
    clock = 0;
    stack.init(link, our_mac, stepTime);
}

test "a server that offers and then acks gives the lease" {
    var link: ScriptedLink = .{};
    var stack: core.Stack(*ScriptedLink) = undefined;
    scriptedStack(&stack, &link);
    const expected: Config = .{ .ip = offer_ip, .prefix = 24, .gw = server_ip };
    try testing.expectEqual(Result{ .lease = expected }, acquire(&stack, test_xid, 10_000));
    try testing.expectEqual(expected, stack.cfg.?);
    try testing.expectEqual(@as(usize, 1), link.discovers);
    try testing.expectEqual(@as(usize, 1), link.requests);
    try testing.expectEqual(offer_ip, link.requested.?);
    try testing.expectEqual(server_ip, link.requested_server.?);
    try testing.expectEqual(null, stack.offered);
    try testing.expectEqual(null, stack.udp_rx);

    const discover = clientMessage(link.fake.take().?).?;
    try testing.expectEqual(test_xid, std.mem.readInt(u32, discover[4..8], .big));
    try testing.expectEqual(@as(u16, 0x8000), std.mem.readInt(u16, discover[10..12], .big));
    try testing.expectEqualSlices(u8, &our_mac, discover[28..34]);
    try testing.expectEqualSlices(u8, &.{ opt.mask, opt.router }, findOption(discover, opt.parameters).?);
    try testing.expectEqual(null, findOption(discover, opt.requested_ip));
}

test "no answer gives no lease at 10 s after 5 discovers" {
    var link: FakeLink = .{};
    var stack: core.Stack(*FakeLink) = undefined;
    scriptedStack(&stack, &link);
    try testing.expectEqual(Result.no_lease, acquire(&stack, test_xid, 10_000));
    // The last read of the clock gave 10 000 ms.
    try testing.expectEqual(@as(u64, 10_100), clock);
    try testing.expectEqual(@as(usize, 5), link.sentCount());
    while (link.take()) |frame| {
        const message = clientMessage(frame).?;
        try testing.expectEqual(@as(u8, @backingInt(MessageType.discover)), findOption(message, opt.message_type).?[0]);
    }
    try testing.expectEqual(null, stack.cfg);
}

test "a nak gives no lease before the timeout" {
    var link: ScriptedLink = .{ .answer = .nak };
    var stack: core.Stack(*ScriptedLink) = undefined;
    scriptedStack(&stack, &link);
    try testing.expectEqual(Result.no_lease, acquire(&stack, test_xid, 10_000));
    try testing.expect(clock < 10_000);
    try testing.expectEqual(@as(usize, 1), link.requests);
    try testing.expectEqual(null, stack.cfg);
}

test "an offer with a wrong xid is ignored" {
    var link: ScriptedLink = .{ .wrong_xid_first = true };
    var stack: core.Stack(*ScriptedLink) = undefined;
    scriptedStack(&stack, &link);
    const result = acquire(&stack, test_xid, 10_000);
    try testing.expectEqual(offer_ip, result.lease.ip);
    try testing.expectEqual(@as(usize, 2), link.discovers);
    try testing.expectEqual(@as(usize, 1), link.requests);
    try testing.expectEqual(offer_ip, link.requested.?);
}

test "an ack with a mask that is not contiguous gives no lease" {
    var link: ScriptedLink = .{ .mask = .{ 255, 0, 255, 0 } };
    var stack: core.Stack(*ScriptedLink) = undefined;
    scriptedStack(&stack, &link);
    try testing.expectEqual(Result.no_lease, acquire(&stack, test_xid, 10_000));
    try testing.expectEqual(null, stack.cfg);
}

test "an ack sent to the offered address comes in" {
    var link: ScriptedLink = .{ .unicast = true };
    var stack: core.Stack(*ScriptedLink) = undefined;
    scriptedStack(&stack, &link);
    try testing.expectEqual(offer_ip, acquire(&stack, test_xid, 10_000).lease.ip);
    try testing.expectEqual(@as(u32, 0), stack.drops.ip);
}

test "a server that does not ack gives no lease at the timeout" {
    var link: ScriptedLink = .{ .answer = .none };
    var stack: core.Stack(*ScriptedLink) = undefined;
    scriptedStack(&stack, &link);
    try testing.expectEqual(Result.no_lease, acquire(&stack, test_xid, 10_000));
    try testing.expectEqual(@as(usize, 1), link.discovers);
    try testing.expectEqual(@as(usize, 1), link.requests);
}
