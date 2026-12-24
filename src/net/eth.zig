//! Ethernet II frame headers.

const std = @import("std");

pub const Mac = [6]u8;

pub const header_len = 14;
/// The largest frame without the FCS.
pub const max_frame = 1514;
pub const broadcast: Mac = @splat(0xff);

pub const EtherType = enum(u16) {
    ipv4 = 0x0800,
    arp = 0x0806,
};

pub const Frame = struct {
    dst: Mac,
    src: Mac,
    type: EtherType,
    payload: []const u8,
};

/// Null when the frame is too short or carries a type that the stack does not use.
pub fn parse(frame: []const u8) ?Frame {
    if (frame.len < header_len) return null;
    const raw = std.mem.readInt(u16, frame[12..14], .big);
    return .{
        .dst = frame[0..6].*,
        .src = frame[6..12].*,
        .type = std.enums.fromInt(EtherType, raw) orelse return null,
        .payload = frame[header_len..],
    };
}

pub fn writeHeader(buf: *[header_len]u8, dst: Mac, src: Mac, ether_type: EtherType) void {
    buf[0..6].* = dst;
    buf[6..12].* = src;
    std.mem.writeInt(u16, buf[12..14], @backingInt(ether_type), .big);
}

const testing = std.testing;

test "a header that is written parses back" {
    var buf: [header_len + 2]u8 = undefined;
    writeHeader(buf[0..header_len], broadcast, .{ 2, 0, 0, 0, 0, 1 }, .arp);
    buf[header_len..].* = .{ 0xaa, 0xbb };
    const frame = parse(&buf).?;
    try testing.expectEqual(broadcast, frame.dst);
    try testing.expectEqual(Mac{ 2, 0, 0, 0, 0, 1 }, frame.src);
    try testing.expectEqual(EtherType.arp, frame.type);
    try testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb }, frame.payload);
}

test "an IPv6 frame and a short frame do not parse" {
    var buf: [header_len]u8 = @splat(0);
    std.mem.writeInt(u16, buf[12..14], 0x86dd, .big);
    try testing.expectEqual(null, parse(&buf));
    try testing.expectEqual(null, parse(buf[0 .. header_len - 1]));
}

/// A locally administered address: 0x02 then five bytes of an FNV-1a hash of
/// the inputs.
pub fn localMac(name: []const u8, unit_id: ?u64, time: u64) Mac {
    var hash: u64 = 0xcbf29ce484222325;
    for (name) |byte| hash = (hash ^ byte) *% 0x100000001b3;
    var tail: [16]u8 = undefined;
    std.mem.writeInt(u64, tail[0..8], unit_id orelse 0, .little);
    std.mem.writeInt(u64, tail[8..16], time, .little);
    for (tail) |byte| hash = (hash ^ byte) *% 0x100000001b3;
    var mac: Mac = undefined;
    mac[0] = 0x02;
    mac[1..6].* = std.mem.toBytes(std.mem.nativeToLittle(u64, hash))[0..5].*;
    return mac;
}

test "a local address is locally administered and follows each input" {
    const base = localMac("Estuary", 1, 100);
    try testing.expectEqual(@as(u8, 0x02), base[0]);
    try testing.expectEqual(base, localMac("Estuary", 1, 100));
    try testing.expect(!std.mem.eql(u8, &base, &localMac("Estuary", 2, 100)));
    try testing.expect(!std.mem.eql(u8, &base, &localMac("Estuary", 1, 101)));
    try testing.expect(!std.mem.eql(u8, &base, &localMac("Estuary2", 1, 100)));
}
