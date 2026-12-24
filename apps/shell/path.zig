//! Path handling of the shell. A path is an absolute `\a\b` string, and the
//! root is `\`.

const std = @import("std");

pub const max_path = 256;

pub const Volume = struct {
    is_block: bool,
    index: usize,
    /// The text after the colon.
    rest: []const u16,
};

/// Reads a `fsN:` or `blkN:` prefix. Returns null when the text has no prefix.
pub fn splitVolume(text: []const u16) ?Volume {
    const colon = std.mem.indexOfScalar(u16, text, ':') orelse return null;
    const head = text[0..colon];
    const is_block = startsWith(head, "blk");
    if (!is_block and !startsWith(head, "fs")) return null;
    const digits = head[if (is_block) 3 else 2..];
    if (digits.len == 0 or digits.len > 3) return null;
    var index: usize = 0;
    for (digits) |c| {
        if (c < '0' or c > '9') return null;
        index = index * 10 + (c - '0');
    }
    return .{ .is_block = is_block, .index = index, .rest = text[colon + 1 ..] };
}

fn startsWith(text: []const u16, comptime prefix: []const u8) bool {
    if (text.len < prefix.len) return false;
    for (prefix, text[0..prefix.len]) |p, c| {
        if (std.ascii.toLower(@intCast(@min(c, 0x7f))) != p) return false;
    }
    return true;
}

/// Joins `arg` to `cwd` and removes `.` and `..`. Both `\` and `/` separate
/// names. A `..` at the root stays at the root.
pub fn resolve(cwd: []const u16, arg: []const u16, out: *[max_path]u16) error{TooLong}![]const u16 {
    var len: usize = 0;
    if (arg.len == 0 or !isSep(arg[0])) try apply(out, &len, cwd);
    try apply(out, &len, arg);
    if (len == 0) {
        out[0] = '\\';
        len = 1;
    }
    return out[0..len];
}

fn apply(out: *[max_path]u16, len: *usize, text: []const u16) error{TooLong}!void {
    var it = std.mem.tokenizeAny(u16, text, &.{ '\\', '/' });
    while (it.next()) |name| {
        if (std.mem.eql(u16, name, &.{'.'})) continue;
        if (std.mem.eql(u16, name, &.{ '.', '.' })) {
            len.* = std.mem.lastIndexOfScalar(u16, out[0..len.*], '\\') orelse 0;
            continue;
        }
        if (len.* + 1 + name.len > max_path) return error.TooLong;
        out[len.*] = '\\';
        @memcpy(out[len.* + 1 ..][0..name.len], name);
        len.* += 1 + name.len;
    }
}

fn isSep(c: u16) bool {
    return c == '\\' or c == '/';
}

/// True when the last name of `text` has a dot.
pub fn hasExtension(text: []const u16) bool {
    const start = if (std.mem.lastIndexOfAny(u16, text, &.{ '\\', '/', ':' })) |i| i + 1 else 0;
    return std.mem.indexOfScalar(u16, text[start..], '.') != null;
}

/// True when `text` is a bare name, with no volume and no directory.
pub fn isBareName(text: []const u16) bool {
    return std.mem.indexOfAny(u16, text, &.{ '\\', '/', ':' }) == null;
}

const testing = std.testing;

fn wide(comptime text: []const u8) []const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(text);
}

fn expectResolve(comptime want: []const u8, comptime cwd: []const u8, comptime arg: []const u8) !void {
    var out: [max_path]u16 = undefined;
    const got = try resolve(wide(cwd), wide(arg), &out);
    try testing.expectEqualSlices(u16, wide(want), got);
}

test "resolve joins a relative name to the cwd" {
    try expectResolve("\\EFI\\apps", "\\EFI", "apps");
    try expectResolve("\\a", "\\", "a");
}

test "resolve takes an absolute path as it is" {
    try expectResolve("\\x\\y", "\\EFI\\apps", "\\x\\y");
    try expectResolve("\\x\\y", "\\EFI", "/x/y");
}

test "resolve removes dot and dot dot" {
    try expectResolve("\\EFI", "\\EFI\\apps", "..");
    try expectResolve("\\EFI\\apps", "\\EFI", ".\\apps\\.");
    try expectResolve("\\b", "\\a", "..\\b");
}

test "resolve keeps dot dot at the root" {
    try expectResolve("\\", "\\", "..\\..");
    try expectResolve("\\a", "\\", "..\\a");
}

test "resolve gives the root for an empty result" {
    try expectResolve("\\", "\\EFI", "\\");
    try expectResolve("\\", "\\EFI", "..");
    try expectResolve("\\EFI", "\\EFI", "");
}

test "resolve skips double separators" {
    try expectResolve("\\a\\b", "\\", "a\\\\b\\");
}

test "resolve fails on a path that is too long" {
    var long: [max_path]u16 = @splat('a');
    var out: [max_path]u16 = undefined;
    try testing.expectError(error.TooLong, resolve(wide("\\x"), &long, &out));
    try testing.expectError(error.TooLong, resolve(&long, wide("b"), &out));
}

test "splitVolume reads fs and blk prefixes" {
    const a = splitVolume(wide("fs12:\\dir")).?;
    try testing.expect(!a.is_block);
    try testing.expectEqual(@as(usize, 12), a.index);
    try testing.expectEqualSlices(u16, wide("\\dir"), a.rest);
    const b = splitVolume(wide("BLK0:")).?;
    try testing.expect(b.is_block);
    try testing.expectEqual(@as(usize, 0), b.index);
    try testing.expectEqual(@as(usize, 0), b.rest.len);
}

test "splitVolume rejects text that is not a volume" {
    try testing.expectEqual(@as(?Volume, null), splitVolume(wide("fs:")));
    try testing.expectEqual(@as(?Volume, null), splitVolume(wide("fsx:")));
    try testing.expectEqual(@as(?Volume, null), splitVolume(wide("dir\\a:b")));
    try testing.expectEqual(@as(?Volume, null), splitVolume(wide("fs0")));
    try testing.expectEqual(@as(?Volume, null), splitVolume(wide("c:\\")));
}

test "hasExtension looks at the last name only" {
    try testing.expect(hasExtension(wide("app.efi")));
    try testing.expect(hasExtension(wide("fs0:\\a\\b.nsh")));
    try testing.expect(!hasExtension(wide("argtest")));
    try testing.expect(!hasExtension(wide("dir.d\\app")));
    try testing.expect(!hasExtension(wide("fs0:")));
}

test "isBareName refuses a volume and a directory" {
    try testing.expect(isBareName(wide("argtest")));
    try testing.expect(!isBareName(wide("fs0:argtest")));
    try testing.expect(!isBareName(wide(".\\argtest")));
    try testing.expect(!isBareName(wide("a/b")));
}
