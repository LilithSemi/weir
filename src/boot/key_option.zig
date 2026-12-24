//! EFI_KEY_OPTION, the data of a Key#### variable (UEFI 2.10 section 3.1.6).
//! A key option starts its boot option when its key comes at boot.

const std = @import("std");

/// The shift state bits of EFI_BOOT_KEY_DATA, bits 8 to 13.
pub const modifier_mask: u32 = 0x3f00;
const header_len = 10;
const input_key_len = 4;

pub const Error = error{ Truncated, SizeMismatch };

pub const KeyOption = struct {
    modifiers: u32,
    boot_option_crc: u32,
    boot_option: u16,
    /// The EFI_INPUT_KEY array as bytes, 4 for each key.
    keys: []const u8,

    /// True when one key with no shift state starts this option. A serial
    /// terminal gives Weir no shift state and Weir reads one key at boot.
    pub fn matches(o: KeyOption, scan: u16, char: u16) bool {
        if (o.modifiers != 0 or o.keys.len != input_key_len) return false;
        return std.mem.readInt(u16, o.keys[0..2], .little) == scan and
            std.mem.readInt(u16, o.keys[2..4], .little) == char;
    }

    /// True when `boot_option_data` is the Boot#### data that the key option was made for.
    pub fn crcMatches(o: KeyOption, boot_option_data: []const u8) bool {
        return std.hash.Crc32.hash(boot_option_data) == o.boot_option_crc;
    }
};

pub fn parse(data: []const u8) Error!KeyOption {
    if (data.len < header_len) return error.Truncated;
    const key_data = std.mem.readInt(u32, data[0..4], .little);
    const count: usize = key_data >> 30;
    if (data.len != header_len + count * input_key_len) return error.SizeMismatch;
    return .{
        .modifiers = key_data & modifier_mask,
        .boot_option_crc = std.mem.readInt(u32, data[4..8], .little),
        .boot_option = std.mem.readInt(u16, data[8..10], .little),
        .keys = data[header_len..],
    };
}

const testing = std.testing;

fn build(buf: *[14]u8, key_data: u32, crc: u32, boot: u16, scan: u16, char: u16) []const u8 {
    std.mem.writeInt(u32, buf[0..4], key_data, .little);
    std.mem.writeInt(u32, buf[4..8], crc, .little);
    std.mem.writeInt(u16, buf[8..10], boot, .little);
    std.mem.writeInt(u16, buf[10..12], scan, .little);
    std.mem.writeInt(u16, buf[12..14], char, .little);
    return buf;
}

const one_key: u32 = 1 << 30;
const boot_data = "a Boot#### variable";

test "a key option with F12 starts its boot option" {
    var buf: [14]u8 = undefined;
    const opt = try parse(build(&buf, one_key, std.hash.Crc32.hash(boot_data), 5, 0x16, 0));
    try testing.expectEqual(@as(u16, 5), opt.boot_option);
    try testing.expect(opt.matches(0x16, 0));
    try testing.expect(!opt.matches(0x0c, 0));
    try testing.expect(opt.crcMatches(boot_data));
    try testing.expect(!opt.crcMatches("another option"));
}

test "a key option with a shift state does not match a serial key" {
    var buf: [14]u8 = undefined;
    const opt = try parse(build(&buf, one_key | 0x200, 0, 5, 0x16, 0));
    try testing.expect(!opt.matches(0x16, 0));
}

test "a short option and a wrong key count fail" {
    var buf: [14]u8 = undefined;
    const data = build(&buf, 2 << 30, 0, 5, 0x16, 0);
    try testing.expectError(error.SizeMismatch, parse(data));
    try testing.expectError(error.Truncated, parse(data[0..9]));
}

test "a size that does not match the key count fails" {
    var buf: [14]u8 = undefined;
    const data = build(&buf, one_key, 0, 5, 0x16, 0);
    try testing.expectError(error.SizeMismatch, parse(data[0..13]));
    try testing.expectError(error.SizeMismatch, parse(data[0..10]));
    try testing.expectError(error.Truncated, parse(data[0..0]));
    const none = try parse(build(&buf, 0, 0, 5, 0, 0)[0..10]);
    try testing.expect(!none.matches(0, 0));
}
