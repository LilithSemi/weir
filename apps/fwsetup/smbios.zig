//! Reads the system facts that the setup app shows from an SMBIOS 3 table.
//! It uses no UEFI call.

const std = @import("std");

pub const Dimm = struct { locator: []const u8, size_mib: u64, maker: []const u8, part: []const u8, serial: []const u8, ranks: u4 };

/// An onboard device. `kind` is the SMBIOS device type without the enabled bit.
pub const Onboard = struct { designation: []const u8, kind: u8, enabled: bool };

/// The SMBIOS onboard device types that the Network section shows.
pub const onboard_ethernet: u8 = 0x05;
pub const onboard_wireless_lan: u8 = 0x0b;

pub const Info = struct {
    vendor: []const u8 = "",
    version: []const u8 = "",
    date: []const u8 = "",
    manufacturer: []const u8 = "",
    product: []const u8 = "",
    cpu: []const u8 = "",
    harts: u16 = 0,
    ram_mib: u64 = 0,
    dimms: [4]Dimm = undefined,
    dimm_count: u8 = 0,
    onboard: [8]Onboard = undefined,
    onboard_count: u8 = 0,
    l1i_kib: u32 = 0,
    l1d_kib: u32 = 0,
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

/// The string that the index byte at `offset` of a structure names, less
/// trailing spaces and NULs. The index counts from 1. An index of 0 or past
/// the end gives "".
fn string(s: Structure, offset: usize) []const u8 {
    if (offset >= s.formatted.len) return "";
    const index = s.formatted[offset];
    if (index == 0) return "";
    var it = std.mem.splitScalar(u8, s.strings, 0);
    var n: u8 = 1;
    while (it.next()) |text| : (n += 1) {
        if (n == index) return std.mem.trimEnd(u8, text, " \x00");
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

/// Installed cache size in KiB. Size 2 is read when the record has it. Its
/// top bit, or bit 15 of the old field, marks 64 KiB units.
fn cacheKib(s: Structure) u32 {
    if (s.formatted.len >= 0x1b) {
        const size = word(s, u32, 0x17);
        return if (size & 0x8000_0000 != 0) (size & 0x7fff_ffff) *| 64 else size;
    }
    const size = word(s, u16, 0x09);
    return if (size & 0x8000 != 0) @as(u32, size & 0x7fff) * 64 else size;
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
        7 => {
            // Bits 2:0 of the configuration give the level less 1.
            if (word(s, u16, 0x05) & 0x7 != 0) continue;
            const kib = cacheKib(s);
            switch (byte(s, 0x11)) {
                3 => if (info.l1i_kib == 0) {
                    info.l1i_kib = kib;
                },
                4 => if (info.l1d_kib == 0) {
                    info.l1d_kib = kib;
                },
                else => {},
            }
        },
        17 => {
            const mib = deviceMib(s);
            info.ram_mib += mib;
            if (info.dimm_count == info.dimms.len) continue;
            info.dimms[info.dimm_count] = .{
                .locator = string(s, 0x10),
                .size_mib = mib,
                .maker = string(s, 0x17),
                .part = string(s, 0x1a),
                .serial = string(s, 0x18),
                .ranks = @truncate(byte(s, 0x1b)),
            };
            info.dimm_count += 1;
        },
        41 => {
            if (info.onboard_count == info.onboard.len) continue;
            const kind = byte(s, 0x05);
            info.onboard[info.onboard_count] = .{
                .designation = string(s, 0x04),
                .kind = kind & 0x7f,
                .enabled = kind & 0x80 != 0,
            };
            info.onboard_count += 1;
        },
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
    t17[0x10] = 1;
    t17[0x17] = 2;
    t17[0x18] = 3;
    t17[0x1a] = 4;
    t17[0x1b] = 0x12;
    const t17s = t17 ++ "DIMM0\x00Kingston    \x00A1B2C3D4\x00KVR16S11/8  \x00\x00".*;
    var m17 = @as([0x1c]u8, @splat(0));
    m17[0] = 17;
    m17[1] = 0x1c;
    std.mem.writeInt(u16, m17[0x0c..0x0e], 1024, .little);
    m17[0x10] = 1;
    m17[0x17] = 2;
    m17[0x1a] = 3;
    const m17s = m17 ++ "U1\x00Unknown\x00Unknown\x00\x00".*;
    const t41a = [_]u8{ 41, 0x0b, 0, 0, 1, 0x85, 1, 0xff, 0xff, 0xff, 0xff } ++ "eth0\x00\x00".*;
    const t41b = [_]u8{ 41, 0x0b, 0, 0, 1, 0x0b, 1, 0xff, 0xff, 0xff, 0xff } ++ "wlan0\x00\x00".*;
    var l1i = @as([0x1b]u8, @splat(0));
    l1i[0] = 7;
    l1i[1] = 0x1b;
    l1i[0x11] = 3;
    std.mem.writeInt(u16, l1i[0x09..0x0b], 32, .little);
    std.mem.writeInt(u32, l1i[0x17..0x1b], 32, .little);
    // An SMBIOS 2.x record with no size 2 field, in 64 KiB units.
    var l1d = @as([0x13]u8, @splat(0));
    l1d[0] = 7;
    l1d[1] = 0x13;
    l1d[0x11] = 4;
    std.mem.writeInt(u16, l1d[0x09..0x0b], 0x8001, .little);
    var l2 = l1i;
    l2[0x05] = 1;
    l2[0x11] = 4;
    const end = [_]u8{ 127, 4, 0, 0, 0, 0 };
    break :blk t0 ++ t1s ++ t4s ++ t17s ++ m17s ++ t41a ++ t41b ++ l1i ++ "\x00\x00".* ++ l1d ++ "\x00\x00".* ++ l2 ++ "\x00\x00".* ++ end;
};

test "each type 17 gives a DIMM with trimmed strings and its ranks" {
    const info = read(&sample);
    try testing.expectEqual(@as(u8, 2), info.dimm_count);
    const a = info.dimms[0];
    try testing.expectEqualStrings("DIMM0", a.locator);
    try testing.expectEqual(@as(u64, 2048), a.size_mib);
    try testing.expectEqualStrings("Kingston", a.maker);
    try testing.expectEqualStrings("KVR16S11/8", a.part);
    try testing.expectEqualStrings("A1B2C3D4", a.serial);
    try testing.expectEqual(@as(u4, 2), a.ranks);
    const b = info.dimms[1];
    try testing.expectEqualStrings("U1", b.locator);
    try testing.expectEqual(@as(u64, 1024), b.size_mib);
    try testing.expectEqualStrings("Unknown", b.maker);
    try testing.expectEqualStrings("Unknown", b.part);
    try testing.expectEqualStrings("", b.serial);
    try testing.expectEqual(@as(u4, 0), b.ranks);
}

test "each type 41 gives an onboard device with its kind and enabled bit" {
    const info = read(&sample);
    try testing.expectEqual(@as(u8, 2), info.onboard_count);
    try testing.expectEqualStrings("eth0", info.onboard[0].designation);
    try testing.expectEqual(@as(u8, 0x05), info.onboard[0].kind);
    try testing.expect(info.onboard[0].enabled);
    try testing.expectEqualStrings("wlan0", info.onboard[1].designation);
    try testing.expectEqual(@as(u8, 0x0b), info.onboard[1].kind);
    try testing.expect(!info.onboard[1].enabled);
}

test "the level 1 type 7 records give the instruction and data cache sizes" {
    const info = read(&sample);
    try testing.expectEqual(@as(u32, 32), info.l1i_kib);
    try testing.expectEqual(@as(u32, 64), info.l1d_kib);
}

test "more DIMMs than the list holds are not kept" {
    var table: [5 * 0x1e + 6]u8 = undefined;
    for (0..5) |i| {
        const rec = table[i * 0x1e ..][0..0x1e];
        @memset(rec, 0);
        rec[0] = 17;
        rec[1] = 0x1c;
        std.mem.writeInt(u16, rec[0x0c..0x0e], 512, .little);
    }
    @memcpy(table[5 * 0x1e ..], &[_]u8{ 127, 4, 0, 0, 0, 0 });
    const info = read(&table);
    try testing.expectEqual(@as(u8, 4), info.dimm_count);
    try testing.expectEqual(@as(u64, 5 * 512), info.ram_mib);
}

test "the facts come from types 0, 1, 4 and 17" {
    const info = read(&sample);
    try testing.expectEqualStrings("Lilith", info.vendor);
    try testing.expectEqualStrings("1.2", info.version);
    try testing.expectEqualStrings("12/26/2026", info.date);
    try testing.expectEqualStrings("LilithSemi", info.manufacturer);
    try testing.expectEqualStrings("KC705", info.product);
    try testing.expectEqualStrings("River rc1", info.cpu);
    try testing.expectEqual(@as(u16, 2), info.harts);
    try testing.expectEqual(@as(u64, 3072), info.ram_mib);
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
