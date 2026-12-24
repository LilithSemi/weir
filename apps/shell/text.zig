//! Text helpers for files: chunks that are read in pieces, and script lines.

const std = @import("std");

pub fn hasUtf16Bom(bytes: []const u8) bool {
    return bytes.len >= 2 and bytes[0] == 0xff and bytes[1] == 0xfe;
}

/// Returns how many bytes at the end of `bytes` start a UTF-8 sequence that
/// the chunk does not finish.
pub fn utf8Tail(bytes: []const u8) usize {
    var back: usize = 1;
    while (back <= @min(bytes.len, 3)) : (back += 1) {
        const b = bytes[bytes.len - back];
        if (b & 0xc0 == 0x80) continue;
        const need = std.unicode.utf8ByteSequenceLength(b) catch return 0;
        return if (need > back) back else 0;
    }
    return 0;
}

/// Returns how many bytes at the end of UTF-16LE `bytes` do not make a whole
/// character: a lone byte, or a high surrogate without its pair.
pub fn utf16Tail(bytes: []const u8) usize {
    const odd = bytes.len % 2;
    const whole = bytes.len - odd;
    if (whole >= 2) {
        const last = std.mem.readInt(u16, bytes[whole - 2 ..][0..2], .little);
        if (last >= 0xd800 and last <= 0xdbff) return odd + 2;
    }
    return odd;
}

/// Gives a script file as UTF-16. A file with a UTF-16 BOM is UTF-16LE, and
/// other files are UTF-8.
pub fn decode(bytes: []const u8, out: []u16) error{ InvalidUtf8, BufferTooSmall }![]const u16 {
    if (hasUtf16Bom(bytes)) {
        const count = (bytes.len - 2) / 2;
        if (count > out.len) return error.BufferTooSmall;
        for (0..count) |i| out[i] = std.mem.readInt(u16, bytes[2 + i * 2 ..][0..2], .little);
        return out[0..count];
    }
    if (bytes.len > out.len) return error.BufferTooSmall;
    return out[0..try std.unicode.utf8ToUtf16Le(out, bytes)];
}

/// Gives the next line of a script without its line end, or null at the end.
/// A line that starts with `#` is a comment and gives an empty line.
pub fn nextLine(units: []const u16, pos: *usize) ?[]const u16 {
    if (pos.* >= units.len) return null;
    const rest = units[pos.*..];
    const end = std.mem.indexOfScalar(u16, rest, '\n') orelse rest.len;
    pos.* += @min(end + 1, rest.len);
    var line = rest[0..end];
    if (line.len != 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    const first = std.mem.indexOfNone(u16, line, &.{ ' ', '\t' }) orelse return line[0..0];
    return if (line[first] == '#') line[0..0] else line;
}

const testing = std.testing;

test "utf8Tail finds a cut sequence" {
    try testing.expectEqual(@as(usize, 0), utf8Tail("abc"));
    try testing.expectEqual(@as(usize, 1), utf8Tail("ab\xc3"));
    try testing.expectEqual(@as(usize, 2), utf8Tail("a\xe2\x82"));
    try testing.expectEqual(@as(usize, 3), utf8Tail("\xf0\x9f\x98"));
    try testing.expectEqual(@as(usize, 0), utf8Tail("a\xc3\xa9"));
    try testing.expectEqual(@as(usize, 0), utf8Tail("\xf0\x9f\x98\x80"));
    try testing.expectEqual(@as(usize, 0), utf8Tail(""));
}

test "utf8Tail leaves bad bytes alone" {
    try testing.expectEqual(@as(usize, 0), utf8Tail("a\xff"));
    try testing.expectEqual(@as(usize, 0), utf8Tail("\x80\x80\x80\x80"));
}

test "utf16Tail finds an odd byte and a split pair" {
    try testing.expectEqual(@as(usize, 0), utf16Tail("a\x00b\x00"));
    try testing.expectEqual(@as(usize, 1), utf16Tail("a\x00b"));
    try testing.expectEqual(@as(usize, 2), utf16Tail("a\x00\x3d\xd8"));
    try testing.expectEqual(@as(usize, 3), utf16Tail("a\x00\x3d\xd8\x00"));
    try testing.expectEqual(@as(usize, 0), utf16Tail("\x3d\xd8\x00\xde"));
}

test "hasUtf16Bom needs both bytes" {
    try testing.expect(hasUtf16Bom("\xff\xfeA\x00"));
    try testing.expect(!hasUtf16Bom("\xfe\xff"));
    try testing.expect(!hasUtf16Bom("\xff"));
}

fn wide(comptime s: []const u8) []const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(s);
}

test "decode reads utf8 and utf16 with a bom" {
    var out: [16]u16 = undefined;
    try testing.expectEqualSlices(u16, wide("ab\u{e9}"), try decode("ab\xc3\xa9", &out));
    try testing.expectEqualSlices(u16, wide("hi"), try decode("\xff\xfeh\x00i\x00", &out));
    try testing.expectError(error.InvalidUtf8, decode("a\xff", &out));
    try testing.expectError(error.BufferTooSmall, decode("0123456789abcdefg", &out));
}

test "nextLine splits lines and drops comments" {
    const script = wide("echo a\r\n  # note\n\nmap\necho b");
    var pos: usize = 0;
    try testing.expectEqualSlices(u16, wide("echo a"), nextLine(script, &pos).?);
    try testing.expectEqual(@as(usize, 0), nextLine(script, &pos).?.len);
    try testing.expectEqual(@as(usize, 0), nextLine(script, &pos).?.len);
    try testing.expectEqualSlices(u16, wide("map"), nextLine(script, &pos).?);
    try testing.expectEqualSlices(u16, wide("echo b"), nextLine(script, &pos).?);
    try testing.expectEqual(@as(?[]const u16, null), nextLine(script, &pos));
}
