//! Chunk helpers for printing files that are read in pieces.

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
