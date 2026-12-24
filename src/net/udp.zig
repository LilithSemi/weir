//! UDP over IPv4.

const std = @import("std");
const ipv4 = @import("ipv4.zig");

const Ip4 = ipv4.Ip4;

pub const header_len = 8;
pub const protocol = @backingInt(ipv4.Protocol.udp);

/// Gets the datagrams to one local port.
pub const Handler = struct {
    port: u16,
    ctx: *anyopaque,
    rx: *const fn (ctx: *anyopaque, src: Ip4, sport: u16, data: []const u8) void,
};

pub const Datagram = struct {
    sport: u16,
    dport: u16,
    data: []const u8,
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

/// Null when the datagram is short or its checksum is bad. A checksum of 0 means none.
pub fn parse(src: Ip4, dst: Ip4, bytes: []const u8) ?Datagram {
    if (bytes.len < header_len) return null;
    const len = std.mem.readInt(u16, bytes[4..6], .big);
    if (len < header_len or len > bytes.len) return null;
    const segment = bytes[0..len];
    if (std.mem.readInt(u16, bytes[6..8], .big) != 0) {
        const pseudo = pseudoHeader(src, dst, len);
        if (ipv4.checksum(&.{ &pseudo, segment }, 0) != 0) return null;
    }
    return .{
        .sport = std.mem.readInt(u16, bytes[0..2], .big),
        .dport = std.mem.readInt(u16, bytes[2..4], .big),
        .data = segment[header_len..],
    };
}

pub fn writeHeader(buf: *[header_len]u8, src: Ip4, dst: Ip4, sport: u16, dport: u16, data: []const u8) void {
    std.debug.assert(data.len <= std.math.maxInt(u16) - header_len);
    const len: u16 = @intCast(header_len + data.len);
    std.mem.writeInt(u16, buf[0..2], sport, .big);
    std.mem.writeInt(u16, buf[2..4], dport, .big);
    std.mem.writeInt(u16, buf[4..6], len, .big);
    buf[6..8].* = .{ 0, 0 };
    const pseudo = pseudoHeader(src, dst, len);
    const sum = ipv4.checksum(&.{ &pseudo, buf, data }, 0);
    // A sum of 0 is sent as 0xffff, because 0 means no checksum.
    std.mem.writeInt(u16, buf[6..8], if (sum == 0) 0xffff else sum, .big);
}

/// False when the datagram is not sent, as `sendIp` gives.
pub fn sendUdp(stack: anytype, dst: Ip4, sport: u16, dport: u16, data: []const u8) bool {
    if (data.len > std.math.maxInt(u16) - header_len) {
        stack.drops.tx +%= 1;
        return false;
    }
    var header: [header_len]u8 = undefined;
    writeHeader(&header, stack.sourceIp(), dst, sport, dport, data);
    return stack.sendIp(dst, protocol, &.{ &header, data });
}

const testing = std.testing;

test "a written datagram parses back with a good checksum" {
    const src: Ip4 = .{ 10, 0, 0, 2 };
    const dst: Ip4 = .{ 10, 0, 0, 1 };
    var buf: [header_len + 5]u8 = undefined;
    buf[header_len..].* = "hello".*;
    writeHeader(buf[0..header_len], src, dst, 4000, 53, buf[header_len..]);
    const pseudo = pseudoHeader(src, dst, buf.len);
    try testing.expectEqual(@as(u16, 0), ipv4.checksum(&.{ &pseudo, &buf }, 0));
    const datagram = parse(src, dst, &buf).?;
    try testing.expectEqual(@as(u16, 4000), datagram.sport);
    try testing.expectEqual(@as(u16, 53), datagram.dport);
    try testing.expectEqualStrings("hello", datagram.data);
}

test "a bad checksum does not parse and a zero checksum is not checked" {
    const src: Ip4 = .{ 10, 0, 0, 2 };
    const dst: Ip4 = .{ 10, 0, 0, 1 };
    var buf: [header_len + 2]u8 = undefined;
    buf[header_len..].* = .{ 0xaa, 0xbb };
    writeHeader(buf[0..header_len], src, dst, 1, 2, buf[header_len..]);
    buf[header_len] ^= 0x01;
    try testing.expectEqual(null, parse(src, dst, &buf));
    buf[6..8].* = .{ 0, 0 };
    try testing.expectEqualSlices(u8, &.{ 0xab, 0xbb }, parse(src, dst, &buf).?.data);
}

test "a length past the bytes or below the header does not parse" {
    var buf: [header_len]u8 = @splat(0);
    std.mem.writeInt(u16, buf[4..6], header_len + 1, .big);
    try testing.expectEqual(null, parse(ipv4.any, ipv4.broadcast, &buf));
    std.mem.writeInt(u16, buf[4..6], header_len - 1, .big);
    try testing.expectEqual(null, parse(ipv4.any, ipv4.broadcast, &buf));
}
