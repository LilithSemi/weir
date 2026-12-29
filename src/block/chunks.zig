//! Block transfers split into pieces that fit a bounce buffer.

const std = @import("std");
const conduit = @import("conduit");

const Device = conduit.device.Block;

/// Read `count` blocks through `bounce`. Gives false when the device fails or
/// when one block does not fit in `bounce`.
pub fn read(inner: *const Device, bounce: []u8, lba: u64, count: u32, buf: [*]u8) bool {
    const bs: usize = inner.block_size;
    if (bs == 0 or bs > bounce.len) return false;
    const per_chunk: u32 = @intCast(@min(bounce.len / bs, std.math.maxInt(u32)));
    var done: u32 = 0;
    while (done < count) {
        const n = @min(count - done, per_chunk);
        const bytes = @as(usize, n) * bs;
        if (!inner.readBlocks(lba + done, n, bounce[0..bytes])) return false;
        @memcpy(buf[@as(usize, done) * bs ..][0..bytes], bounce[0..bytes]);
        done += n;
    }
    return true;
}

/// Write `count` blocks through `bounce`. Gives false when the device fails or
/// when one block does not fit in `bounce`.
pub fn write(inner: *const Device, bounce: []u8, lba: u64, count: u32, buf: [*]const u8) bool {
    const bs: usize = inner.block_size;
    if (bs == 0 or bs > bounce.len) return false;
    const per_chunk: u32 = @intCast(@min(bounce.len / bs, std.math.maxInt(u32)));
    var done: u32 = 0;
    while (done < count) {
        const n = @min(count - done, per_chunk);
        const bytes = @as(usize, n) * bs;
        @memcpy(bounce[0..bytes], buf[@as(usize, done) * bs ..][0..bytes]);
        if (!inner.writeBlocks(lba + done, n, bounce[0..bytes])) return false;
        done += n;
    }
    return true;
}

const Fake = struct {
    data: [32 * 4]u8 = undefined,
    calls: u32 = 0,
    fail_at: u32 = std.math.maxInt(u32),

    fn device(self: *Fake) Device {
        return .{
            .ctx = self,
            .block_size = 4,
            .num_blocks = 32,
            .read_blocks = readImpl,
            .write_blocks = writeImpl,
        };
    }

    fn readImpl(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]u8) bool {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.calls > self.fail_at) return false;
        @memcpy(buf[0 .. count * 4], self.data[lba * 4 ..][0 .. count * 4]);
        return true;
    }

    fn writeImpl(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]const u8) bool {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.calls > self.fail_at) return false;
        @memcpy(self.data[lba * 4 ..][0 .. count * 4], buf[0 .. count * 4]);
        return true;
    }
};

test "read splits into bounce sized pieces" {
    var bounce: [32]u8 = undefined;
    for ([_]u32{ 0, 1, 8, 9, 17 }) |count| {
        var fake = Fake{};
        for (&fake.data, 0..) |*b, i| b.* = @truncate(i);
        const dev = fake.device();
        var out: [32 * 4]u8 = @splat(0xaa);
        try std.testing.expect(read(&dev, &bounce, 2, count, &out));
        try std.testing.expectEqualSlices(u8, fake.data[8..][0 .. count * 4], out[0 .. count * 4]);
        try std.testing.expectEqual((count + 7) / 8, fake.calls);
    }
}

test "write splits into bounce sized pieces" {
    var bounce: [32]u8 = undefined;
    for ([_]u32{ 0, 1, 8, 9, 17 }) |count| {
        var fake = Fake{};
        fake.data = @splat(0);
        const dev = fake.device();
        var src: [32 * 4]u8 = undefined;
        for (&src, 0..) |*b, i| b.* = @truncate(i + 1);
        try std.testing.expect(write(&dev, &bounce, 3, count, &src));
        try std.testing.expectEqualSlices(u8, src[0 .. count * 4], fake.data[12..][0 .. count * 4]);
        try std.testing.expectEqual((count + 7) / 8, fake.calls);
    }
}

test "a failing inner call stops the transfer" {
    var bounce: [32]u8 = undefined;
    var fake = Fake{ .fail_at = 1 };
    const dev = fake.device();
    var buf: [32 * 4]u8 = undefined;
    try std.testing.expect(!read(&dev, &bounce, 0, 17, &buf));
    try std.testing.expectEqual(@as(u32, 2), fake.calls);
    fake.calls = 0;
    try std.testing.expect(!write(&dev, &bounce, 0, 17, &buf));
    try std.testing.expectEqual(@as(u32, 2), fake.calls);
}

test "a block size that does not fit gives false" {
    var bounce: [32]u8 = undefined;
    var fake = Fake{};
    var dev = fake.device();
    var buf: [64]u8 = undefined;
    dev.block_size = 0;
    try std.testing.expect(!read(&dev, &bounce, 0, 1, &buf));
    try std.testing.expect(!write(&dev, &bounce, 0, 1, &buf));
    dev.block_size = 64;
    try std.testing.expect(!read(&dev, &bounce, 0, 1, &buf));
    try std.testing.expect(!write(&dev, &bounce, 0, 1, &buf));
    try std.testing.expectEqual(@as(u32, 0), fake.calls);
}
