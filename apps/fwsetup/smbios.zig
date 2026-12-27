//! Reads the system facts that the setup app shows from an SMBIOS 3 table.
//! It uses no UEFI call.

const std = @import("std");

pub const Info = struct {
    vendor: []const u8 = "",
    version: []const u8 = "",
    date: []const u8 = "",
    manufacturer: []const u8 = "",
    product: []const u8 = "",
    cpu: []const u8 = "",
    harts: u16 = 0,
    ram_mib: u64 = 0,
};

pub const Table = struct { address: u64, len: u32 };

/// The structure table of an SMBIOS 3 entry point. Null when the anchor or
/// the length is wrong.
pub fn entryTable(entry: []const u8) ?Table {
    if (entry.len < 0x18 or !std.mem.eql(u8, entry[0..5], "_SM3_")) return null;
    return .{
        .address = std.mem.readInt(u64, entry[0x10..0x18], .little),
        .len = std.mem.readInt(u32, entry[0x0c..0x10], .little),
    };
}

const Structure = struct { kind: u8, formatted: []const u8, strings: []const u8 };

const Walk = struct {
    table: []const u8,
    at: usize = 0,

    fn next(w: *Walk) ?Structure {
        if (w.at + 4 > w.table.len) return null;
        const len = w.table[w.at + 1];
        if (len < 4 or w.at + len > w.table.len) return null;
        const start = w.at + len;
        var end = start;
        while (end + 1 < w.table.len and !(w.table[end] == 0 and w.table[end + 1] == 0)) end += 1;
        if (end + 1 >= w.table.len) return null;
        const s: Structure = .{ .kind = w.table[w.at], .formatted = w.table[w.at..start], .strings = w.table[start..end] };
        w.at = end + 2;
        if (s.kind == 127) w.at = w.table.len;
        return s;
    }
};

/// The string that the index byte at `offset` of a structure names. The
/// index counts from 1. An index of 0 or past the end gives "".
fn string(s: Structure, offset: usize) []const u8 {
    if (offset >= s.formatted.len) return "";
    const index = s.formatted[offset];
    if (index == 0) return "";
    var it = std.mem.splitScalar(u8, s.strings, 0);
    var n: u8 = 1;
    while (it.next()) |text| : (n += 1) {
        if (n == index) return text;
    }
    return "";
}

fn byte(s: Structure, offset: usize) u8 {
    return if (offset < s.formatted.len) s.formatted[offset] else 0;
}

fn word(s: Structure, comptime T: type, offset: usize) T {
    if (offset + @sizeOf(T) > s.formatted.len) return 0;
    return std.mem.readInt(T, s.formatted[offset..][0..@sizeOf(T)], .little);
}

/// Memory device size in MiB. Bit 15 marks KiB units, and 0x7fff moves the
/// size to the extended field.
fn deviceMib(s: Structure) u64 {
    const size = word(s, u16, 0x0c);
    if (size == 0 or size == 0xffff) return 0;
    if (size == 0x7fff) return word(s, u32, 0x1c) & 0x7fff_ffff;
    if (size & 0x8000 != 0) return (size & 0x7fff) / 1024;
    return size;
}

pub fn read(table: []const u8) Info {
    var info: Info = .{};
    var w: Walk = .{ .table = table };
    while (w.next()) |s| switch (s.kind) {
        0 => {
            info.vendor = string(s, 0x04);
            info.version = string(s, 0x05);
            info.date = string(s, 0x08);
        },
        1 => {
            info.manufacturer = string(s, 0x04);
            info.product = string(s, 0x05);
        },
        4 => {
            if (info.cpu.len == 0) info.cpu = string(s, 0x10);
            const threads = byte(s, 0x25);
            info.harts +|= if (threads != 0) threads else 1;
        },
        17 => info.ram_mib += deviceMib(s),
        else => {},
    };
    return info;
}

const testing = std.testing;

const sample = blk: {
    const t0 = [_]u8{ 0, 0x18, 0, 0, 1, 2, 0, 0, 3 } ++ @as([15]u8, @splat(0)) ++ "Lilith\x001.2\x0012/26/2026\x00\x00".*;
    var t1 = @as([0x1b]u8, @splat(0));
    t1[0] = 1;
    t1[1] = 0x1b;
    t1[4] = 1;
    t1[5] = 2;
    const t1s = t1 ++ "LilithSemi\x00KC705\x00\x00".*;
    var t4 = @as([0x30]u8, @splat(0));
    t4[0] = 4;
    t4[1] = 0x30;
    t4[0x10] = 1;
    t4[0x25] = 2;
    const t4s = t4 ++ "River rc1\x00\x00".*;
    var t17 = @as([0x28]u8, @splat(0));
    t17[0] = 17;
    t17[1] = 0x28;
    std.mem.writeInt(u16, t17[0x0c..0x0e], 0x7fff, .little);
    std.mem.writeInt(u32, t17[0x1c..0x20], 2048, .little);
    const t17s = t17 ++ "\x00\x00".*;
    const end = [_]u8{ 127, 4, 0, 0, 0, 0 };
    break :blk t0 ++ t1s ++ t4s ++ t17s ++ end;
};

test "the facts come from types 0, 1, 4 and 17" {
    const info = read(&sample);
    try testing.expectEqualStrings("Lilith", info.vendor);
    try testing.expectEqualStrings("1.2", info.version);
    try testing.expectEqualStrings("12/26/2026", info.date);
    try testing.expectEqualStrings("LilithSemi", info.manufacturer);
    try testing.expectEqualStrings("KC705", info.product);
    try testing.expectEqualStrings("River rc1", info.cpu);
    try testing.expectEqual(@as(u16, 2), info.harts);
    try testing.expectEqual(@as(u64, 2048), info.ram_mib);
}

test "a cut table gives what was read before the cut" {
    const info = read(sample[0..50]);
    try testing.expectEqualStrings("Lilith", info.vendor);
    try testing.expectEqualStrings("", info.product);
}

test "no cut of the table reads past its end" {
    for (0..sample.len + 1) |n| {
        const copy = try testing.allocator.dupe(u8, sample[0..n]);
        defer testing.allocator.free(copy);
        _ = read(copy);
    }
}

test "the entry point gives the table address and length" {
    var e = @as([0x18]u8, @splat(0));
    @memcpy(e[0..5], "_SM3_");
    std.mem.writeInt(u32, e[0x0c..0x10], 0x200, .little);
    std.mem.writeInt(u64, e[0x10..0x18], 0x8000_1000, .little);
    const t = entryTable(&e).?;
    try testing.expectEqual(@as(u64, 0x8000_1000), t.address);
    try testing.expectEqual(@as(u32, 0x200), t.len);
    e[0] = 'X';
    try testing.expect(entryTable(&e) == null);
}

test "a bad string index gives an empty string" {
    const s: Structure = .{ .kind = 0, .formatted = &.{ 0, 5, 0, 0, 9 }, .strings = "a" };
    try testing.expectEqualStrings("", string(s, 4));
    try testing.expectEqualStrings("", string(s, 0x20));
}
