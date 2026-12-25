//! A small polled IPv4 stack over a link that sends and receives Ethernet frames.
//! A link gives `send(frame) bool`, `recv() ?[]u8` and `release()`. `recv` gives
//! the same frame until `release`.

const std = @import("std");
pub const eth = @import("eth.zig");
pub const arp = @import("arp.zig");
pub const ipv4 = @import("ipv4.zig");
pub const icmp = @import("icmp.zig");
pub const udp = @import("udp.zig");
pub const dhcp = @import("dhcp.zig");
pub const tcp = @import("tcp.zig");

pub const Ip4 = ipv4.Ip4;
pub const Mac = eth.Mac;
pub const checksum = ipv4.checksum;

pub const Config = struct {
    ip: Ip4,
    prefix: u6,
    gw: Ip4,
};

/// Counts of frames that the stack drops, by the layer that drops them.
pub const Drops = struct {
    eth: u32 = 0,
    arp: u32 = 0,
    ip: u32 = 0,
    icmp: u32 = 0,
    udp: u32 = 0,
    tcp: u32 = 0,
    tx: u32 = 0,
};

/// The most frames that one call to `poll` reads.
pub const max_frames_per_poll = 32;

pub fn Stack(comptime Link: type) type {
    return struct {
        const Self = @This();

        link: Link,
        mac: Mac,
        cfg: ?Config,
        /// Before `cfg` is set, IPv4 to this address also comes in, for a DHCP
        /// server that sends its replies to the offered address.
        offered: ?Ip4,
        udp_rx: ?udp.Handler,
        now_ms: *const fn () u64,
        arp: arp.Cache,
        drops: Drops,
        ip_id: u16,
        tcp: tcp.Conn,
        tx: [eth.max_frame]u8,

        /// The fields are set one by one, so the large `tcp` field is not copied on the stack.
        pub fn init(self: *Self, link: Link, mac: Mac, now_ms: *const fn () u64) void {
            self.link = link;
            self.mac = mac;
            self.cfg = null;
            self.offered = null;
            self.udp_rx = null;
            self.now_ms = now_ms;
            self.arp = .{};
            self.drops = .{};
            self.ip_id = 0;
            self.tcp.init();
        }

        pub fn sourceIp(self: *const Self) Ip4 {
            return if (self.cfg) |cfg| cfg.ip else ipv4.any;
        }

        /// While TCP is in use, this reads `now_ms` one time.
        pub fn poll(self: *Self) void {
            const tcp_on = self.tcp.state != .closed;
            if (tcp_on) self.tcp.now = self.now_ms();
            var frames: usize = 0;
            while (frames < max_frames_per_poll) : (frames += 1) {
                const frame = self.link.recv() orelse break;
                self.handleFrame(frame);
                self.link.release();
            }
            if (tcp_on) self.tcp.output(self);
        }

        /// False when the frame is not sent. After an ARP miss this sends an
        /// ARP request, so the caller can send again later.
        pub fn sendIp(self: *Self, dst: Ip4, proto: u8, parts: []const []const u8) bool {
            var len: usize = 0;
            for (parts) |part| len += part.len;
            if (len > eth.max_frame - eth.header_len - ipv4.header_len) {
                self.drops.tx +%= 1;
                return false;
            }
            const dst_mac = self.nextHopMac(dst) orelse return false;
            eth.writeHeader(self.tx[0..eth.header_len], dst_mac, self.mac, .ipv4);
            ipv4.writeHeader(self.tx[eth.header_len..][0..ipv4.header_len], self.sourceIp(), dst, proto, @intCast(len), self.ip_id);
            self.ip_id +%= 1;
            var at: usize = eth.header_len + ipv4.header_len;
            for (parts) |part| {
                @memcpy(self.tx[at..][0..part.len], part);
                at += part.len;
            }
            return self.transmit(at);
        }

        fn transmit(self: *Self, len: usize) bool {
            if (self.link.send(self.tx[0..len])) return true;
            self.drops.tx +%= 1;
            return false;
        }

        fn nextHopMac(self: *Self, dst: Ip4) ?Mac {
            if (std.mem.eql(u8, &dst, &ipv4.broadcast)) return eth.broadcast;
            const cfg = self.cfg orelse return null;
            const hop = if (ipv4.sameSubnet(dst, cfg.ip, cfg.prefix)) dst else cfg.gw;
            if (std.mem.eql(u8, &hop, &ipv4.any)) return null;
            if (self.arp.lookup(hop)) |mac| return mac;
            self.sendArp(.request, eth.broadcast, @splat(0), hop);
            return null;
        }

        fn sendArp(self: *Self, op: arp.Op, dst_mac: Mac, tha: Mac, tpa: Ip4) void {
            const cfg = self.cfg.?;
            eth.writeHeader(self.tx[0..eth.header_len], dst_mac, self.mac, .arp);
            arp.write(self.tx[eth.header_len..][0..arp.packet_len], .{
                .op = op,
                .sha = self.mac,
                .spa = cfg.ip,
                .tha = tha,
                .tpa = tpa,
            });
            _ = self.transmit(eth.header_len + arp.packet_len);
        }

        fn handleFrame(self: *Self, bytes: []const u8) void {
            const frame = eth.parse(bytes) orelse {
                self.drops.eth +%= 1;
                return;
            };
            if (!std.mem.eql(u8, &frame.dst, &self.mac) and !std.mem.eql(u8, &frame.dst, &eth.broadcast)) {
                self.drops.eth +%= 1;
                return;
            }
            switch (frame.type) {
                .arp => self.handleArp(frame),
                .ipv4 => self.handleIp(frame),
            }
        }

        fn handleArp(self: *Self, frame: eth.Frame) void {
            const cfg = self.cfg orelse {
                self.drops.arp +%= 1;
                return;
            };
            const packet = arp.parse(frame.payload) orelse {
                self.drops.arp +%= 1;
                return;
            };
            if (!std.mem.eql(u8, &packet.tpa, &cfg.ip)) {
                self.drops.arp +%= 1;
                return;
            }
            // A probe has no sender address to learn.
            if (!std.mem.eql(u8, &packet.spa, &ipv4.any)) self.arp.learn(packet.spa, packet.sha);
            switch (packet.op) {
                .request => self.sendArp(.reply, packet.sha, packet.sha, packet.spa),
                .reply => {},
            }
        }

        fn handleIp(self: *Self, frame: eth.Frame) void {
            const packet = ipv4.parse(frame.payload) catch {
                self.drops.ip +%= 1;
                return;
            };
            if (!self.accepts(packet.dst)) {
                self.drops.ip +%= 1;
                return;
            }
            if (self.cfg) |cfg| {
                // A source off the subnet has the gateway MAC, so it does not go in the cache.
                if (ipv4.sameSubnet(packet.src, cfg.ip, cfg.prefix) and !std.mem.eql(u8, &packet.src, &ipv4.any))
                    self.arp.learn(packet.src, frame.src);
            }
            switch (packet.protocol) {
                .icmp => self.handleIcmp(packet),
                .tcp => self.tcp.input(self, packet.src, packet.payload),
                .udp => self.handleUdp(packet),
            }
        }

        /// Before an address is set, only broadcast and the offered address come in, for DHCP.
        fn accepts(self: *const Self, dst: Ip4) bool {
            if (self.cfg) |cfg| return std.mem.eql(u8, &dst, &cfg.ip);
            if (std.mem.eql(u8, &dst, &ipv4.broadcast)) return true;
            const offered = self.offered orelse return false;
            return std.mem.eql(u8, &dst, &offered);
        }

        fn handleUdp(self: *Self, packet: ipv4.Packet) void {
            const datagram = udp.parse(packet.src, packet.dst, packet.payload) orelse {
                self.drops.udp +%= 1;
                return;
            };
            const handler = self.udp_rx orelse {
                self.drops.udp +%= 1;
                return;
            };
            if (handler.port != datagram.dport) {
                self.drops.udp +%= 1;
                return;
            }
            handler.rx(handler.ctx, packet.src, datagram.sport, datagram.data);
        }

        fn handleIcmp(self: *Self, packet: ipv4.Packet) void {
            if (std.mem.eql(u8, &packet.dst, &ipv4.broadcast)) {
                self.drops.icmp +%= 1;
                return;
            }
            const header = icmp.echoReply(packet.payload) orelse {
                self.drops.icmp +%= 1;
                return;
            };
            _ = self.sendIp(packet.src, @backingInt(ipv4.Protocol.icmp), &.{ &header, packet.payload[icmp.header_len..] });
        }
    };
}

const testing = std.testing;
const FakeLink = @import("fake_link.zig").FakeLink;

test {
    _ = eth;
    _ = arp;
    _ = ipv4;
    _ = icmp;
    _ = udp;
    _ = dhcp;
    _ = tcp;
    _ = @import("fake_link.zig");
    _ = @import("copy.zig");
}

const our_mac: Mac = .{ 0x02, 0, 0, 0, 0, 0x01 };
const peer_mac: Mac = .{ 0x02, 0, 0, 0, 0, 0x10 };
const gw_mac: Mac = .{ 0x02, 0, 0, 0, 0, 0xfe };
const our_ip: Ip4 = .{ 10, 0, 0, 2 };
const peer_ip: Ip4 = .{ 10, 0, 0, 5 };
const gw_ip: Ip4 = .{ 10, 0, 0, 1 };

fn zeroTime() u64 {
    return 0;
}

const TestStack = Stack(*FakeLink);

fn testStack(stack: *TestStack, link: *FakeLink) void {
    stack.init(link, our_mac, zeroTime);
    stack.cfg = .{ .ip = our_ip, .prefix = 24, .gw = gw_ip };
}

fn arpFrame(buf: *[eth.header_len + arp.packet_len]u8, dst_mac: Mac, src_mac: Mac, packet: arp.Packet) []const u8 {
    eth.writeHeader(buf[0..eth.header_len], dst_mac, src_mac, .arp);
    arp.write(buf[eth.header_len..], packet);
    return buf;
}

/// An echo request from the peer with `data_len` bytes of data.
fn pingFrame(buf: []u8, dst_mac: Mac, data_len: usize) []u8 {
    const ip_len = ipv4.header_len + icmp.header_len + data_len;
    const message = buf[eth.header_len + ipv4.header_len ..][0 .. icmp.header_len + data_len];
    message[0..icmp.header_len].* = .{ icmp.echo_request, 0, 0, 0, 0xbe, 0xef, 0x00, 0x2a };
    for (message[icmp.header_len..], 0..) |*byte, i| byte.* = @truncate(i);
    std.mem.writeInt(u16, message[2..4], checksum(&.{message}, 0), .big);
    eth.writeHeader(buf[0..eth.header_len], dst_mac, peer_mac, .ipv4);
    ipv4.writeHeader(buf[eth.header_len..][0..ipv4.header_len], peer_ip, our_ip, 1, @intCast(ip_len - ipv4.header_len), 1);
    return buf[0 .. eth.header_len + ip_len];
}

test "an ARP request for our IP gets a reply with our MAC" {
    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    testStack(&stack, &link);
    var buf: [eth.header_len + arp.packet_len]u8 = undefined;
    try testing.expect(link.deliver(arpFrame(&buf, eth.broadcast, peer_mac, .{
        .op = .request,
        .sha = peer_mac,
        .spa = peer_ip,
        .tha = @splat(0),
        .tpa = our_ip,
    })));
    stack.poll();

    const reply = eth.parse(link.take().?).?;
    try testing.expectEqual(peer_mac, reply.dst);
    try testing.expectEqual(our_mac, reply.src);
    try testing.expectEqual(eth.EtherType.arp, reply.type);
    try testing.expectEqual(arp.Packet{
        .op = .reply,
        .sha = our_mac,
        .spa = our_ip,
        .tha = peer_mac,
        .tpa = peer_ip,
    }, arp.parse(reply.payload).?);
    try testing.expectEqual(null, link.take());
    try testing.expectEqual(peer_mac, stack.arp.lookup(peer_ip).?);
}

test "a ping of 56 bytes gets an echo reply with good checksums" {
    // The RFC 1071 example, summed by hand.
    try testing.expectEqual(@as(u16, 0x220d), checksum(&.{&.{ 0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7 }}, 0));

    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    testStack(&stack, &link);
    var buf: [eth.max_frame]u8 = undefined;
    const request = pingFrame(&buf, our_mac, 56);
    try testing.expect(link.deliver(request));
    stack.poll();

    const frame = eth.parse(link.take().?).?;
    try testing.expectEqual(peer_mac, frame.dst);
    try testing.expectEqual(our_mac, frame.src);
    try testing.expectEqual(eth.EtherType.ipv4, frame.type);
    try testing.expectEqual(@as(u16, 0), checksum(&.{frame.payload[0..ipv4.header_len]}, 0));
    const packet = try ipv4.parse(frame.payload);
    try testing.expectEqual(our_ip, packet.src);
    try testing.expectEqual(peer_ip, packet.dst);
    try testing.expectEqual(ipv4.Protocol.icmp, packet.protocol);
    try testing.expectEqual(@as(usize, icmp.header_len + 56), packet.payload.len);
    try testing.expectEqual(@as(u16, 0), checksum(&.{packet.payload}, 0));
    try testing.expectEqual(@as(u8, icmp.echo_reply), packet.payload[0]);
    const sent = request[eth.header_len + ipv4.header_len ..];
    try testing.expectEqualSlices(u8, sent[4..], packet.payload[4..]);
    try testing.expectEqual(null, link.take());
}

test "a fragment is dropped" {
    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    testStack(&stack, &link);
    var buf: [eth.max_frame]u8 = undefined;
    const frame = pingFrame(&buf, our_mac, 8);
    const header = frame[eth.header_len..][0..ipv4.header_len];
    std.mem.writeInt(u16, header[6..8], 0x2000, .big);
    header[10..12].* = .{ 0, 0 };
    std.mem.writeInt(u16, header[10..12], checksum(&.{header}, 0), .big);
    try testing.expect(link.deliver(frame));
    stack.poll();
    try testing.expectEqual(null, link.take());
    try testing.expectEqual(@as(u32, 1), stack.drops.ip);
}

test "a bad header checksum is dropped" {
    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    testStack(&stack, &link);
    var buf: [eth.max_frame]u8 = undefined;
    const frame = pingFrame(&buf, our_mac, 8);
    frame[eth.header_len + 10] ^= 0x01;
    try testing.expect(link.deliver(frame));
    stack.poll();
    try testing.expectEqual(null, link.take());
    try testing.expectEqual(@as(u32, 1), stack.drops.ip);
}

test "a frame for another MAC is dropped" {
    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    testStack(&stack, &link);
    var buf: [eth.max_frame]u8 = undefined;
    try testing.expect(link.deliver(pingFrame(&buf, .{ 0x02, 0, 0, 0, 0, 0x77 }, 8)));
    stack.poll();
    try testing.expectEqual(null, link.take());
    try testing.expectEqual(@as(u32, 1), stack.drops.eth);
}

test "sendIp off the subnet uses the gateway MAC after its ARP reply" {
    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    testStack(&stack, &link);
    const remote: Ip4 = .{ 192, 0, 2, 9 };
    const data = [_]u8{ 1, 2, 3, 4 };

    try testing.expect(!stack.sendIp(remote, 17, &.{&data}));
    const request = eth.parse(link.take().?).?;
    try testing.expectEqual(eth.broadcast, request.dst);
    try testing.expectEqual(eth.EtherType.arp, request.type);
    const asked = arp.parse(request.payload).?;
    try testing.expectEqual(arp.Op.request, asked.op);
    try testing.expectEqual(gw_ip, asked.tpa);
    try testing.expectEqual(our_ip, asked.spa);

    var buf: [eth.header_len + arp.packet_len]u8 = undefined;
    try testing.expect(link.deliver(arpFrame(&buf, our_mac, gw_mac, .{
        .op = .reply,
        .sha = gw_mac,
        .spa = gw_ip,
        .tha = our_mac,
        .tpa = our_ip,
    })));
    stack.poll();
    try testing.expectEqual(null, link.take());

    try testing.expect(stack.sendIp(remote, 17, &.{ data[0..1], data[1..] }));
    const frame = eth.parse(link.take().?).?;
    try testing.expectEqual(gw_mac, frame.dst);
    try testing.expectEqual(our_mac, frame.src);
    const packet = frame.payload;
    try testing.expectEqual(@as(u16, 0), checksum(&.{packet[0..ipv4.header_len]}, 0));
    try testing.expectEqual(@as(u8, 17), packet[9]);
    try testing.expectEqualSlices(u8, &our_ip, packet[12..16]);
    try testing.expectEqualSlices(u8, &remote, packet[16..20]);
    try testing.expectEqualSlices(u8, &data, packet[ipv4.header_len..]);
}

test "before an address is set, ARP is dropped and only broadcast IPv4 comes in" {
    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    stack.init(&link, our_mac, zeroTime);
    var arp_buf: [eth.header_len + arp.packet_len]u8 = undefined;
    try testing.expect(link.deliver(arpFrame(&arp_buf, eth.broadcast, peer_mac, .{
        .op = .request,
        .sha = peer_mac,
        .spa = peer_ip,
        .tha = @splat(0),
        .tpa = our_ip,
    })));
    var buf: [eth.max_frame]u8 = undefined;
    try testing.expect(link.deliver(pingFrame(&buf, our_mac, 8)));
    stack.poll();
    try testing.expectEqual(null, link.take());
    try testing.expectEqual(@as(u32, 1), stack.drops.arp);
    try testing.expectEqual(@as(u32, 1), stack.drops.ip);
    try testing.expect(stack.sendIp(ipv4.broadcast, 17, &.{"x"}));
    const frame = eth.parse(link.take().?).?;
    try testing.expectEqual(eth.broadcast, frame.dst);
    try testing.expectEqualSlices(u8, &ipv4.any, frame.payload[12..16]);
}

test "an IPv4 frame from our subnet teaches the sender MAC" {
    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    testStack(&stack, &link);
    var buf: [eth.max_frame]u8 = undefined;
    try testing.expect(link.deliver(pingFrame(&buf, our_mac, 8)));
    stack.poll();
    try testing.expectEqual(peer_mac, stack.arp.lookup(peer_ip).?);
}

test "an IPv4 frame from off the subnet does not teach the sender MAC" {
    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    testStack(&stack, &link);
    const remote: Ip4 = .{ 192, 0, 2, 9 };
    var buf: [eth.max_frame]u8 = undefined;
    const frame = pingFrame(&buf, our_mac, 8);
    const header = frame[eth.header_len..][0..ipv4.header_len];
    header[12..16].* = remote;
    header[10..12].* = .{ 0, 0 };
    std.mem.writeInt(u16, header[10..12], checksum(&.{header}, 0), .big);
    try testing.expect(link.deliver(frame));
    stack.poll();
    try testing.expectEqual(null, stack.arp.lookup(remote));
    // The reply goes to the gateway, so the stack asks for its MAC.
    const request = eth.parse(link.take().?).?;
    try testing.expectEqual(eth.EtherType.arp, request.type);
    try testing.expectEqual(gw_ip, arp.parse(request.payload).?.tpa);
}

const UdpSink = struct {
    count: usize = 0,
    src: Ip4 = ipv4.any,
    sport: u16 = 0,
    data: [16]u8 = undefined,
    len: usize = 0,

    fn rx(ctx: *anyopaque, src: Ip4, sport: u16, data: []const u8) void {
        const self: *UdpSink = @ptrCast(@alignCast(ctx));
        self.count += 1;
        self.src = src;
        self.sport = sport;
        self.len = @min(data.len, self.data.len);
        @memcpy(self.data[0..self.len], data[0..self.len]);
    }
};

fn udpFrame(buf: []u8, dport: u16, data: []const u8) []u8 {
    const udp_len = udp.header_len + data.len;
    const segment = buf[eth.header_len + ipv4.header_len ..][0..udp_len];
    @memcpy(segment[udp.header_len..], data);
    udp.writeHeader(segment[0..udp.header_len], peer_ip, our_ip, 5000, dport, data);
    eth.writeHeader(buf[0..eth.header_len], our_mac, peer_mac, .ipv4);
    ipv4.writeHeader(buf[eth.header_len..][0..ipv4.header_len], peer_ip, our_ip, udp.protocol, @intCast(udp_len), 1);
    return buf[0 .. eth.header_len + ipv4.header_len + udp_len];
}

test "a datagram to the handler port reaches the handler and other ports are dropped" {
    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    testStack(&stack, &link);
    var sink: UdpSink = .{};
    stack.udp_rx = .{ .port = 7000, .ctx = &sink, .rx = UdpSink.rx };
    var buf: [eth.max_frame]u8 = undefined;
    try testing.expect(link.deliver(udpFrame(&buf, 7000, "ping")));
    try testing.expect(link.deliver(udpFrame(&buf, 7001, "lost")));
    stack.poll();
    try testing.expectEqual(@as(usize, 1), sink.count);
    try testing.expectEqual(peer_ip, sink.src);
    try testing.expectEqual(@as(u16, 5000), sink.sport);
    try testing.expectEqualStrings("ping", sink.data[0..sink.len]);
    try testing.expectEqual(@as(u32, 1), stack.drops.udp);
}

test "sendUdp sends a datagram with a good checksum" {
    var link: FakeLink = .{};
    var stack: TestStack = undefined;
    testStack(&stack, &link);
    stack.arp.learn(peer_ip, peer_mac);
    try testing.expect(udp.sendUdp(&stack, peer_ip, 7000, 5000, "abc"));
    const frame = eth.parse(link.take().?).?;
    try testing.expectEqual(peer_mac, frame.dst);
    const packet = try ipv4.parse(frame.payload);
    try testing.expectEqual(ipv4.Protocol.udp, packet.protocol);
    try testing.expect(std.mem.readInt(u16, packet.payload[6..8], .big) != 0);
    const datagram = udp.parse(packet.src, packet.dst, packet.payload).?;
    try testing.expectEqual(@as(u16, 7000), datagram.sport);
    try testing.expectEqual(@as(u16, 5000), datagram.dport);
    try testing.expectEqualStrings("abc", datagram.data);
}
