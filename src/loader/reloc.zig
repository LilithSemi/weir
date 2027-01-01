//! Base relocation walk for a loaded PE32+ image.

const std = @import("std");
const coff = std.coff;

pub const Error = error{BadPe};

/// Apply the relocation directory at `dir_rva` to `image`, which holds the
/// whole mapped image. A block that does not fit in the directory, or an entry
/// that writes past the image, is bad.
pub fn apply(image: []u8, dir_rva: usize, dir_size: usize, delta: i64) Error!void {
    const hdr_size = @sizeOf(coff.BaseRelocationDirectoryEntry);
    const dir_end = std.math.add(usize, dir_rva, dir_size) catch return error.BadPe;
    if (dir_end > image.len) return error.BadPe;

    var off: usize = 0;
    while (off + hdr_size <= dir_size) {
        // A copy, so an entry that writes into the directory cannot change it.
        const block = std.mem.bytesAsValue(
            coff.BaseRelocationDirectoryEntry,
            image[dir_rva + off ..][0..hdr_size],
        ).*;
        const block_size: usize = block.block_size;
        if (block_size < hdr_size or block_size % 2 != 0 or block_size > dir_size - off) {
            return error.BadPe;
        }

        const count = (block_size - hdr_size) / @sizeOf(u16);
        const entries: [*]align(1) const coff.BaseRelocation =
            @ptrCast(image[dir_rva + off + hdr_size ..].ptr);

        for (entries[0..count]) |e| {
            const target_rva = @as(usize, block.page_rva) + e.offset;
            switch (e.type) {
                .DIR64 => {
                    if (target_rva + 8 > image.len) return error.BadPe;
                    const p: *align(1) u64 = @ptrCast(image.ptr + target_rva);
                    p.* = @bitCast(@as(i64, @bitCast(p.*)) +% delta);
                },
                .HIGHLOW => {
                    if (target_rva + 4 > image.len) return error.BadPe;
                    const p: *align(1) u32 = @ptrCast(image.ptr + target_rva);
                    p.* = @bitCast(@as(i32, @bitCast(p.*)) +% @as(i32, @truncate(delta)));
                },
                // ABSOLUTE entries are padding. riscv64 EFI images relocate
                // through DIR64 only.
                else => {},
            }
        }

        off += block_size;
    }
}

const testing = std.testing;

const test_dir = 0x40;

fn build(image: *[0x100]u8, block_size: u32) void {
    @memset(image, 0);
    std.mem.writeInt(u64, image[0x10..][0..8], 0x1000, .little);
    std.mem.writeInt(u32, image[test_dir..][0..4], 0, .little);
    std.mem.writeInt(u32, image[test_dir + 4 ..][0..4], block_size, .little);
    // One DIR64 entry for offset 0x10, then one ABSOLUTE padding entry.
    std.mem.writeInt(u16, image[test_dir + 8 ..][0..2], 0xa010, .little);
    std.mem.writeInt(u16, image[test_dir + 10 ..][0..2], 0, .little);
}

test "a good block moves the target" {
    var image: [0x100]u8 = undefined;
    build(&image, 12);
    try apply(&image, test_dir, 12, 0x200);
    try testing.expectEqual(@as(u64, 0x1200), std.mem.readInt(u64, image[0x10..][0..8], .little));
}

test "a bad block size is rejected" {
    const sizes = [_]u32{ 0, 6, 11, 13, 14, 0x36325f72 };
    for (sizes) |size| {
        var image: [0x100]u8 = undefined;
        build(&image, size);
        try testing.expectError(error.BadPe, apply(&image, test_dir, 12, 0x200));
        try testing.expectEqual(@as(u64, 0x1000), std.mem.readInt(u64, image[0x10..][0..8], .little));
    }
}

test "a directory outside the image is rejected" {
    var image: [0x100]u8 = undefined;
    build(&image, 12);
    try testing.expectError(error.BadPe, apply(&image, test_dir, 0x100, 0x200));
    try testing.expectError(error.BadPe, apply(&image, 0x100, 12, 0x200));
    try testing.expectError(error.BadPe, apply(&image, std.math.maxInt(usize), 12, 0x200));
}

test "an entry that writes past the image is rejected" {
    var image: [0x100]u8 = undefined;
    build(&image, 12);
    // DIR64 at 0xfc would write 4 bytes past the end.
    std.mem.writeInt(u32, image[test_dir..][0..4], 0xf0, .little);
    std.mem.writeInt(u16, image[test_dir + 8 ..][0..2], 0xa00c, .little);
    try testing.expectError(error.BadPe, apply(&image, test_dir, 12, 0x200));
}

test "an empty block is good" {
    var image: [0x100]u8 = undefined;
    build(&image, 8);
    try apply(&image, test_dir, 8, 0x200);
    try testing.expectEqual(@as(u64, 0x1000), std.mem.readInt(u64, image[0x10..][0..8], .little));
}
