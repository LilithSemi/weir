//! The record that the hwtest app published, and its request for the host.

const std = @import("std");
pub const record = @import("record.zig");

var stored_record: record.Record = .{};
var have = false;
var wait_asked = false;

/// Copies a valid record. With `wait`, Weir waits for the host after the app exits.
pub fn publish(r: *const record.Record, wait: bool) bool {
    if (!r.valid()) return false;
    stored_record = r.*;
    have = true;
    if (wait) wait_asked = true;
    return true;
}

pub fn stored() ?*const record.Record {
    return if (have) &stored_record else null;
}

/// The bytes for HWTEST_RESULT, or null when no app published a record.
pub fn published() ?[]const u8 {
    return if (have) std.mem.asBytes(&stored_record) else null;
}

/// True one time after a publish that asked for the host.
pub fn takeWait() bool {
    defer wait_asked = false;
    return wait_asked;
}

/// The scratch range of the last good claim, from block `first` to `end`.
pub const Claim = struct { dev: u32, first: u64, end: u64 };

/// True when a write of `count` blocks at `lba` on `dev` is in the claim.
pub fn writeAllowed(claim: ?Claim, dev: u32, lba: u64, count: u32) bool {
    const c = claim orelse return false;
    return dev == c.dev and count > 0 and lba >= c.first and lba < c.end and count <= c.end - lba;
}

const testing = std.testing;

test "publish keeps a valid record and the wait is taken one time" {
    var r: record.Record = .{ .test_count = 1 };
    try testing.expect(!publish(&r, true));
    try testing.expectEqual(@as(?[]const u8, null), published());
    r.seal();
    try testing.expect(publish(&r, true));
    try testing.expectEqual(@as(usize, @sizeOf(record.Record)), published().?.len);
    try testing.expect(takeWait());
    try testing.expect(!takeWait());
}

test "a write must be inside the claim" {
    const c: Claim = .{ .dev = 1, .first = 100, .end = 200 };
    try testing.expect(!writeAllowed(null, 1, 100, 1));
    try testing.expect(!writeAllowed(c, 0, 100, 1));
    try testing.expect(!writeAllowed(c, 1, 100, 0));
    try testing.expect(writeAllowed(c, 1, 100, 100));
    try testing.expect(writeAllowed(c, 1, 199, 1));
    try testing.expect(!writeAllowed(c, 1, 199, 2));
    try testing.expect(!writeAllowed(c, 1, 200, 1));
    try testing.expect(!writeAllowed(c, 1, 99, 1));
}
