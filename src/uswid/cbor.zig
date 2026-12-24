//! A small CBOR (RFC 8949) writer for the coSWID tag. It runs at compile time
//! and writes only unsigned integers, text strings, and arrays and maps with
//! a known length. Each function gives the encoded bytes of one item.

const std = @import("std");

const major_uint: u8 = 0 << 5;
const major_text: u8 = 3 << 5;
const major_array: u8 = 4 << 5;
const major_map: u8 = 5 << 5;

/// One map entry. The key is an integer, as coSWID uses. The value is an
/// encoded item.
pub const Entry = struct { key: u64, value: []const u8 };

/// The initial byte and the argument of an item, in the shortest form.
fn head(comptime major: u8, comptime arg: u64) []const u8 {
    return comptime if (arg < 24)
        &[1]u8{major | @as(u8, @intCast(arg))}
    else if (arg <= 0xff)
        &[2]u8{ major | 24, @intCast(arg) }
    else if (arg <= 0xffff)
        &([1]u8{major | 25} ++ std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(arg))))
    else if (arg <= 0xffff_ffff)
        &([1]u8{major | 26} ++ std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(arg))))
    else
        &([1]u8{major | 27} ++ std.mem.toBytes(std.mem.nativeToBig(u64, arg)));
}

pub fn uint(comptime value: u64) []const u8 {
    return head(major_uint, value);
}

pub fn text(comptime s: []const u8) []const u8 {
    return head(major_text, s.len) ++ s;
}

pub fn array(comptime items: []const []const u8) []const u8 {
    var out = head(major_array, items.len);
    for (items) |item| out = out ++ item;
    return out;
}

pub fn map(comptime entries: []const Entry) []const u8 {
    var out = head(major_map, entries.len);
    for (entries) |e| out = out ++ uint(e.key) ++ e.value;
    return out;
}

const expectBytes = std.testing.expectEqualSlices;

test "an unsigned integer takes the shortest head of RFC 8949 appendix A" {
    try expectBytes(u8, &.{0x00}, comptime uint(0));
    try expectBytes(u8, &.{0x17}, comptime uint(23));
    try expectBytes(u8, &.{ 0x18, 0x18 }, comptime uint(24));
    try expectBytes(u8, &.{ 0x18, 0xff }, comptime uint(255));
    try expectBytes(u8, &.{ 0x19, 0x01, 0x00 }, comptime uint(256));
    try expectBytes(u8, &.{ 0x19, 0x40, 0x00 }, comptime uint(16384));
    try expectBytes(u8, &.{ 0x1a, 0x00, 0x0f, 0x42, 0x40 }, comptime uint(1_000_000));
    try expectBytes(u8, &.{ 0x1b, 0x00, 0x00, 0x00, 0xe8, 0xd4, 0xa5, 0x10, 0x00 }, comptime uint(1_000_000_000_000));
}

test "a text string has its byte length in the head" {
    try expectBytes(u8, &.{0x60}, comptime text(""));
    try expectBytes(u8, &.{ 0x64, 'I', 'E', 'T', 'F' }, comptime text("IETF"));
    const long = "abcdefghijklmnopqrstuvwx";
    try expectBytes(u8, &[_]u8{ 0x78, 0x18 } ++ long, comptime text(long));
}

test "arrays and maps count their items, not their bytes" {
    try expectBytes(u8, &.{0x80}, comptime array(&.{}));
    try expectBytes(u8, &.{ 0x83, 0x01, 0x02, 0x03 }, comptime array(&.{ uint(1), uint(2), uint(3) }));
    try expectBytes(u8, &.{ 0xa2, 0x01, 0x02, 0x03, 0x04 }, comptime map(&.{
        .{ .key = 1, .value = uint(2) },
        .{ .key = 3, .value = uint(4) },
    }));
    try expectBytes(u8, &.{ 0xa1, 0x18, 0x1f, 0x62, 'h', 'i' }, comptime map(&.{
        .{ .key = 31, .value = text("hi") },
    }));
}
