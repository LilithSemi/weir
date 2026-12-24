//! ARP for IPv4 over Ethernet, and a small cache of the replies.

const std = @import("std");
const eth = @import("eth.zig");
const ipv4 = @import("ipv4.zig");

const Mac = eth.Mac;
const Ip4 = ipv4.Ip4;

pub const packet_len = 28;

pub const Op = enum(u16) {
    request = 1,
    reply = 2,
};

pub const Packet = struct {
    op: Op,
    sha: Mac,
    spa: Ip4,
    tha: Mac,
    tpa: Ip4,
};

/// Null when the packet is not an Ethernet and IPv4 request or reply.
pub fn parse(bytes: []const u8) ?Packet {
    if (bytes.len < packet_len) return null;
    const header = [_]u8{ 0x00, 0x01, 0x08, 0x00, 6, 4 };
    if (!std.mem.eql(u8, bytes[0..6], &header)) return null;
    return .{
        .op = std.enums.fromInt(Op, std.mem.readInt(u16, bytes[6..8], .big)) orelse return null,
        .sha = bytes[8..14].*,
        .spa = bytes[14..18].*,
        .tha = bytes[18..24].*,
        .tpa = bytes[24..28].*,
    };
}

pub fn write(buf: *[packet_len]u8, packet: Packet) void {
    buf[0..6].* = .{ 0x00, 0x01, 0x08, 0x00, 6, 4 };
    std.mem.writeInt(u16, buf[6..8], @backingInt(packet.op), .big);
    buf[8..14].* = packet.sha;
    buf[14..18].* = packet.spa;
    buf[18..24].* = packet.tha;
    buf[24..28].* = packet.tpa;
}

/// A new address takes the place of the oldest entry when the cache is full.
pub const Cache = struct {
    pub const size = 8;

    const Entry = struct {
        ip: Ip4,
        mac: Mac,
    };

    entries: [size]?Entry = @splat(null),
    next: std.math.IntFittingRange(0, size - 1) = 0,

    pub fn lookup(self: *const Cache, ip: Ip4) ?Mac {
        for (self.entries) |entry| {
            const e = entry orelse continue;
            if (std.mem.eql(u8, &e.ip, &ip)) return e.mac;
        }
        return null;
    }

    pub fn learn(self: *Cache, ip: Ip4, mac: Mac) void {
        for (&self.entries) |*entry| {
            if (entry.*) |*e| {
                if (std.mem.eql(u8, &e.ip, &ip)) {
                    e.mac = mac;
                    return;
                }
            }
        }
        self.entries[self.next] = .{ .ip = ip, .mac = mac };
        self.next = @intCast((@as(usize, self.next) + 1) % size);
    }
};

const testing = std.testing;

test "a written packet parses back" {
    var buf: [packet_len]u8 = undefined;
    const packet: Packet = .{
        .op = .reply,
        .sha = .{ 2, 0, 0, 0, 0, 1 },
        .spa = .{ 10, 0, 0, 1 },
        .tha = .{ 2, 0, 0, 0, 0, 2 },
        .tpa = .{ 10, 0, 0, 2 },
    };
    write(&buf, packet);
    try testing.expectEqual(packet, parse(&buf).?);
}

test "an unknown op does not parse" {
    var buf: [packet_len]u8 = undefined;
    write(&buf, .{ .op = .request, .sha = @splat(0), .spa = @splat(0), .tha = @splat(0), .tpa = @splat(0) });
    buf[7] = 3;
    try testing.expectEqual(null, parse(&buf));
}

test "the cache updates a known address and drops the oldest when full" {
    var cache: Cache = .{};
    for (0..Cache.size) |i| cache.learn(.{ 10, 0, 0, @intCast(i) }, @splat(@intCast(i)));
    cache.learn(.{ 10, 0, 0, 3 }, @splat(0x33));
    try testing.expectEqual(@as(Mac, @splat(0x33)), cache.lookup(.{ 10, 0, 0, 3 }).?);

    cache.learn(.{ 10, 0, 0, 99 }, @splat(0x99));
    try testing.expectEqual(null, cache.lookup(.{ 10, 0, 0, 0 }));
    try testing.expectEqual(@as(Mac, @splat(0x99)), cache.lookup(.{ 10, 0, 0, 99 }).?);
    try testing.expectEqual(@as(Mac, @splat(1)), cache.lookup(.{ 10, 0, 0, 1 }).?);
}
