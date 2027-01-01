//! The result record of the hwtest app, version 1, little endian. riverctl
//! copies this file to read the HWTEST_RESULT reply.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const version: u16 = 1;
pub const slot_count = 16;

pub const Result = enum(u8) { pass = 0, fail = 1, skip = 2 };
pub const Profile = enum(u8) { bringup = 0, production = 1 };
pub const TestId = enum(u8) { memtest = 1, sd_dma = 2, sd_scratch = 3, sd_hash = 4 };

pub const Slot = extern struct {
    id: u8 = 0,
    result: u8 = 0,
    /// The failing bits of lane 0 in the low byte and of lane 1 in the high byte.
    mask: u16 = 0,
    loops: u32 = 0,
    errors: u32 = 0,
    lane0: u32 = 0,
    lane1: u32 = 0,
    data: u32 = 0,
    first: u64 = 0,
};

pub const Record = extern struct {
    magic: [4]u8 = "HWT1".*,
    version: u16 = version,
    profile: u8 = 0,
    result: u8 = 0,
    seed: u64 = 0,
    part_id: u64 = 0,
    serial: [16]u8 = @splat(0),
    test_count: u8 = 0,
    failed: u8 = 0,
    reserved0: [6]u8 = @splat(0),
    slots: [slot_count]Slot = @splat(.{}),
    reserved1: u32 = 0,
    crc: u32 = 0,

    fn sum(r: *const Record) u32 {
        return std.hash.Crc32.hash(std.mem.asBytes(r)[0..@offsetOf(Record, "crc")]);
    }

    pub fn seal(r: *Record) void {
        r.crc = r.sum();
    }

    /// True for a version 1 record with a good CRC.
    pub fn valid(r: *const Record) bool {
        return std.mem.eql(u8, &r.magic, "HWT1") and r.version == version and r.crc == r.sum();
    }

    /// The last line of a run.
    pub fn resultLine(r: *const Record, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const word = if (r.result == @backingInt(Result.pass)) "pass" else "fail";
        try w.print("[hwtest] result {s} {d}/{d}\n", .{ word, r.failed, r.test_count });
    }
};

comptime {
    assert(builtin.cpu.arch.endian() == .little);
    assert(@sizeOf(Slot) == 32);
    assert(@offsetOf(Slot, "first") == 24);
    assert(@offsetOf(Record, "seed") == 8);
    assert(@offsetOf(Record, "serial") == 24);
    assert(@offsetOf(Record, "test_count") == 40);
    assert(@offsetOf(Record, "slots") == 48);
    assert(@offsetOf(Record, "crc") == 564);
    assert(@sizeOf(Record) == 568);
}

const testing = std.testing;

test "a sealed record is valid and a changed byte makes it bad" {
    var r: Record = .{ .seed = 0x1234, .test_count = 4, .failed = 1 };
    r.seal();
    try testing.expect(r.valid());
    r.slots[3].errors = 1;
    try testing.expect(!r.valid());
}

test "the result line gives the failed and the total count" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const r: Record = .{ .result = @backingInt(Result.fail), .test_count = 4, .failed = 1 };
    try r.resultLine(&w);
    try testing.expectEqualStrings("[hwtest] result fail 1/4\n", w.buffered());
}
