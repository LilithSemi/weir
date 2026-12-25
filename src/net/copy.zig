//! A copy that writes the destination one aligned word at a time, also when
//! the source has a different alignment. On a core with a write-through data
//! cache each store is a memory write, so a byte store per byte is slow.

const std = @import("std");
const builtin = @import("builtin");

const word = @sizeOf(u64);

comptime {
    if (builtin.cpu.arch.endian() != .little) @compileError("the word merge expects little endian");
}

/// `dst` and `src` must not overlap.
pub fn copy(dst: []u8, src: []const u8) void {
    _ = copyImpl(dst, src, false);
}

/// Copies as `copy` does and gives the RFC 1071 sum of `src`, folded to 16 bits
/// and not inverted, as big-endian words from `src[0]`. The sum uses the words
/// that the copy loads.
pub fn copySum(dst: []u8, src: []const u8) u16 {
    return copyImpl(dst, src, true);
}

fn copyImpl(dst: []u8, src: []const u8, comptime summing: bool) u16 {
    std.debug.assert(dst.len >= src.len);
    const len = src.len;
    var sum: u64 = 0;
    var i: usize = 0;
    while (i < len and @intFromPtr(dst.ptr + i) % word != 0) : (i += 1) {
        dst[i] = src[i];
        if (summing) sum += byteSum(i, src[i]);
    }
    // The bytes before `summed` are in `sum`.
    var summed = i;
    if (len - i >= 2 * word) {
        const offset = @intFromPtr(src.ptr + i) % word;
        var body: u64 = 0;
        if (offset == 0) {
            const n = copyAligned(dst[i..len], src[i..len], summing, &body);
            if (summing) sum += orient(body, i);
            i += n;
        } else {
            const head = word - offset;
            if (summing) for (i..i + head) |k| {
                sum += byteSum(k, src[k]);
            };
            const n = copyMerged(dst[i..len], src[i..len], offset, summing, &body);
            if (summing) sum += orient(body, i + head);
            summed = i + head + n;
            i += n;
        }
        summed = @max(summed, i);
    }
    while (i < len) : (i += 1) {
        dst[i] = src[i];
        if (summing and i >= summed) sum += byteSum(i, src[i]);
    }
    return fold(sum);
}

fn byteSum(at: usize, byte: u8) u64 {
    return if (at % 2 == 0) @as(u64, byte) << 8 else byte;
}

/// A little-endian word sum that starts at byte `at`, as a big-endian sum from byte 0.
fn orient(body: u64, at: usize) u64 {
    const le = fold((body & 0xffff_ffff) + (body >> 32));
    return if (at % 2 == 0) @byteSwap(le) else le;
}

fn fold(sum: u64) u16 {
    var s = sum;
    while (s >> 16 != 0) s = (s & 0xffff) + (s >> 16);
    return @intCast(s);
}

fn addWord(body: *u64, w: u64) void {
    body.* +%= w;
    body.* += @intFromBool(body.* < w);
}

fn wordAt(p: [*]const u8) u64 {
    const w: *const u64 = @ptrCast(@alignCast(p));
    return w.*;
}

fn copyAligned(dst: []u8, src: []const u8, comptime summing: bool, body: *u64) usize {
    var i: usize = 0;
    while (dst.len - i >= word) : (i += word) {
        const w = wordAt(src.ptr + i);
        const out: *u64 = @ptrCast(@alignCast(dst.ptr + i));
        out.* = w;
        if (summing) addWord(body, w);
    }
    return i;
}

/// `src` starts `offset` bytes past a word boundary. Each load reads a whole
/// word inside `src`, and the start of the first word comes in byte by byte.
/// The loaded words cover `src[word - offset ..][0..n]` for the `n` it gives.
fn copyMerged(dst: []u8, src: []const u8, offset: usize, comptime summing: bool, body: *u64) usize {
    const shift: u6 = @intCast(offset * 8);
    const head = word - offset;
    var low: u64 = 0;
    for (0..head) |k| low |= @as(u64, src[k]) << @intCast((offset + k) * 8);
    const base = src.ptr + head;
    var i: usize = 0;
    while (head + i + word <= src.len) : (i += word) {
        const high = wordAt(base + i);
        const out: *u64 = @ptrCast(@alignCast(dst.ptr + i));
        out.* = (low >> shift) | (high << @intCast(64 - @as(u7, shift)));
        if (summing) addWord(body, high);
        low = high;
    }
    return i;
}

const testing = std.testing;

fn byteReference(bytes: []const u8) u16 {
    var sum: u64 = 0;
    for (bytes, 0..) |b, k| sum += byteSum(k, b);
    return fold(sum);
}

test "copy matches a byte copy for each alignment and length" {
    var src: [96]u8 align(word) = undefined;
    for (&src, 0..) |*b, k| b.* = @truncate(k *% 37 +% 11);
    for (0..word) |s| for (0..word) |d| for (0..64) |len| {
        var got: [96]u8 align(word) = @splat(0xaa);
        var want: [96]u8 align(word) = @splat(0xaa);
        copy(got[d..][0..len], src[s..][0..len]);
        @memcpy(want[d..][0..len], src[s..][0..len]);
        try testing.expectEqualSlices(u8, &want, &got);
    };
}

test "copySum copies and gives the byte sum for each alignment and length" {
    var src: [96]u8 align(word) = undefined;
    for (&src, 0..) |*b, k| b.* = @truncate(k *% 151 +% 7);
    for (0..word) |s| for (0..word) |d| for (0..64) |len| {
        var got: [96]u8 align(word) = @splat(0xaa);
        var want: [96]u8 align(word) = @splat(0xaa);
        const sum = copySum(got[d..][0..len], src[s..][0..len]);
        @memcpy(want[d..][0..len], src[s..][0..len]);
        try testing.expectEqualSlices(u8, &want, &got);
        try testing.expectEqual(byteReference(src[s..][0..len]), sum);
    };
}

test "copy stops at the length of the source" {
    var dst: [32]u8 align(word) = @splat(0);
    const src: [20]u8 = @splat(0xff);
    copy(&dst, &src);
    try testing.expectEqualSlices(u8, &src, dst[0..20]);
    try testing.expectEqualSlices(u8, &@as([12]u8, @splat(0)), dst[20..]);
}
