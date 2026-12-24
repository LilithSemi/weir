//! An entropy pool for a board with no random source. It hashes the time and
//! the cycle count at each step of the waits for the network. The steps end at
//! times that the PHY and the DHCP server set, so their low bits change.

const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const token_len = 16;

pub const Pool = struct {
    hash: Sha256 = .init(.{}),
    samples: u32 = 0,

    pub fn add(self: *Pool, bytes: []const u8) void {
        self.hash.update(bytes);
    }

    pub fn sample(self: *Pool, time: u64, cycles: u64) void {
        var bytes: [16]u8 = undefined;
        std.mem.writeInt(u64, bytes[0..8], time, .little);
        std.mem.writeInt(u64, bytes[8..16], cycles, .little);
        self.add(&bytes);
        self.samples +%= 1;
    }

    /// The first 16 bytes of the SHA-256 of all the input. The pool keeps its input.
    pub fn token(self: *const Pool) [token_len]u8 {
        var hash = self.hash;
        const digest = hash.finalResult();
        return digest[0..token_len].*;
    }
};

/// A value that goes out on the network, such as a DHCP xid or a TCP ISS. It
/// comes from a label, the MAC and a count only, so it tells nothing about the pool.
pub fn wireId(label: []const u8, mac: [6]u8, count: u32) u32 {
    var hash: u32 = 0x811c9dc5;
    var count_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &count_bytes, count, .little);
    for ([_][]const u8{ label, &mac, &count_bytes }) |part| {
        for (part) |byte| hash = (hash ^ byte) *% 0x01000193;
    }
    return hash;
}

const testing = std.testing;

test "one changed sample gives a different token, and the same input the same token" {
    var a: Pool = .{};
    var b: Pool = .{};
    var c: Pool = .{};
    for (0..100) |i| {
        a.sample(i * 1000, i * 50_000);
        b.sample(i * 1000, i * 50_000 + @intFromBool(i == 57));
        c.sample(i * 1000, i * 50_000);
    }
    try testing.expectEqual(@as(u32, 100), a.samples);
    try testing.expect(!std.mem.eql(u8, &a.token(), &b.token()));
    try testing.expectEqualSlices(u8, &a.token(), &c.token());
}

test "the token is the SHA-256 of the input and more input changes it" {
    var pool: Pool = .{};
    pool.add("mac and unit id");
    var want: [Sha256.digest_length]u8 = undefined;
    Sha256.hash("mac and unit id", &want, .{});
    const first = pool.token();
    try testing.expectEqualSlices(u8, want[0..token_len], &first);
    pool.sample(1, 2);
    try testing.expect(!std.mem.eql(u8, &first, &pool.token()));
}

test "a wire id follows the label, the MAC and the count only" {
    const mac: [6]u8 = .{ 0x02, 1, 2, 3, 4, 5 };
    const id = wireId("xid", mac, 0);
    try testing.expectEqual(id, wireId("xid", mac, 0));
    try testing.expect(id != wireId("xid", mac, 1));
    try testing.expect(id != wireId("iss", mac, 0));
    try testing.expect(id != wireId("xid", .{ 0x02, 1, 2, 3, 4, 6 }, 0));
}
