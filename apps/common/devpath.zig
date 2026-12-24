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
