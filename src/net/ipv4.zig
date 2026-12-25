//! IPv4 headers and the internet checksum.

const std = @import("std");

/// An address in network order.
pub const Ip4 = [4]u8;

pub const header_len = 20;
pub const broadcast: Ip4 = @splat(0xff);
pub const any: Ip4 = @splat(0);

pub const Protocol = enum(u8) {
    icmp = 1,
    tcp = 6,
    udp = 17,
};

pub const Packet = struct {
    src: Ip4,
    dst: Ip4,
    protocol: Protocol,
    payload: []const u8,
};

pub const ParseError = error{ Short, Version, Fragment, Checksum, Protocol };

/// The one's complement sum of RFC 1071 over the bytes of all parts in sequence.
/// `initial` adds a sum made before, for example of a pseudo header.
pub fn checksum(parts: []const []const u8, initial: u32) u16 {
    var sum: u64 = initial;
    var odd = false;
    for (parts) |part| {
        const s = partSum(part);
        sum += if (odd) @byteSwap(s) else s;
        if (part.len % 2 == 1) odd = !odd;
    }
    return ~fold(sum);
}

fn fold(sum: u64) u16 {
    var s = sum;
    while (s >> 16 != 0) s = (s & 0xffff) + (s >> 16);
    return @intCast(s);
}

/// The folded sum of `bytes` as big-endian 16-bit words from byte 0. The body
/// adds aligned 64-bit little-endian words. A byte swap of a one's complement
/// sum gives the sum of the byte-swapped words.
fn partSum(bytes: []const u8) u16 {
    const word = @sizeOf(u64);
    var sum: u64 = 0;
    var i: usize = 0;
    while (i < bytes.len and @intFromPtr(bytes.ptr + i) % word != 0) : (i += 1)
        sum += if (i % 2 == 0) @as(u64, bytes[i]) << 8 else bytes[i];
    const start = i;
    var body: u64 = 0;
    while (bytes.len - i >= word) : (i += word) {
        const w: *const u64 = @ptrCast(@alignCast(bytes.ptr + i));
        const v = std.mem.littleToNative(u64, w.*);
        body +%= v;
        body += @intFromBool(body < v);
    }
    const le = fold((body & 0xffff_ffff) + (body >> 32));
    sum += if (start % 2 == 0) @byteSwap(le) else le;
    while (i < bytes.len) : (i += 1)
        sum += if (i % 2 == 0) @as(u64, bytes[i]) << 8 else bytes[i];
    return fold(sum);
}

/// Bytes after the total length, such as Ethernet padding, are not in the payload.
pub fn parse(bytes: []const u8) ParseError!Packet {
    if (bytes.len < header_len) return error.Short;
    if (bytes[0] >> 4 != 4) return error.Version;
    const ihl = @as(usize, bytes[0] & 0x0f) * 4;
    const total = std.mem.readInt(u16, bytes[2..4], .big);
    if (ihl < header_len or total < ihl or total > bytes.len) return error.Short;
    // More fragments (0x2000) or a fragment offset.
    if (std.mem.readInt(u16, bytes[6..8], .big) & 0x3fff != 0) return error.Fragment;
    if (checksum(&.{bytes[0..ihl]}, 0) != 0) return error.Checksum;
    return .{
        .src = bytes[12..16].*,
        .dst = bytes[16..20].*,
        .protocol = std.enums.fromInt(Protocol, bytes[9]) orelse return error.Protocol,
        .payload = bytes[ihl..total],
    };
}

pub fn writeHeader(buf: *[header_len]u8, src: Ip4, dst: Ip4, protocol: u8, payload_len: u16, id: u16) void {
    std.debug.assert(payload_len <= std.math.maxInt(u16) - header_len);
    buf[0] = 0x45;
    buf[1] = 0;
    std.mem.writeInt(u16, buf[2..4], header_len + payload_len, .big);
    std.mem.writeInt(u16, buf[4..6], id, .big);
    // Do not fragment.
    std.mem.writeInt(u16, buf[6..8], 0x4000, .big);
    buf[8] = 64;
    buf[9] = protocol;
    buf[10..12].* = .{ 0, 0 };
    buf[12..16].* = src;
    buf[16..20].* = dst;
    std.mem.writeInt(u16, buf[10..12], checksum(&.{buf}, 0), .big);
}

pub fn toInt(ip: Ip4) u32 {
    return std.mem.readInt(u32, &ip, .big);
}

/// False for a prefix above 32, which is not a subnet.
pub fn sameSubnet(a: Ip4, b: Ip4, prefix: u6) bool {
    if (prefix > 32) return false;
    if (prefix == 0) return true;
    const mask = @as(u32, std.math.maxInt(u32)) << @intCast(32 - @as(u32, prefix));
    return toInt(a) & mask == toInt(b) & mask;
}

/// Null when the ones in the mask are not contiguous from the top bit.
pub fn prefixFromMask(mask: Ip4) ?u6 {
    const inverse = ~toInt(mask);
    if (inverse & (inverse +% 1) != 0) return null;
    return @intCast(@popCount(toInt(mask)));
}

const testing = std.testing;

test "checksum of the RFC 1071 example" {
    try testing.expectEqual(@as(u16, 0x220d), checksum(&.{&.{ 0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7 }}, 0));
}

test "checksum is the same when the parts split at an odd byte" {
    const whole = checksum(&.{&.{ 0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7 }}, 0);
    try testing.expectEqual(whole, checksum(&.{ &.{ 0x00, 0x01, 0xf2 }, &.{ 0x03, 0xf4, 0xf5, 0xf6, 0xf7 } }, 0));
}

test "checksum pads an odd length with a zero byte" {
    try testing.expectEqual(checksum(&.{&.{ 0x12, 0x34, 0x56, 0x00 }}, 0), checksum(&.{&.{ 0x12, 0x34, 0x56 }}, 0));
}

test "a written header parses and its checksum is good" {
    var buf: [header_len + 3]u8 = undefined;
    writeHeader(buf[0..header_len], .{ 10, 0, 0, 2 }, .{ 10, 0, 0, 1 }, 1, 3, 7);
    buf[header_len..].* = .{ 1, 2, 3 };
    const packet = try parse(&buf);
    try testing.expectEqual(Ip4{ 10, 0, 0, 2 }, packet.src);
    try testing.expectEqual(Ip4{ 10, 0, 0, 1 }, packet.dst);
    try testing.expectEqual(Protocol.icmp, packet.protocol);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, packet.payload);
}

test "a header with a total length past the bytes is short" {
    var buf: [header_len]u8 = undefined;
    writeHeader(&buf, any, broadcast, 1, 4, 0);
    try testing.expectError(error.Short, parse(&buf));
}

test "subnet match with a 24 bit prefix" {
    try testing.expect(sameSubnet(.{ 192, 168, 1, 9 }, .{ 192, 168, 1, 200 }, 24));
    try testing.expect(!sameSubnet(.{ 192, 168, 1, 9 }, .{ 192, 168, 2, 9 }, 24));
    try testing.expect(sameSubnet(.{ 1, 2, 3, 4 }, .{ 5, 6, 7, 8 }, 0));
    try testing.expect(!sameSubnet(.{ 1, 2, 3, 4 }, .{ 1, 2, 3, 5 }, 32));
}

test "a prefix above 32 matches no subnet" {
    try testing.expect(!sameSubnet(.{ 1, 2, 3, 4 }, .{ 1, 2, 3, 4 }, 33));
    try testing.expect(!sameSubnet(.{ 1, 2, 3, 4 }, .{ 1, 2, 3, 4 }, 63));
}

test "a mask gives its prefix only when its ones are contiguous" {
    try testing.expectEqual(@as(?u6, 24), prefixFromMask(.{ 255, 255, 255, 0 }));
    try testing.expectEqual(@as(?u6, 32), prefixFromMask(broadcast));
    try testing.expectEqual(@as(?u6, 0), prefixFromMask(any));
    try testing.expectEqual(@as(?u6, 23), prefixFromMask(.{ 255, 255, 254, 0 }));
    try testing.expectEqual(null, prefixFromMask(.{ 255, 0, 255, 0 }));
    try testing.expectEqual(null, prefixFromMask(.{ 0, 0, 0, 255 }));
}

fn byteChecksum(parts: []const []const u8, initial: u32) u16 {
    var sum: u64 = initial;
    var high = true;
    for (parts) |part| for (part) |byte| {
        sum += if (high) @as(u64, byte) << 8 else byte;
        high = !high;
    };
    return ~fold(sum);
}

test "checksum matches a byte sum for each alignment, length and split" {
    var bytes: [80]u8 align(8) = undefined;
    for (&bytes, 0..) |*b, k| b.* = @truncate(k *% 151 +% 7);
    for (0..8) |start| for (0..64) |len| for (0..len + 1) |split| {
        const all = bytes[start..][0..len];
        const parts = [_][]const u8{ all[0..split], all[split..] };
        try testing.expectEqual(byteChecksum(&parts, 0x1234), checksum(&parts, 0x1234));
    };
}

test "checksum of all ones and all zeros matches a byte sum" {
    const ones: [40]u8 = @splat(0xff);
    const zeros: [40]u8 = @splat(0);
    try testing.expectEqual(byteChecksum(&.{&ones}, 0), checksum(&.{&ones}, 0));
    try testing.expectEqual(byteChecksum(&.{&zeros}, 0), checksum(&.{&zeros}, 0));
}
