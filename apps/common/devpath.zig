//! Device path bytes that an app builds. It uses no UEFI call.

const std = @import("std");

const type_end = 0x7f;
const end_node = [_]u8{ type_end, 0xff, 4, 0 };

/// The nodes of the device path at `path` before its end node. Null when a
/// node is bad or the walk goes past `max` bytes.
pub fn instance(path: [*]const u8, max: usize) ?[]const u8 {
    var len: usize = 0;
    for (0..max / 4 + 1) |_| {
        if (max - len < 4) return null;
        if (path[len] == type_end) return path[0..len];
        const node_len = std.mem.readInt(u16, path[len + 2 ..][0..2], .little);
        if (node_len < 4 or node_len > max - len) return null;
        len += node_len;
    }
    return null;
}

/// Writes the `volume` nodes, a Media/FilePath node for `name` and an end
/// node into `out`. Gives the length, or null when `out` is too small.
pub fn appendFile(volume: []const u8, name: []const u16, out: []u8) ?usize {
    if (name.len >= std.math.maxInt(u16) / 2) return null;
    const file_len = 4 + (name.len + 1) * 2;
    const total = std.math.add(usize, volume.len, file_len + end_node.len) catch return null;
    if (file_len > std.math.maxInt(u16) or total > out.len) return null;
    @memcpy(out[0..volume.len], volume);
    const node = out[volume.len..][0..file_len];
    node[0] = 0x04;
    node[1] = 0x04;
    std.mem.writeInt(u16, node[2..4], @intCast(file_len), .little);
    for (name, 0..) |unit, i| std.mem.writeInt(u16, node[4 + 2 * i ..][0..2], unit, .little);
    std.mem.writeInt(u16, node[file_len - 2 ..][0..2], 0, .little);
    @memcpy(out[volume.len + file_len ..][0..end_node.len], &end_node);
    return total;
}

const hard_drive_len = 42;

/// The GPT signature of a path that starts with a Media/HardDrive node, the
/// short form that efibootmgr writes. Null for any other path.
pub fn shortHardDrive(path: []const u8) ?[16]u8 {
    if (path.len < hard_drive_len or path[0] != 0x04 or path[1] != 0x01) return null;
    if (std.mem.readInt(u16, path[2..4], .little) != hard_drive_len) return null;
    return path[24..40].*;
}

/// True when the nodes `path` have a Media/HardDrive node with the GPT signature `sig`.
pub fn hasHardDrive(path: []const u8, sig: *const [16]u8) bool {
    var at: usize = 0;
    while (path.len - at >= 4) {
        const len = std.mem.readInt(u16, path[at + 2 ..][0..2], .little);
        if (len < 4 or len > path.len - at) return false;
        const node = path[at..][0..len];
        if (node[0] == 0x04 and node[1] == 0x01 and len == hard_drive_len and std.mem.eql(u8, node[24..40], sig)) return true;
        at += len;
    }
    return false;
}

/// Writes the `volume` nodes and then `rest` (the nodes after the volume and
/// the end node) into `out`. Gives the length, or null when `out` is too small.
pub fn join(volume: []const u8, rest: []const u8, out: []u8) ?usize {
    if (volume.len + rest.len > out.len) return null;
    @memcpy(out[0..volume.len], volume);
    @memcpy(out[volume.len..][0..rest.len], rest);
    return volume.len + rest.len;
}

const testing = std.testing;

const vendor = [_]u8{ 0x04, 0x03, 20, 0 } ++ @as([16]u8, @splat(0xbb));
const end = [_]u8{ 0x7f, 0xff, 4, 0 };

test "a file node follows the volume nodes" {
    const volume = vendor ++ end;
    const nodes = instance(&volume, volume.len).?;
    try testing.expectEqual(@as(usize, 20), nodes.len);
    var out: [64]u8 = undefined;
    const len = appendFile(nodes, std.unicode.utf8ToUtf16LeStringLiteral("\\a.efi"), &out).?;
    const want = vendor ++ [_]u8{ 0x04, 0x04, 18, 0, '\\', 0, 'a', 0, '.', 0, 'e', 0, 'f', 0, 'i', 0, 0, 0 } ++ end;
    try testing.expectEqualSlices(u8, &want, out[0..len]);
}

test "a small buffer and a bad node length fail" {
    const volume = vendor ++ end;
    var small: [24]u8 = undefined;
    try testing.expectEqual(@as(?usize, null), appendFile(volume[0..20], std.unicode.utf8ToUtf16LeStringLiteral("\\a.efi"), &small));
    var bad = volume;
    bad[2] = 2;
    try testing.expectEqual(@as(?[]const u8, null), instance(&bad, bad.len));
    try testing.expectEqual(@as(?[]const u8, null), instance(volume[0..20].ptr, 20));
}

fn hardDrive(sig: u8) [42]u8 {
    var node: [42]u8 = @splat(0);
    node[0] = 0x04;
    node[1] = 0x01;
    node[2] = 42;
    @memset(node[24..40], sig);
    node[40] = 2;
    node[41] = 2;
    return node;
}

test "a short Hard Drive path joins the volume that has the partition" {
    const file = [_]u8{ 0x04, 0x04, 8, 0, 'a', 0, 0, 0 };
    const short = hardDrive(0x5a) ++ file ++ end;
    const sig = shortHardDrive(&short).?;
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(0x5a)), &sig);
    const volume = vendor ++ hardDrive(0x5a);
    try testing.expect(hasHardDrive(&volume, &sig));
    try testing.expect(!hasHardDrive(&vendor, &sig));
    var out: [128]u8 = undefined;
    const len = join(&volume, short[42..], &out).?;
    try testing.expectEqualSlices(u8, &(volume ++ file ++ end), out[0..len]);
    try testing.expectEqual(@as(?[16]u8, null), shortHardDrive(&(vendor ++ end)));
}
