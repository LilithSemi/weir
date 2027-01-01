//! The checks of the SD DMA test: the data against the reference, the guard
//! bytes around the buffer, and a bad block that is a copy of another block.

const std = @import("std");

pub const guard_len = 64;
pub const block_len = 512;
pub const sizes = [_]u32{ 1, 8, 16, 17, 64 };
/// Offsets from a 32 B line edge.
pub const offsets = [_]usize{ 0, 32, 8 };

pub fn guardByte(i: usize) u8 {
    return @truncate(0xa5 ^ (i *% 29));
}

pub fn fillGuard(guard: []u8) void {
    for (guard, 0..) |*b, i| b.* = guardByte(i);
}

pub const Check = struct {
    /// The offset of the first byte that is not the reference.
    bad: ?usize = null,
    guard_hit: bool = false,
    /// The first bad block is a copy of another block of the reference.
    repeat: bool = false,

    pub fn ok(c: Check) bool {
        return c.bad == null and !c.guard_hit;
    }
};

fn guardHit(guard: []const u8) bool {
    for (guard, 0..) |b, i| if (b != guardByte(i)) return true;
    return false;
}

/// Checks `got` against the start of `ref`. The repeat search uses all of `ref`.
pub fn check(ref: []const u8, got: []const u8, before: []const u8, after: []const u8) Check {
    std.debug.assert(ref.len >= got.len and ref.len % block_len == 0 and got.len % block_len == 0);
    var c: Check = .{ .guard_hit = guardHit(before) or guardHit(after) };
    for (ref[0..got.len], got, 0..) |r, g, i| {
        if (r != g) {
            c.bad = i;
            break;
        }
    }
    const bad = c.bad orelse return c;
    const blk = bad / block_len;
    const copy = got[blk * block_len ..][0..block_len];
    // A blank block, all one byte value, is no proof of a copy.
    if (uniform(copy)) return c;
    for (0..ref.len / block_len) |j| {
        if (j != blk and std.mem.eql(u8, copy, ref[j * block_len ..][0..block_len])) c.repeat = true;
    }
    return c;
}

fn uniform(block: []const u8) bool {
    for (block) |b| if (b != block[0]) return false;
    return true;
}

/// The LBA of read k of n, spread over the card so that `span` blocks fit after it.
pub fn spread(k: u64, n: u64, blocks: u64, span: u64) u64 {
    if (blocks <= span or n < 2) return 0;
    return (blocks - span) / (n - 1) * k;
}

const testing = std.testing;

fn sample(buf: []u8) void {
    for (buf, 0..) |*b, i| b.* = @truncate(i / block_len * 41 + i);
}

test "a good read with good guards passes" {
    var ref: [4 * block_len]u8 = undefined;
    sample(&ref);
    var got = ref;
    var before: [guard_len]u8 = undefined;
    var after: [guard_len]u8 = undefined;
    fillGuard(&before);
    fillGuard(&after);
    try testing.expect(check(&ref, &got, &before, &after).ok());
}

test "a changed guard byte is a hit" {
    var ref: [block_len]u8 = undefined;
    sample(&ref);
    var before: [guard_len]u8 = undefined;
    var after: [guard_len]u8 = undefined;
    fillGuard(&before);
    fillGuard(&after);
    after[3] ^= 1;
    const c = check(&ref, &ref, &before, &after);
    try testing.expect(c.guard_hit);
    try testing.expectEqual(@as(?usize, null), c.bad);

    after[3] ^= 1;
    before[guard_len - 1] ^= 1;
    try testing.expect(check(&ref, &ref, &before, &after).guard_hit);
}

test "a bad block that is a copy of another block is a repeat" {
    var ref: [4 * block_len]u8 = undefined;
    sample(&ref);
    var got = ref;
    @memcpy(got[2 * block_len ..][0..block_len], ref[0..block_len]);
    var guard: [guard_len]u8 = undefined;
    fillGuard(&guard);
    const c = check(&ref, &got, &guard, &guard);
    try testing.expectEqual(@as(?usize, 2 * block_len), c.bad);
    try testing.expect(c.repeat);

    got = ref;
    got[700] ^= 0x40;
    const one = check(&ref, &got, &guard, &guard);
    try testing.expectEqual(@as(?usize, 700), one.bad);
    try testing.expect(!one.repeat);
}

test "a bad block that is a copy of a reference block after the read is a repeat" {
    var ref: [4 * block_len]u8 = undefined;
    sample(&ref);
    var got: [2 * block_len]u8 = ref[0 .. 2 * block_len].*;
    @memcpy(got[block_len..], ref[3 * block_len ..]);
    var guard: [guard_len]u8 = undefined;
    fillGuard(&guard);
    const c = check(&ref, &got, &guard, &guard);
    try testing.expectEqual(@as(?usize, block_len), c.bad);
    try testing.expect(c.repeat);
}

test "a bad block that equals a blank block of the reference is no repeat" {
    var ref: [4 * block_len]u8 = undefined;
    sample(&ref);
    @memset(ref[block_len..][0..block_len], 0);
    var got = ref;
    @memset(got[3 * block_len ..][0..block_len], 0);
    var guard: [guard_len]u8 = undefined;
    fillGuard(&guard);
    const c = check(&ref, &got, &guard, &guard);
    try testing.expectEqual(@as(?usize, 3 * block_len), c.bad);
    try testing.expect(!c.repeat);
}

test "the reads spread over the card and the last one fits" {
    try testing.expectEqual(@as(u64, 0), spread(0, 4, 1000, 64));
    try testing.expectEqual(@as(u64, 936), spread(3, 4, 1000, 64));
    try testing.expectEqual(@as(u64, 0), spread(1, 4, 10, 64));
}
