//! The disks that the setup app shows. It uses no UEFI call.

const std = @import("std");

pub const Disk = struct { blocks: u64, block_size: u32, removable: bool, esp: bool };

/// The size of `d` in decimal units with one decimal, as "31.9 GB". It is in
/// GB from 1 GB up, else in MB. Gives "" when `out` is too small.
pub fn sizeText(d: Disk, out: []u8) []const u8 {
    const bytes = @as(u128, d.blocks) * d.block_size;
    const unit: u128, const name = if (bytes >= 1_000_000_000) .{ 100_000_000, "GB" } else .{ 100_000, "MB" };
    const tenths = (bytes + unit / 2) / unit;
    return std.fmt.bufPrint(out, "{d}.{d} {s}", .{ tenths / 10, tenths % 10, name }) catch "";
}

/// True when the device path nodes `volume` start with the nodes `disk`, so
/// the volume is on that disk.
pub fn onDisk(disk: []const u8, volume: []const u8) bool {
    return disk.len > 0 and std.mem.startsWith(u8, volume, disk);
}

/// True when no other path in `paths` is a proper prefix of `paths[i]`.
/// Weir clears `logical_partition` on partition views too, so a partition
/// is found by its path.
pub fn isWhole(paths: []const []const u8, i: usize) bool {
    for (paths) |p| {
        if (p.len < paths[i].len and onDisk(p, paths[i])) return false;
    }
    return true;
}

const testing = std.testing;

test "the size is in GB from 1 GB up and in MB below" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("31.9 GB", sizeText(.{ .blocks = 62333952, .block_size = 512, .removable = true, .esp = false }, &buf));
    try testing.expectEqualStrings("1.0 MB", sizeText(.{ .blocks = 2048, .block_size = 512, .removable = false, .esp = false }, &buf));
    try testing.expectEqualStrings("1.0 GB", sizeText(.{ .blocks = 1_000_000, .block_size = 1000, .removable = false, .esp = false }, &buf));
    try testing.expectEqualStrings("999.9 MB", sizeText(.{ .blocks = 999_900, .block_size = 1000, .removable = false, .esp = false }, &buf));
    var small: [4]u8 = undefined;
    try testing.expectEqualStrings("", sizeText(.{ .blocks = 62333952, .block_size = 512, .removable = false, .esp = false }, &small));
}

test "a volume is on a disk when its path starts with the disk path" {
    const disk = [_]u8{ 0x01, 0x03, 0x0c, 0x00, 1, 2, 3, 4, 5, 6, 7, 8 };
    const part = disk ++ [_]u8{ 0x04, 0x01, 0x08, 0x00, 1, 0, 0, 0 };
    const other = [_]u8{ 0x01, 0x03, 0x0c, 0x00, 1, 2, 3, 4, 5, 6, 7, 9 } ++ [_]u8{ 0x04, 0x01, 0x08, 0x00, 1, 0, 0, 0 };
    try testing.expect(onDisk(&disk, &part));
    try testing.expect(onDisk(&disk, &disk));
    try testing.expect(!onDisk(&disk, &other));
    try testing.expect(!onDisk(&part, &disk));
    try testing.expect(!onDisk(&.{}, &part));
}

const Listed = struct { count: usize, esp: usize };

fn listed(paths: []const []const u8, volumes: []const []const u8) Listed {
    var l: Listed = .{ .count = 0, .esp = 0 };
    for (paths, 0..) |p, i| {
        if (!isWhole(paths, i)) continue;
        l.count += 1;
        for (volumes) |v| if (onDisk(p, v)) {
            l.esp += 1;
            break;
        };
    }
    return l;
}

const disk_a = [_]u8{ 0x01, 0x04, 0x14, 0x00 } ++ @as([16]u8, @splat(0xaa));
const disk_b = [_]u8{ 0x01, 0x04, 0x14, 0x00 } ++ @as([16]u8, @splat(0xbb));
const part_a = disk_a ++ [_]u8{ 0x04, 0x01, 0x08, 0x00, 1, 0, 0, 0 };

test "a disk and its partition give one disk with an ESP" {
    const l = listed(&.{ &disk_a, &part_a }, &.{&part_a});
    try testing.expectEqual(Listed{ .count = 1, .esp = 1 }, l);
    try testing.expect(isWhole(&.{ &part_a, &disk_a }, 1));
    try testing.expect(!isWhole(&.{ &part_a, &disk_a }, 0));
}

test "a FAT disk with no partition table is one disk with an ESP" {
    try testing.expectEqual(Listed{ .count = 1, .esp = 1 }, listed(&.{&disk_a}, &.{&disk_a}));
}

test "two unrelated disks give two disks" {
    try testing.expectEqual(Listed{ .count = 2, .esp = 0 }, listed(&.{ &disk_a, &disk_b }, &.{}));
}

test "the same path twice and an empty path do not hide a disk" {
    try testing.expectEqual(Listed{ .count = 3, .esp = 0 }, listed(&.{ &disk_a, &disk_a, &.{} }, &.{}));
}
