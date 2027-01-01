//! GPT partition table parsing: find the EFI System Partition, or a partition by its unique GUID.

const std = @import("std");
const block = @import("block.zig");

// ESP partition type GUID C12A7328-F81F-11D2-BA4B-00A0C93EC93B, on-disk bytes.
const ESP_TYPE = [16]u8{
    0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11,
    0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b,
};

fn isZero(g: []const u8) bool {
    for (g) |b| if (b != 0) return false;
    return true;
}

const Entry = struct { type_guid: [16]u8, part: block.Partition };

/// Walks the used entries of the GPT on `dev`.
const Entries = struct {
    dev: *const block.Device,
    lba: u64,
    count: u32,
    size: u32,
    index: u32 = 0,
    failed: bool = false,
    sector: [512]u8 = undefined,

    fn init(dev: *const block.Device) ?Entries {
        var sec: [512]u8 = undefined;
        if (!dev.readBlocks(1, 1, &sec)) return null; // GPT header lives at LBA 1
        if (!std.mem.eql(u8, sec[0..8], "EFI PART")) return null;
        const size = std.mem.readInt(u32, sec[84..88], .little);
        if (size < 128 or size > 512) return null;
        return .{
            .dev = dev,
            .lba = std.mem.readInt(u64, sec[72..80], .little),
            .count = std.mem.readInt(u32, sec[80..84], .little),
            .size = size,
        };
    }

    /// The next used entry. Null at the end, or with `failed` set when an entry block cannot be read.
    fn next(it: *Entries) ?Entry {
        const per_sector = 512 / it.size;
        while (it.index < it.count) {
            const i = it.index;
            it.index += 1;
            if (i % per_sector == 0) {
                const lba = std.math.add(u64, it.lba, i / per_sector) catch {
                    it.failed = true;
                    return null;
                };
                if (!it.dev.readBlocks(lba, 1, &it.sector)) {
                    it.failed = true;
                    return null;
                }
            }
            const e = it.sector[(i % per_sector) * it.size ..];
            if (isZero(e[0..16])) continue; // unused entry
            const start = std.mem.readInt(u64, e[32..40], .little);
            const end = std.mem.readInt(u64, e[40..48], .little);
            if (end < start) continue;
            var part = block.Partition{
                .dev = it.dev,
                .base_lba = start,
                .num_blocks = std.math.add(u64, end - start, 1) catch continue,
                .number = i + 1,
            };
            @memcpy(&part.signature, e[16..32]); // unique partition GUID
            return .{ .type_guid = e[0..16].*, .part = part };
        }
        return null;
    }
};

/// Find the ESP on `dev`. Falls back to the first defined partition if no entry
/// carries the ESP type GUID. Returns null if there is no usable GPT.
pub fn findEsp(dev: *const block.Device) ?block.Partition {
    var it = Entries.init(dev) orelse return null;
    var fallback: ?block.Partition = null;
    while (it.next()) |e| {
        if (std.mem.eql(u8, &e.type_guid, &ESP_TYPE)) return e.part;
        if (fallback == null) fallback = e.part;
    }
    return fallback;
}

/// Find the partition whose unique partition GUID is `guid`, in GPT byte order.
pub fn findPartition(dev: *const block.Device, guid: *const [16]u8) ?block.Partition {
    if (std.mem.allEqual(u8, guid, 0)) return null;
    var it = Entries.init(dev) orelse return null;
    while (it.next()) |e| {
        if (std.mem.eql(u8, &e.part.signature, guid)) return e.part;
    }
    return null;
}

pub const Free = enum { free, overlap, no_gpt };

/// Whether `count` blocks at `lba` are in the usable area of the GPT on `dev`
/// and outside every partition.
pub fn freeRange(dev: *const block.Device, lba: u64, count: u64) Free {
    var sec: [512]u8 = undefined;
    if (!dev.readBlocks(1, 1, &sec) or !std.mem.eql(u8, sec[0..8], "EFI PART")) return .no_gpt;
    const first = std.mem.readInt(u64, sec[40..48], .little);
    const last = std.mem.readInt(u64, sec[48..56], .little);
    const end = std.math.add(u64, lba, count) catch return .overlap;
    if (count == 0 or lba < first or end - 1 > last) return .overlap;
    var it = Entries.init(dev) orelse return .no_gpt;
    while (it.next()) |e| {
        const part_end = e.part.base_lba +| e.part.num_blocks;
        if (lba < part_end and e.part.base_lba < end) return .overlap;
    }
    if (it.failed) return .no_gpt;
    return .free;
}

const testing = std.testing;
const RamDisk = @import("ramdisk.zig").RamDisk;

const basic_data_type = [16]u8{ 0xa2, 0xa0, 0xd0, 0xeb, 0xe5, 0xb9, 0x33, 0x44, 0x87, 0xc0, 0x68, 0xb6, 0xb7, 0x26, 0x99, 0xc7 };

fn testEntry(bytes: []u8, index: usize, type_guid: [16]u8, unique: [16]u8, first: u64, last: u64) void {
    const e = bytes[2 * 512 + index * 128 ..][0..128];
    @memcpy(e[0..16], &type_guid);
    @memcpy(e[16..32], &unique);
    std.mem.writeInt(u64, e[32..40], first, .little);
    std.mem.writeInt(u64, e[40..48], last, .little);
}

/// A 64 block disk with a GPT: a basic data partition, then an ESP.
fn testDisk(bytes: *[64 * 512]u8) void {
    @memcpy(bytes[512..][0..8], "EFI PART");
    std.mem.writeInt(u64, bytes[512 + 72 ..][0..8], 2, .little);
    std.mem.writeInt(u32, bytes[512 + 80 ..][0..4], 4, .little);
    std.mem.writeInt(u32, bytes[512 + 84 ..][0..4], 128, .little);
    testEntry(bytes, 0, basic_data_type, @splat(0xaa), 34, 39);
    testEntry(bytes, 1, ESP_TYPE, @splat(0xbb), 40, 63);
}

test "a partition is found by its unique guid" {
    var bytes: [64 * 512]u8 = @splat(0);
    testDisk(&bytes);
    var disk: RamDisk = .{ .bytes = &bytes };
    const dev = disk.block();
    const esp = findPartition(&dev, &@as([16]u8, @splat(0xbb))).?;
    try testing.expectEqual(@as(u32, 2), esp.number);
    try testing.expectEqual(@as(u64, 40), esp.base_lba);
    try testing.expectEqual(@as(u64, 24), esp.num_blocks);
    try testing.expectEqual(@as(u32, 1), findPartition(&dev, &@as([16]u8, @splat(0xaa))).?.number);
    try testing.expectEqual(@as(?block.Partition, null), findPartition(&dev, &@as([16]u8, @splat(0xcc))));
    try testing.expectEqual(@as(u32, 2), findEsp(&dev).?.number);
}

test "a disk with no GPT header has no partition" {
    var bytes: [64 * 512]u8 = @splat(0);
    var disk: RamDisk = .{ .bytes = &bytes };
    const dev = disk.block();
    try testing.expectEqual(@as(?block.Partition, null), findEsp(&dev));
    try testing.expectEqual(@as(?block.Partition, null), findPartition(&dev, &@as([16]u8, @splat(0xbb))));
}

test "an entry that ends before it starts is skipped" {
    var bytes: [64 * 512]u8 = @splat(0);
    testDisk(&bytes);
    testEntry(&bytes, 1, ESP_TYPE, @splat(0xbb), 40, 20);
    var disk: RamDisk = .{ .bytes = &bytes };
    const dev = disk.block();
    try testing.expectEqual(@as(?block.Partition, null), findPartition(&dev, &@as([16]u8, @splat(0xbb))));
    try testing.expectEqual(@as(u32, 1), findEsp(&dev).?.number);
}

/// A 128 block disk with a usable area of blocks 34 to 94 and one partition at 34 to 59.
fn scratchDisk(bytes: *[128 * 512]u8) void {
    @memcpy(bytes[512..][0..8], "EFI PART");
    std.mem.writeInt(u64, bytes[512 + 40 ..][0..8], 34, .little);
    std.mem.writeInt(u64, bytes[512 + 48 ..][0..8], 94, .little);
    std.mem.writeInt(u64, bytes[512 + 72 ..][0..8], 2, .little);
    std.mem.writeInt(u32, bytes[512 + 80 ..][0..4], 4, .little);
    std.mem.writeInt(u32, bytes[512 + 84 ..][0..4], 128, .little);
    testEntry(bytes, 0, basic_data_type, @splat(0xaa), 34, 59);
}

test "a scratch range must be in the usable area and outside each partition" {
    var bytes: [128 * 512]u8 = @splat(0);
    scratchDisk(&bytes);
    var disk: RamDisk = .{ .bytes = &bytes };
    const dev = disk.block();
    try testing.expectEqual(Free.free, freeRange(&dev, 60, 30));
    try testing.expectEqual(Free.overlap, freeRange(&dev, 50, 20));
    try testing.expectEqual(Free.overlap, freeRange(&dev, 90, 10));
    try testing.expectEqual(Free.overlap, freeRange(&dev, 60, 0));
    try testing.expectEqual(Free.free, freeRange(&dev, 60, 35));
    try testing.expectEqual(Free.overlap, freeRange(&dev, 60, 36));
    try testing.expectEqual(Free.overlap, freeRange(&dev, 59, 1));
    try testing.expectEqual(Free.overlap, freeRange(&dev, 33, 1));
    @memset(bytes[512..][0..8], 0);
    try testing.expectEqual(Free.no_gpt, freeRange(&dev, 60, 30));
}

test "a scratch range must be outside the second partition" {
    var bytes: [128 * 512]u8 = @splat(0);
    scratchDisk(&bytes);
    testEntry(&bytes, 1, basic_data_type, @splat(0xbb), 80, 89);
    var disk: RamDisk = .{ .bytes = &bytes };
    const dev = disk.block();
    try testing.expectEqual(Free.free, freeRange(&dev, 60, 20));
    try testing.expectEqual(Free.overlap, freeRange(&dev, 60, 21));
    try testing.expectEqual(Free.overlap, freeRange(&dev, 89, 1));
    try testing.expectEqual(Free.free, freeRange(&dev, 90, 5));
}

test "an entry with no type is not a partition" {
    var bytes: [128 * 512]u8 = @splat(0);
    scratchDisk(&bytes);
    testEntry(&bytes, 1, @splat(0), @splat(0xbb), 60, 70);
    var disk: RamDisk = .{ .bytes = &bytes };
    const dev = disk.block();
    try testing.expectEqual(Free.free, freeRange(&dev, 60, 30));
}

test "a failed read of the entries gives no gpt" {
    var bytes: [128 * 512]u8 = @splat(0);
    scratchDisk(&bytes);
    std.mem.writeInt(u64, bytes[512 + 72 ..][0..8], 200, .little);
    var disk: RamDisk = .{ .bytes = &bytes };
    const dev = disk.block();
    try testing.expectEqual(Free.no_gpt, freeRange(&dev, 60, 30));
}

/// Gives the header at block 1 and zero for each other block, at any LBA.
fn endlessRead(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]u8) bool {
    const header: *const [512]u8 = @ptrCast(ctx);
    @memset(buf[0 .. @as(usize, count) * 512], 0);
    if (lba == 1) @memcpy(buf[0..512], header);
    return true;
}

test "an entry block past the last LBA gives no gpt" {
    var header: [512]u8 = @splat(0);
    @memcpy(header[0..8], "EFI PART");
    std.mem.writeInt(u64, header[40..48], 34, .little);
    std.mem.writeInt(u64, header[48..56], 94, .little);
    std.mem.writeInt(u64, header[72..80], std.math.maxInt(u64), .little);
    std.mem.writeInt(u32, header[80..84], 8, .little);
    std.mem.writeInt(u32, header[84..88], 128, .little);
    const dev: block.Device = .{ .ctx = &header, .block_size = 512, .num_blocks = 128, .read_blocks = endlessRead };
    try testing.expectEqual(Free.no_gpt, freeRange(&dev, 60, 30));
}
