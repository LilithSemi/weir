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
    std.debug.assert(dst.len >= src.len);
    const len = src.len;
    var i: usize = 0;
    while (i < len and @intFromPtr(dst.ptr + i) % word != 0) : (i += 1) dst[i] = src[i];
    if (len - i >= 2 * word) {
        const offset = @intFromPtr(src.ptr + i) % word;
        i += if (offset == 0) copyAligned(dst[i..len], src[i..len]) else copyMerged(dst[i..len], src[i..len], offset);
    }
    while (i < len) : (i += 1) dst[i] = src[i];
}

fn wordAt(p: [*]const u8) u64 {
    const w: *const u64 = @ptrCast(@alignCast(p));
    return w.*;
}

fn copyAligned(dst: []u8, src: []const u8) usize {
    var i: usize = 0;
    while (dst.len - i >= word) : (i += word) {
        const out: *u64 = @ptrCast(@alignCast(dst.ptr + i));
        out.* = wordAt(src.ptr + i);
    }
    return i;
}

/// `src` starts `offset` bytes past a word boundary. Each load reads a whole
/// word inside `src`, and the start of the first word comes in byte by byte.
fn copyMerged(dst: []u8, src: []const u8, offset: usize) usize {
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
        low = high;
    }
    return i;
}

const testing = std.testing;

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

test "copy stops at the length of the source" {
    var dst: [32]u8 align(word) = @splat(0);
    const src: [20]u8 = @splat(0xff);
    copy(&dst, &src);
    try testing.expectEqualSlices(u8, &src, dst[0..20]);
    try testing.expectEqualSlices(u8, &@as([12]u8, @splat(0)), dst[20..]);
}
