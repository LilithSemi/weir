const std = @import("std");
const conduit = @import("conduit");
const block = @import("block/block.zig");
const fat = @import("fs/fat.zig");
const RamDisk = @import("block/ramdisk.zig").RamDisk;

const testing = std.testing;
const sector = 512;

const Kind = enum { fat12, fat16, fat32 };

const Layout = struct {
    kind: Kind,
    total: u32,
    fat_sectors: u32,
    root_entries: u16,

    fn rootSectors(l: Layout) u32 {
        return @as(u32, l.root_entries) * 32 / sector;
    }

    fn firstData(l: Layout) u32 {
        return 1 + 2 * l.fat_sectors + l.rootSectors();
    }
};

const fat12: Layout = .{ .kind = .fat12, .total = 600, .fat_sectors = 2, .root_entries = 64 };
const fat16: Layout = .{ .kind = .fat16, .total = 4200, .fat_sectors = 17, .root_entries = 512 };
const fat32: Layout = .{ .kind = .fat32, .total = 128, .fat_sectors = 1, .root_entries = 0 };

const root_cluster = 2;
const efi_cluster = 3;
const dir_clusters = [_]u32{ 4, 9 };
const a_clusters = [_]u32{ 5, 6, 7 };
const long_clusters = [_]u32{ 10, 11 };
const b_cluster = 12;
const long_name = "weir-firmware.cap";
// The bits above the 28-bit FAT32 entry belong to the volume and stay.
const fat32_high: u32 = 0x1000_0000;

const Image = struct {
    layout: Layout,
    bytes: []u8,
    disk: RamDisk,
    dev: block.Device = undefined,

    fn init(layout: Layout) !*Image {
        const img = try testing.allocator.create(Image);
        const bytes = try testing.allocator.alloc(u8, @as(usize, layout.total) * sector);
        @memset(bytes, 0);
        img.* = .{ .layout = layout, .bytes = bytes, .disk = .{ .bytes = bytes } };
        img.build();
        img.dev = img.disk.block();
        return img;
    }

    fn deinit(img: *Image) void {
        testing.allocator.free(img.bytes);
        testing.allocator.destroy(img);
    }

    fn partition(img: *Image) block.Partition {
        return .{ .dev = &img.dev, .base_lba = 0, .num_blocks = img.layout.total };
    }

    fn sectorAt(img: *Image, lba: u32) *[sector]u8 {
        return img.bytes[@as(usize, lba) * sector ..][0..sector];
    }

    fn clusterLba(img: *const Image, cluster: u32) u32 {
        return img.layout.firstData() + cluster - 2;
    }

    fn slot(img: *Image, cluster: u32, index: usize) *[32]u8 {
        return img.sectorAt(img.clusterLba(cluster))[index * 32 ..][0..32];
    }

    fn fatEntry(img: *Image, copy: u32, cluster: u32) u32 {
        const fat_bytes = img.bytes[(1 + copy * img.layout.fat_sectors) * sector ..][0 .. img.layout.fat_sectors * sector];
        return switch (img.layout.kind) {
            .fat32 => std.mem.readInt(u32, fat_bytes[cluster * 4 ..][0..4], .little),
            .fat16 => std.mem.readInt(u16, fat_bytes[cluster * 2 ..][0..2], .little),
            .fat12 => blk: {
                const off = cluster + cluster / 2;
                const v = std.mem.readInt(u16, fat_bytes[off..][0..2], .little);
                break :blk if (cluster & 1 == 0) v & 0xfff else v >> 4;
            },
        };
    }

    fn setFat(img: *Image, cluster: u32, value: u32) void {
        for (0..2) |copy| {
            const fat_bytes = img.bytes[(1 + copy * img.layout.fat_sectors) * sector ..][0 .. img.layout.fat_sectors * sector];
            switch (img.layout.kind) {
                .fat32 => std.mem.writeInt(u32, fat_bytes[cluster * 4 ..][0..4], value, .little),
                .fat16 => std.mem.writeInt(u16, fat_bytes[cluster * 2 ..][0..2], @intCast(value), .little),
                .fat12 => {
                    const off = cluster + cluster / 2;
                    const old = std.mem.readInt(u16, fat_bytes[off..][0..2], .little);
                    const v: u16 = @intCast(value & 0xfff);
                    const new = if (cluster & 1 == 0) (old & 0xf000) | v else (old & 0x000f) | (v << 4);
                    std.mem.writeInt(u16, fat_bytes[off..][0..2], new, .little);
                },
            }
        }
    }

    fn eoc(img: *const Image) u32 {
        return switch (img.layout.kind) {
            .fat12 => 0xfff,
            .fat16 => 0xffff,
            .fat32 => 0x0fff_ffff,
        };
    }

    fn chain(img: *Image, clusters: []const u32) void {
        for (clusters, 0..) |c, i| {
            const next = if (i + 1 < clusters.len) clusters[i + 1] else img.eoc();
            img.setFat(c, next);
        }
    }

    fn build(img: *Image) void {
        const l = img.layout;
        const bpb = img.sectorAt(0);
        std.mem.writeInt(u16, bpb[11..13], sector, .little);
        bpb[13] = 1;
        std.mem.writeInt(u16, bpb[14..16], 1, .little);
        bpb[16] = 2;
        std.mem.writeInt(u16, bpb[17..19], l.root_entries, .little);
        if (l.kind == .fat32) {
            std.mem.writeInt(u32, bpb[32..36], l.total, .little);
            std.mem.writeInt(u32, bpb[36..40], l.fat_sectors, .little);
            std.mem.writeInt(u32, bpb[44..48], root_cluster, .little);
        } else {
            std.mem.writeInt(u16, bpb[19..21], @intCast(l.total), .little);
            std.mem.writeInt(u16, bpb[22..24], @intCast(l.fat_sectors), .little);
        }

        if (l.kind == .fat32) img.chain(&.{root_cluster});
        img.chain(&.{efi_cluster});
        img.chain(&dir_clusters);
        img.chain(&a_clusters);
        img.chain(&long_clusters);
        img.chain(&.{b_cluster});
        if (l.kind == .fat32) img.setFat(a_clusters[0], fat32_high | a_clusters[1]);

        const root = if (l.kind == .fat32)
            img.slot(root_cluster, 0)
        else
            img.sectorAt(1 + 2 * l.fat_sectors)[0..32];
        short(root, "EFI        ", 0x10, efi_cluster, 0);

        short(img.slot(efi_cluster, 0), ".          ", 0x10, efi_cluster, 0);
        short(img.slot(efi_cluster, 1), "..         ", 0x10, 0, 0);
        const uc_short = "UPDATE~1   ";
        lfn(img.slot(efi_cluster, 2), 0x41, "UpdateCapsule", uc_short);
        short(img.slot(efi_cluster, 3), uc_short, 0x10, dir_clusters[0], 0);

        const d0 = dir_clusters[0];
        const d1 = dir_clusters[1];
        short(img.slot(d0, 0), ".          ", 0x10, d0, 0);
        short(img.slot(d0, 1), "..         ", 0x10, efi_cluster, 0);
        short(img.slot(d0, 2), "A       CAP", 0x20, a_clusters[0], 3 * sector);
        for (3..15) |i| img.slot(d0, i)[0] = 0xe5;
        // The long name ends in the next cluster of the directory.
        const long_short = "WEIR-F~1CAP";
        lfn(img.slot(d0, 15), 0x42, long_name[13..], long_short);
        lfn(img.slot(d1, 0), 0x01, long_name[0..13], long_short);
        short(img.slot(d1, 1), long_short, 0x20, long_clusters[0], 2 * sector);
        short(img.slot(d1, 2), "B       CAP", 0x20, b_cluster, 5);

        for (a_clusters ++ long_clusters) |c| @memset(img.sectorAt(img.clusterLba(c)), 0xaa);
        @memcpy(img.sectorAt(img.clusterLba(b_cluster))[0..5], "bbbbb");
    }
};

fn short(ent: *[32]u8, name: *const [11]u8, attr: u8, cluster: u32, size: u32) void {
    @memcpy(ent[0..11], name);
    ent[11] = attr;
    std.mem.writeInt(u16, ent[20..22], @intCast(cluster >> 16), .little);
    std.mem.writeInt(u16, ent[26..28], @intCast(cluster & 0xffff), .little);
    std.mem.writeInt(u32, ent[28..32], size, .little);
}

fn lfn(ent: *[32]u8, seq: u8, part: []const u8, short_name: *const [11]u8) void {
    const pos = [13]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
    ent[0] = seq;
    ent[11] = 0x0f;
    var sum: u8 = 0;
    for (short_name) |c| sum = ((sum & 1) << 7) +% (sum >> 1) +% c;
    ent[13] = sum;
    for (pos, 0..) |p, i| {
        const ch: u16 = if (i < part.len) part[i] else if (i == part.len) 0 else 0xffff;
        std.mem.writeInt(u16, ent[p..][0..2], ch, .little);
    }
}

fn dirLoc() !fat.Loc {
    var ent: fat.DirEnt = .{};
    try testing.expect(fat.lookupComponent(fat.rootLoc(), "EFI", &ent));
    try testing.expect(fat.lookupComponent(.{ .root16 = false, .cluster = ent.cluster }, "UpdateCapsule", &ent));
    return .{ .root16 = false, .cluster = ent.cluster };
}

fn expectNames(loc: fat.Loc, names: []const []const u8) !void {
    var ent: fat.DirEnt = .{};
    for (names, 0..) |name, i| {
        try testing.expect(fat.enumerate(loc, i, &ent));
        var buf: [256]u8 = undefined;
        for (ent.name[0 .. ent.name_units - 1], 0..) |u, k| buf[k] = @intCast(u);
        try testing.expectEqualStrings(name, buf[0 .. ent.name_units - 1]);
    }
    try testing.expect(!fat.enumerate(loc, names.len, &ent));
}

fn deleteBoth(layout: Layout) !void {
    const img = try Image.init(layout);
    defer img.deinit();
    _ = fat.mount(img.partition()) orelse return error.NoMount;
    const loc = try dirLoc();
    try expectNames(loc, &.{ "A.CAP", long_name, "B.CAP" });

    try testing.expect(fat.deleteFile("\\EFI\\UpdateCapsule\\A.CAP"));
    var ent: fat.DirEnt = .{};
    try testing.expect(!fat.lookupComponent(loc, "A.CAP", &ent));
    try testing.expectEqual(@as(u8, 0xe5), img.slot(dir_clusters[0], 2)[0]);
    for (0..2) |copy| {
        for (a_clusters, 0..) |c, i| {
            const want: u32 = if (layout.kind == .fat32 and i == 0) fat32_high else 0;
            try testing.expectEqual(want, img.fatEntry(@intCast(copy), c));
        }
    }
    try expectNames(loc, &.{ long_name, "B.CAP" });

    try testing.expect(fat.deleteFile("\\EFI\\UpdateCapsule\\" ++ long_name));
    try testing.expectEqual(@as(u8, 0xe5), img.slot(dir_clusters[0], 15)[0]);
    try testing.expectEqual(@as(u8, 0xe5), img.slot(dir_clusters[1], 0)[0]);
    try testing.expectEqual(@as(u8, 0xe5), img.slot(dir_clusters[1], 1)[0]);
    for (0..2) |copy| {
        for (long_clusters) |c| try testing.expectEqual(@as(u32, 0), img.fatEntry(@intCast(copy), c));
        try testing.expectEqual(img.eoc(), img.fatEntry(@intCast(copy), b_cluster));
        try testing.expectEqual(dir_clusters[1], img.fatEntry(@intCast(copy), dir_clusters[0]));
    }
    try expectNames(loc, &.{"B.CAP"});

    var buf: [16]u8 = undefined;
    const n = fat.readFile("\\EFI\\UpdateCapsule\\B.CAP", &buf) orelse return error.NoRead;
    try testing.expectEqualStrings("bbbbb", buf[0..n]);
}

test "a fat12 delete frees the chain in each fat and marks the long name" {
    try deleteBoth(fat12);
}

test "a fat16 delete frees the chain in each fat and marks the long name" {
    try deleteBoth(fat16);
}

test "a fat32 delete frees the chain in each fat and keeps the high bits" {
    try deleteBoth(fat32);
}

test "a delete refuses a missing file and a directory" {
    const img = try Image.init(fat16);
    defer img.deinit();
    _ = fat.mount(img.partition()) orelse return error.NoMount;
    const before = try testing.allocator.dupe(u8, img.bytes);
    defer testing.allocator.free(before);
    try testing.expect(!fat.deleteFile("\\EFI\\UpdateCapsule\\C.CAP"));
    try testing.expect(!fat.deleteFile("\\EFI\\UpdateCapsule"));
    try testing.expect(!fat.deleteFile("\\EFI\\NONE\\A.CAP"));
    try testing.expectEqualSlices(u8, before, img.bytes);
}

test "a delete on a device that cannot write changes nothing" {
    const img = try Image.init(fat32);
    defer img.deinit();
    img.dev.write_blocks = null;
    _ = fat.mount(img.partition()) orelse return error.NoMount;
    const before = try testing.allocator.dupe(u8, img.bytes);
    defer testing.allocator.free(before);
    try testing.expect(!fat.deleteFile("\\EFI\\UpdateCapsule\\A.CAP"));
    try testing.expectEqualSlices(u8, before, img.bytes);
    var ent: fat.DirEnt = .{};
    try testing.expect(fat.lookupComponent(try dirLoc(), "A.CAP", &ent));
}

test "the fat cache does not keep a freed entry" {
    const img = try Image.init(fat32);
    defer img.deinit();
    _ = fat.mount(img.partition()) orelse return error.NoMount;
    var buf: [3 * sector]u8 = undefined;
    try testing.expectEqual(@as(?usize, buf.len), fat.readFile("\\EFI\\UpdateCapsule\\A.CAP", &buf));
    try testing.expect(fat.deleteFile("\\EFI\\UpdateCapsule\\A.CAP"));
    // Another writer puts a new file in the freed clusters.
    img.chain(a_clusters[0..2]);
    short(img.slot(dir_clusters[0], 2), "C       CAP", 0x20, a_clusters[0], 2 * sector);
    try testing.expectEqual(@as(?usize, 2 * sector), fat.readFile("\\EFI\\UpdateCapsule\\C.CAP", &buf));
}

test "an orphan long name before a short name gives the short name" {
    const img = try Image.init(fat16);
    defer img.deinit();
    // The orphan fills its entry, so it has no null to set the name length.
    lfn(img.slot(dir_clusters[1], 2), 0x01, "orphan-name-x", "B       CAP");
    short(img.slot(dir_clusters[1], 3), "B       CAP", 0x20, b_cluster, 5);
    _ = fat.mount(img.partition()) orelse return error.NoMount;
    const loc = try dirLoc();
    try expectNames(loc, &.{ "A.CAP", long_name, "B.CAP" });
    var ent: fat.DirEnt = .{};
    try testing.expect(!fat.lookupComponent(loc, "orphan-name-x.cap", &ent));
    try testing.expect(fat.lookupComponent(loc, "B.CAP", &ent));
    var buf: [512]u8 = undefined;
    try testing.expectEqual(@as(?usize, null), fat.readFile("\\EFI\\UpdateCapsule\\orphan-name-x.cap", &buf));
}

test "a long name entry with sequence 0 is an orphan" {
    const img = try Image.init(fat16);
    defer img.deinit();
    lfn(img.slot(dir_clusters[1], 2), 0x40, "bad", "B       CAP");
    short(img.slot(dir_clusters[1], 3), "B       CAP", 0x20, b_cluster, 5);
    _ = fat.mount(img.partition()) orelse return error.NoMount;
    const loc = try dirLoc();
    try expectNames(loc, &.{ "A.CAP", long_name, "B.CAP" });
    var ent: fat.DirEnt = .{};
    try testing.expect(!fat.lookupComponent(loc, "bad", &ent));
    try testing.expect(fat.deleteFile("\\EFI\\UpdateCapsule\\B.CAP"));
    try testing.expectEqual(@as(u8, 0x40), img.slot(dir_clusters[1], 2)[0]);
    try testing.expectEqual(@as(u8, 0xe5), img.slot(dir_clusters[1], 3)[0]);
    try expectNames(loc, &.{ "A.CAP", long_name });
}

test "a fat12 delete frees an entry that straddles two fat sectors" {
    const img = try Image.init(fat12);
    defer img.deinit();
    // Entry 341 starts at byte 511 of the first fat sector.
    const c_clusters = [_]u32{ 340, 341, 342 };
    img.chain(&c_clusters);
    img.setFat(339, 0x123);
    img.setFat(343, 0x456);
    short(img.slot(dir_clusters[1], 3), "C       CAP", 0x20, c_clusters[0], 3 * sector);
    _ = fat.mount(img.partition()) orelse return error.NoMount;
    var buf: [3 * sector]u8 = undefined;
    try testing.expectEqual(@as(?usize, buf.len), fat.readFile("\\EFI\\UpdateCapsule\\C.CAP", &buf));
    try testing.expect(fat.deleteFile("\\EFI\\UpdateCapsule\\C.CAP"));
    for (0..2) |copy| {
        for (c_clusters) |c| try testing.expectEqual(@as(u32, 0), img.fatEntry(@intCast(copy), c));
        try testing.expectEqual(@as(u32, 0x123), img.fatEntry(@intCast(copy), 339));
        try testing.expectEqual(@as(u32, 0x456), img.fatEntry(@intCast(copy), 343));
    }
}
