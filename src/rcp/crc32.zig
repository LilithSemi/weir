//! CRC-32/ISO-HDLC, the same value as `std.hash.Crc32`, eight bytes per step
//! with eight tables. The body reads aligned 64-bit words.

const std = @import("std");
const builtin = @import("builtin");

comptime {
    if (builtin.cpu.arch.endian() != .little) @compileError("the word step expects little endian");
}

const tables = blk: {
    @setEvalBranchQuota(20_000);
    var t: [8][256]u32 = undefined;
    for (&t[0], 0..) |*e, i| {
        var crc: u32 = i;
        for (0..8) |_| crc = (crc >> 1) ^ ((crc & 1) * 0xedb88320);
        e.* = crc;
    }
    for (1..8) |k| for (0..256) |i| {
        t[k][i] = (t[k - 1][i] >> 8) ^ t[0][t[k - 1][i] & 0xff];
    };
    break :blk t;
};

pub fn hash(bytes: []const u8) u32 {
    var crc: u32 = 0xffff_ffff;
    var i: usize = 0;
    while (i < bytes.len and @intFromPtr(bytes.ptr + i) % 8 != 0) : (i += 1)
        crc = tables[0][(crc ^ bytes[i]) & 0xff] ^ (crc >> 8);
    while (bytes.len - i >= 8) : (i += 8) {
        const p: *const u64 = @ptrCast(@alignCast(bytes.ptr + i));
        const w = p.*;
        const lo: u32 = @as(u32, @truncate(w)) ^ crc;
        const hi: u32 = @truncate(w >> 32);
        crc = tables[7][lo & 0xff] ^ tables[6][(lo >> 8) & 0xff] ^
            tables[5][(lo >> 16) & 0xff] ^ tables[4][lo >> 24] ^
            tables[3][hi & 0xff] ^ tables[2][(hi >> 8) & 0xff] ^
            tables[1][(hi >> 16) & 0xff] ^ tables[0][hi >> 24];
    }
    while (i < bytes.len) : (i += 1)
        crc = tables[0][(crc ^ bytes[i]) & 0xff] ^ (crc >> 8);
    return ~crc;
}

test "hash matches std.hash.Crc32 for each alignment and length" {
    var bytes: [80]u8 align(8) = undefined;
    for (&bytes, 0..) |*b, k| b.* = @truncate(k *% 89 +% 3);
    for (0..8) |start| for (0..72) |len| {
        const s = bytes[start..][0..len];
        try std.testing.expectEqual(std.hash.Crc32.hash(s), hash(s));
    };
}

test "hash of the check string" {
    try std.testing.expectEqual(@as(u32, 0xcbf43926), hash("123456789"));
}
