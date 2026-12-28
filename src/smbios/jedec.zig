//! Names of DRAM module makers from their JEP106 code in SPD bytes 117 and 118.

const std = @import("std");

const Maker = struct { bank: u8, code: u8, name: []const u8 };

// The raw SPD bytes, with the odd parity bit in bit 7. The bank byte is the
// count of 0x7f continuation codes.
const makers = [_]Maker{
    .{ .bank = 0x80, .code = 0x2c, .name = "Micron" },
    .{ .bank = 0x80, .code = 0xce, .name = "Samsung" },
    .{ .bank = 0x80, .code = 0xad, .name = "SK hynix" },
    .{ .bank = 0x02, .code = 0xfe, .name = "Elpida" },
    .{ .bank = 0x01, .code = 0x98, .name = "Kingston" },
    .{ .bank = 0x01, .code = 0x4f, .name = "Transcend" },
    .{ .bank = 0x01, .code = 0x7a, .name = "Apacer" },
    .{ .bank = 0x01, .code = 0x94, .name = "Smart Modular" },
    .{ .bank = 0x02, .code = 0x9e, .name = "Corsair" },
    .{ .bank = 0x83, .code = 0x0b, .name = "Nanya" },
    .{ .bank = 0x04, .code = 0xcd, .name = "G.Skill" },
    .{ .bank = 0x04, .code = 0xcb, .name = "ADATA" },
    .{ .bank = 0x04, .code = 0xef, .name = "Team Group" },
    .{ .bank = 0x04, .code = 0x43, .name = "Ramaxel" },
    .{ .bank = 0x85, .code = 0x9b, .name = "Crucial" },
    .{ .bank = 0x85, .code = 0x02, .name = "Patriot" },
    .{ .bank = 0x85, .code = 0x51, .name = "Qimonda" },
};

pub const name_max = 16;

comptime {
    for (makers) |m| {
        if (@popCount(m.bank) % 2 == 0 or @popCount(m.code) % 2 == 0) {
            @compileError("jedec: " ++ m.name ++ " has a byte with even parity");
        }
        if (m.name.len > name_max) @compileError("jedec: " ++ m.name ++ " is too long");
    }
}

pub fn name(bank: u8, code: u8) ?[]const u8 {
    for (makers) |m| {
        if (m.bank == bank and m.code == code) return m.name;
    }
    return null;
}

/// The maker name, or `JEDEC 0xBBCC` with the parity bits cleared.
pub fn format(bank: u8, code: u8, out: *[name_max]u8) []const u8 {
    if (name(bank, code)) |n| return n;
    return std.fmt.bufPrint(out, "JEDEC 0x{X:0>2}{X:0>2}", .{ bank & 0x7f, code & 0x7f }) catch unreachable;
}

test "each listed maker has its name" {
    var out: [name_max]u8 = undefined;
    for (makers) |m| {
        try std.testing.expectEqualStrings(m.name, name(m.bank, m.code).?);
        try std.testing.expectEqualStrings(m.name, format(m.bank, m.code, &out));
    }
    try std.testing.expectEqualStrings("Micron", name(0x80, 0x2c).?);
    try std.testing.expectEqualStrings("Crucial", name(0x85, 0x9b).?);
}

test "an unknown maker gives its code without the parity bits" {
    var out: [name_max]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), name(0x05, 0x12));
    try std.testing.expectEqualStrings("JEDEC 0x0512", format(0x05, 0x12, &out));
    try std.testing.expectEqualStrings("JEDEC 0x0512", format(0x85, 0x92, &out));
    try std.testing.expectEqualStrings("JEDEC 0x027E", format(0x02, 0x7e, &out));
}

test "a code with the bank of another maker is not that maker" {
    try std.testing.expectEqual(@as(?[]const u8, null), name(0x01, 0x2c));
}
