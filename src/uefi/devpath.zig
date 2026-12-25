//! Device path parts that LoadImage and LocateDevicePath read: the prefix of a
//! path that a handle path matches, and the Media/FilePath node. A device path
//! comes from an app, so each read stays in the slice and each node length is
//! checked.

const std = @import("std");

/// The bound on a device path walk. A real path is much shorter, and a path
/// with no end node must not run into unrelated memory.
pub const max_len = 4096;

/// The Hardware/Vendor node of a disk. The GUID holds "Weir", the controller
/// kind at byte 8 and the controller base at bytes 12 to 19.
pub fn diskVendor(kind: u8, base: u64) [20]u8 {
    var node = [20]u8{
        0x01, 0x04, 0x14, 0x00, // Hardware, Vendor, length 20
        0x57, 0x65, 0x69, 0x72, // "Weir"
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    node[8] = kind;
    std.mem.writeInt(u64, node[12..20], base, .little);
    return node;
}

const type_media = 0x04;
const subtype_file_path = 0x04;
const type_end = 0x7f;

fn nodeLen(dp: []const u8, at: usize) ?usize {
    if (at + 4 > dp.len) return null;
    const len = std.mem.readInt(u16, dp[at + 2 ..][0..2], .little);
    if (len < 4 or at + len > dp.len) return null;
    return len;
}

/// The length of `dp` up to its first end node, or null when the nodes are
/// bad or `dp` holds no end node.
pub fn instanceLen(dp: []const u8) ?usize {
    var at: usize = 0;
    while (true) {
        const len = nodeLen(dp, at) orelse return null;
        if (dp[at] == type_end) return at;
        at += len;
    }
}

/// The length of a whole path, with its end node.
pub fn totalLen(dp: []const u8) ?usize {
    const n = instanceLen(dp) orelse return null;
    return n + 4;
}

pub fn isFilePath(dp: []const u8, at: usize) bool {
    _ = nodeLen(dp, at) orelse return false;
    return dp[at] == type_media and dp[at + 1] == subtype_file_path;
}

/// The offset of the first Media/FilePath node of `dp`.
pub fn firstFilePath(dp: []const u8) ?usize {
    var at: usize = 0;
    while (true) {
        const len = nodeLen(dp, at) orelse return null;
        if (dp[at] == type_end) return null;
        if (isFilePath(dp, at)) return at;
        at += len;
    }
}

/// The index of the longest prefix that `dp` starts with and that a file path
/// node follows. Each prefix is a volume path with no end node.
pub fn longestPrefix(dp: []const u8, prefixes: []const []const u8) ?usize {
    var best: ?usize = null;
    for (prefixes, 0..) |p, i| {
        if (p.len == 0 or !std.mem.startsWith(u8, dp, p)) continue;
        if (!isFilePath(dp, p.len)) continue;
        if (best == null or p.len > prefixes[best.?].len) best = i;
    }
    return best;
}

/// The index of the longest prefix of `dp` that ends on a node boundary of
/// `dp`. Each prefix is a handle path with no end node. An empty prefix does
/// not match.
pub fn longestNodePrefix(dp: []const u8, prefixes: []const []const u8) ?usize {
    var best: ?usize = null;
    for (prefixes, 0..) |p, i| {
        if (p.len == 0 or !std.mem.startsWith(u8, dp, p)) continue;
        if (!isBoundary(dp, p.len)) continue;
        if (best == null or p.len > prefixes[best.?].len) best = i;
    }
    return best;
}

fn isBoundary(dp: []const u8, at: usize) bool {
    var pos: usize = 0;
    while (pos < at) pos += nodeLen(dp, pos) orelse return false;
    return pos == at;
}

/// Decodes the UCS-2 name of the file path node at `at` into `out`. Null when
/// the name has a unit above 0x7f, is empty, or does not fit.
pub fn fileName(dp: []const u8, at: usize, out: []u8) ?[]const u8 {
    std.debug.assert(isFilePath(dp, at));
    const len = nodeLen(dp, at).?;
    const units = dp[at + 4 .. at + len];
    var n: usize = 0;
    var i: usize = 0;
    while (i + 2 <= units.len) : (i += 2) {
        const unit = std.mem.readInt(u16, units[i..][0..2], .little);
        if (unit == 0) break;
        if (unit >= 0x80 or n == out.len) return null;
        out[n] = @intCast(unit);
        n += 1;
    }
    return if (n == 0) null else out[0..n];
}

const testing = std.testing;

fn fileNode(comptime name: []const u8) [4 + (name.len + 1) * 2]u8 {
    var node: [4 + (name.len + 1) * 2]u8 = undefined;
    node[0] = type_media;
    node[1] = subtype_file_path;
    std.mem.writeInt(u16, node[2..4], node.len, .little);
    for (name, 0..) |c, i| std.mem.writeInt(u16, node[4 + i * 2 ..][0..2], c, .little);
    std.mem.writeInt(u16, node[node.len - 2 ..][0..2], 0, .little);
    return node;
}

const end_node = [_]u8{ type_end, 0xff, 4, 0 };
// Hardware/Vendor node, 20 bytes, then Media/Vendor node, 20 bytes.
const disk_node = [_]u8{ 0x01, 0x04, 20, 0 } ++ @as([16]u8, @splat(0xaa));
const vendor_node = [_]u8{ 0x04, 0x03, 20, 0 } ++ @as([16]u8, @splat(0xbb));

test "the longest volume prefix wins and needs a file node after it" {
    const path = disk_node ++ vendor_node ++ fileNode("\\EFI\\apps\\ls.efi") ++ end_node;
    const prefixes = [_][]const u8{ &disk_node, &(disk_node ++ vendor_node), &vendor_node };
    try testing.expectEqual(@as(?usize, 1), longestPrefix(&path, &prefixes));
    // A prefix that a file node does not follow does not match.
    const no_file = disk_node ++ vendor_node ++ end_node;
    try testing.expectEqual(@as(?usize, null), longestPrefix(&no_file, &prefixes));
}

test "the file name decodes from ucs-2 to ascii" {
    const path = disk_node ++ fileNode("\\EFI\\BOOT\\x.efi") ++ end_node;
    const at = firstFilePath(&path).?;
    try testing.expectEqual(disk_node.len, at);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("\\EFI\\BOOT\\x.efi", fileName(&path, at, &buf).?);
}

test "a file name with a unit above ascii fails" {
    var node = fileNode("\\abc");
    std.mem.writeInt(u16, node[6..8], 0x00e9, .little);
    const path = node ++ end_node;
    var buf: [64]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), fileName(&path, 0, &buf));
}

test "a file name that does not fit fails" {
    const path = fileNode("\\toolong") ++ end_node;
    var buf: [4]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), fileName(&path, 0, &buf));
}

test "a node length past the slice or below 4 stops the walk" {
    var bad = disk_node ++ end_node;
    bad[2] = 200;
    try testing.expectEqual(@as(?usize, null), instanceLen(&bad));
    bad[2] = 2;
    try testing.expectEqual(@as(?usize, null), instanceLen(&bad));
    try testing.expectEqual(@as(?usize, null), firstFilePath(&bad));
}

test "the lengths count up to and with the end node" {
    const path = disk_node ++ fileNode("\\a") ++ end_node;
    try testing.expectEqual(@as(?usize, path.len - 4), instanceLen(&path));
    try testing.expectEqual(@as(?usize, path.len), totalLen(&path));
}

test "the longest prefix on a node boundary is the device of a path" {
    const path = disk_node ++ vendor_node ++ fileNode("\\a") ++ end_node;
    const prefixes = [_][]const u8{ &disk_node, &(disk_node ++ vendor_node), &.{} };
    try testing.expectEqual(@as(?usize, 1), longestNodePrefix(&path, &prefixes));
    // A prefix that ends in a node of the path does not match.
    const half = [_][]const u8{(disk_node ++ vendor_node)[0..30]};
    try testing.expectEqual(@as(?usize, null), longestNodePrefix(&path, &half));
    const initrd = [_][]const u8{&vendor_node};
    const initrd_path = vendor_node ++ end_node;
    try testing.expectEqual(@as(?usize, 0), longestNodePrefix(&initrd_path, &initrd));
}

test "the path of the Linux EFI stub finds the initrd node" {
    const linux_initrd = [_]u8{
        0x04, 0x03, 0x14, 0x00, 0x27, 0xe4, 0x68, 0x55, 0xfc, 0x68, 0x3d, 0x4f,
        0xac, 0x74, 0xca, 0x55, 0x52, 0x31, 0xcc, 0x68, 0x7f, 0xff, 0x04, 0x00,
    };
    const prefixes = [_][]const u8{ &disk_node, linux_initrd[0..20] };
    try testing.expectEqual(@as(?usize, 1), longestNodePrefix(&linux_initrd, &prefixes));
}

test "a pci disk path holds kind 4 and the bus, device and function" {
    const node = diskVendor(4, (0 << 8) | (2 << 3) | 1);
    try testing.expectEqualSlices(u8, &.{
        0x01, 0x04, 0x14, 0x00, 0x57, 0x65, 0x69, 0x72, 0x04, 0x00,
        0x00, 0x00, 0x11, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    }, &node);
}
