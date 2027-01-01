//! Memory test patterns in memtest86 order. Each pattern writes the range,
//! flushes it out of the D-cache and checks it. An error counts on its byte
//! lane: DRAM x16, even byte address lane 0, odd lane 1.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("hwtest_abi");

pub const first_max = 16;

pub const Stats = struct {
    errors: u64 = 0,
    lanes: [2]u64 = .{ 0, 0 },
    /// The failing bits of lane 0 in the low byte and of lane 1 in the high byte.
    mask: u16 = 0,
    first: [first_max]u64 = @splat(0),
    first_len: u8 = 0,

    /// Counts the word at `addr` when `got` is not `want`. `addr` is 8-byte
    /// aligned, so byte i of the word is on lane i % 2.
    pub fn add(s: *Stats, addr: u64, got: u64, want: u64) void {
        const diff = got ^ want;
        if (diff == 0) return;
        s.errors += 1;
        if (s.first_len < first_max) {
            s.first[s.first_len] = addr;
            s.first_len += 1;
        }
        for (0..8) |i| {
            const bits: u8 = @truncate(diff >> @as(u6, @intCast(i * 8)));
            if (bits == 0) continue;
            const lane: u1 = @truncate(i);
            s.lanes[lane] += 1;
            s.mask |= @as(u16, bits) << @as(u4, lane) * 8;
        }
    }
};

pub const Depth = enum { short, full };

/// The short form: address lines, walking bits, one random pass. The full
/// form adds moving inversions, the inverse random pass and the block move.
pub fn run(m: anytype, depth: Depth, seed: u64, stats: *Stats) void {
    addressLines(m, stats);
    walkingBits(m, stats);
    if (depth == .full) {
        for ([_]u64{ 0, ~@as(u64, 0), 0x5555_5555_5555_5555, 0xaaaa_aaaa_aaaa_aaaa }) |p| movingInversions(m, p, stats);
    }
    random(m, seed, 0, stats);
    if (depth == .full) {
        random(m, seed, ~@as(u64, 0), stats);
        blockMove(m, stats);
    }
}

fn addressLines(m: anytype, stats: *Stats) void {
    for ([_]u64{ 0, ~@as(u64, 0) }) |inv| {
        for (0..m.len()) |i| m.write(i, m.addr(i) ^ inv);
        m.flush();
        for (0..m.len()) |i| stats.add(m.addr(i), m.read(i), m.addr(i) ^ inv);
    }
}

fn walkingBit(addr: u64) u64 {
    return @as(u64, 1) << @as(u6, @truncate(addr / 8));
}

fn walkingBits(m: anytype, stats: *Stats) void {
    for ([_]u64{ 0, ~@as(u64, 0) }) |inv| {
        for (0..m.len()) |i| m.write(i, walkingBit(m.addr(i)) ^ inv);
        m.flush();
        for (0..m.len()) |i| stats.add(m.addr(i), m.read(i), walkingBit(m.addr(i)) ^ inv);
    }
}

fn movingInversions(m: anytype, p: u64, stats: *Stats) void {
    for (0..m.len()) |i| m.write(i, p);
    m.flush();
    for (0..m.len()) |i| {
        stats.add(m.addr(i), m.read(i), p);
        m.write(i, ~p);
    }
    m.flush();
    var i = m.len();
    while (i > 0) {
        i -= 1;
        stats.add(m.addr(i), m.read(i), ~p);
        m.write(i, p);
    }
    m.flush();
    for (0..m.len()) |j| stats.add(m.addr(j), m.read(j), p);
}

/// xorshift64. The state must not be 0.
pub fn xorshift(x: *u64) u64 {
    x.* ^= x.* << 13;
    x.* ^= x.* >> 7;
    x.* ^= x.* << 17;
    return x.*;
}

fn random(m: anytype, seed: u64, inv: u64, stats: *Stats) void {
    var x = seed | 1;
    for (0..m.len()) |i| m.write(i, xorshift(&x) ^ inv);
    m.flush();
    x = seed | 1;
    for (0..m.len()) |i| stats.add(m.addr(i), m.read(i), xorshift(&x) ^ inv);
}

fn blockWord(i: usize) u64 {
    const bit = @as(u64, 1) << @as(u6, @truncate(i / 8));
    return if (i % 2 == 0) bit else ~bit;
}

/// memtest86 test 7: a pattern in the low half, a copy to the high half, a
/// check of both halves.
fn blockMove(m: anytype, stats: *Stats) void {
    const half = m.len() / 2;
    for (0..half) |i| m.write(i, blockWord(i));
    m.flush();
    for (0..half) |i| m.write(half + i, m.read(i));
    m.flush();
    for (0..half) |i| {
        stats.add(m.addr(i), m.read(i), blockWord(i));
        stats.add(m.addr(half + i), m.read(half + i), blockWord(i));
    }
}

/// DRAM for `run`. `flush` reads `evict`, a buffer of twice the D-cache, so
/// the checks read DRAM and not the cache.
pub const Region = struct {
    words: [*]volatile u64,
    count: usize,
    evict: []const volatile u64,

    // One read per cache line, so each line of the direct mapped cache is replaced.
    const line_words = abi.line / @sizeOf(u64);

    pub fn len(r: Region) usize {
        return r.count;
    }
    pub fn addr(r: Region, i: usize) u64 {
        return @intFromPtr(r.words) + i * 8;
    }
    pub fn read(r: Region, i: usize) u64 {
        return r.words[i];
    }
    pub fn write(r: Region, i: usize, v: u64) void {
        r.words[i] = v;
    }
    pub fn flush(r: Region) void {
        switch (builtin.target.cpu.arch) {
            .riscv64 => asm volatile ("fence rw, rw" ::: .{ .memory = true }),
            else => asm volatile ("" ::: .{ .memory = true }),
        }
        var i: usize = 0;
        while (i < r.evict.len) : (i += line_words) _ = r.evict[i];
    }
};

const testing = std.testing;

const Fake = struct {
    cells: [64]u64 = @splat(0),
    base: u64 = 0x8000_0000,
    stuck: ?struct { word: usize, bit: u6 } = null,
    flip: ?struct { word: usize, mask: u64 } = null,
    alias: ?struct { from: usize, to: usize } = null,

    fn cell(f: *const Fake, i: usize) usize {
        if (f.alias) |a| if (i == a.from) return a.to;
        return i;
    }
    fn len(f: *const Fake) usize {
        return f.cells.len;
    }
    fn addr(f: *const Fake, i: usize) u64 {
        return f.base + @as(u64, i) * 8;
    }
    fn read(f: *const Fake, i: usize) u64 {
        var v = f.cells[f.cell(i)];
        if (f.stuck) |s| if (s.word == i) {
            v |= @as(u64, 1) << s.bit;
        };
        if (f.flip) |s| if (s.word == i) {
            v ^= s.mask;
        };
        return v;
    }
    fn write(f: *Fake, i: usize, v: u64) void {
        f.cells[f.cell(i)] = v;
    }
    fn flush(_: *const Fake) void {}
};

test "good memory gives no errors in every pattern" {
    var f: Fake = .{};
    var s: Stats = .{};
    run(&f, .full, 0x1234, &s);
    try testing.expectEqual(@as(u64, 0), s.errors);
}

test "a stuck bit is found on lane 0" {
    var f: Fake = .{ .stuck = .{ .word = 3, .bit = 5 } };
    var s: Stats = .{};
    run(&f, .short, 0x1234, &s);
    try testing.expect(s.errors > 0);
    try testing.expect(s.lanes[0] > 0);
    try testing.expectEqual(@as(u64, 0), s.lanes[1]);
    try testing.expectEqual(@as(u16, 0x0020), s.mask);
    try testing.expectEqual(f.addr(3), s.first[0]);
}

test "a bad byte at an odd address is found on lane 1" {
    var f: Fake = .{ .flip = .{ .word = 7, .mask = 0x1000 } };
    var s: Stats = .{};
    run(&f, .full, 0x1234, &s);
    try testing.expect(s.lanes[1] > 0);
    try testing.expectEqual(@as(u64, 0), s.lanes[0]);
    try testing.expectEqual(@as(u16, 0x1000), s.mask);
}

test "an address alias is found by the address lines" {
    var f: Fake = .{ .alias = .{ .from = 9, .to = 8 } };
    var s: Stats = .{};
    addressLines(&f, &s);
    try testing.expect(s.errors > 0);
    try testing.expectEqual(f.addr(8), s.first[0]);
}

test "only the first 16 bad addresses are kept" {
    var s: Stats = .{};
    for (0..20) |i| s.add(@as(u64, i) * 8, 1, 0);
    try testing.expectEqual(@as(u64, 20), s.errors);
    try testing.expectEqual(@as(u8, first_max), s.first_len);
    try testing.expectEqual(@as(u64, 15 * 8), s.first[15]);
}
