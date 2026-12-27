//! Writes a checked capsule image to a flash region and reads it back. The flash
//! is a type parameter, so host tests run the same path on a RAM model.

const std = @import("std");
const format = @import("format.zig");

const Status = format.Status;
const chunk_len = 256;

/// `F` has `erase_size`, `locked() bool`, `erase(off) bool`, `program(off, bytes) bool`
/// and `read(off, buf)`. Offsets are device offsets and `base` is a multiple of `erase_size`.
pub fn writeImage(comptime F: type, f: *F, base: usize, image: []const u8) Status {
    std.debug.assert(base % F.erase_size == 0);
    if (f.locked()) return .auth_error;
    const span = std.mem.alignForward(usize, image.len, F.erase_size);
    var off: usize = 0;
    while (off < span) : (off += F.erase_size) {
        if (!f.erase(base + off)) return .unsuccessful;
    }
    if (!f.program(base, image)) return .unsuccessful;
    var buf: [chunk_len]u8 = undefined;
    off = 0;
    while (off < image.len) : (off += chunk_len) {
        const part = image[off..][0..@min(chunk_len, image.len - off)];
        f.read(base + off, buf[0..part.len]);
        if (!std.mem.eql(u8, buf[0..part.len], part)) return .unsuccessful;
    }
    return .success;
}

const testing = std.testing;

const RamFlash = struct {
    pub const erase_size = 64;

    bytes: [512]u8 = @splat(0),
    is_locked: bool = false,
    fail_erase: bool = false,
    flip_on_program: bool = false,
    erases: usize = 0,
    programs: usize = 0,

    pub fn locked(self: *RamFlash) bool {
        return self.is_locked;
    }

    pub fn erase(self: *RamFlash, off: usize) bool {
        if (self.fail_erase) return false;
        @memset(self.bytes[off..][0..erase_size], 0xff);
        self.erases += 1;
        return true;
    }

    pub fn program(self: *RamFlash, off: usize, data: []const u8) bool {
        for (data, 0..) |b, i| self.bytes[off + i] &= b;
        if (self.flip_on_program) self.bytes[off + data.len / 2] ^= 0x01;
        self.programs += 1;
        return true;
    }

    pub fn read(self: *RamFlash, off: usize, buf: []u8) void {
        @memcpy(buf, self.bytes[off..][0..buf.len]);
    }
};

fn sampleImage() [300]u8 {
    var image: [300]u8 = undefined;
    for (&image, 0..) |*b, i| b.* = @truncate(i * 7 + 3);
    return image;
}

test "a good image is written and read back" {
    var f: RamFlash = .{};
    const image = sampleImage();
    try testing.expectEqual(Status.success, writeImage(RamFlash, &f, 128, &image));
    try testing.expectEqualSlices(u8, &image, f.bytes[128..][0..image.len]);
    try testing.expectEqual(@as(usize, 5), f.erases);
    try testing.expectEqual(@as(u8, 0xff), f.bytes[128 + image.len]);
    try testing.expectEqual(@as(u8, 0), f.bytes[127]);
}

test "a failed erase gives unsuccessful and programs nothing" {
    var f: RamFlash = .{ .fail_erase = true };
    const image = sampleImage();
    try testing.expectEqual(Status.unsuccessful, writeImage(RamFlash, &f, 0, &image));
    try testing.expectEqual(@as(usize, 0), f.programs);
}

test "a locked flash gives auth_error and erases nothing" {
    var f: RamFlash = .{ .is_locked = true };
    const image = sampleImage();
    try testing.expectEqual(Status.auth_error, writeImage(RamFlash, &f, 0, &image));
    try testing.expectEqual(@as(usize, 0), f.erases);
    try testing.expectEqual(@as(usize, 0), f.programs);
    try testing.expectEqual(@as(u8, 0), f.bytes[0]);
}

test "a byte that changes in the program gives unsuccessful from the read back" {
    var f: RamFlash = .{ .flip_on_program = true };
    const image = sampleImage();
    try testing.expectEqual(Status.unsuccessful, writeImage(RamFlash, &f, 64, &image));
    try testing.expectEqual(@as(usize, 1), f.programs);
}
