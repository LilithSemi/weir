//! The [hwtest] lines. The result line comes from the record.

const std = @import("std");
const abi = @import("hwtest_abi");
const memtest = @import("memtest.zig");

const record = abi.record;
const Result = record.Result;
const Writer = std.Io.Writer;

/// Loop n of total. A total of 0 runs until a key.
pub const Loop = struct { n: u32 = 1, total: u32 = 1 };

pub fn header(w: *Writer, profile: record.Profile, seed: u64, part: u64) Writer.Error!void {
    try w.print("[hwtest] profile {t}, seed 0x{x}, part 0x{x}\n", .{ profile, seed, part });
}

fn begin(w: *Writer, id: record.TestId, at: Loop, result: Result) Writer.Error!void {
    try w.print("[hwtest] {t}", .{id});
    if (at.total == 0) {
        try w.print(" loop {d}", .{at.n});
    } else if (at.total > 1) {
        try w.print(" loop {d}/{d}", .{ at.n, at.total });
    }
    try w.writeAll(switch (result) {
        .pass => " pass",
        .fail => " fail",
        .skip => " skipped",
    });
}

/// A line with a reason in place of counts.
pub fn note(w: *Writer, id: record.TestId, at: Loop, result: Result, why: []const u8) Writer.Error!void {
    try begin(w, id, at, result);
    try w.print(" ({s})\n", .{why});
}

const kinds = [_][]const u8{ "virtio", "harbor sd", "sd on spi", "ram", "virtio pci" };

pub fn identify(w: *Writer, dev: u32, info: *const abi.DeviceInfo) Writer.Error!void {
    const kind = if (info.kind < kinds.len) kinds[info.kind] else "unknown";
    try w.print("[hwtest] sd device {d}, {s}, {d} blocks of {d} B", .{ dev, kind, info.num_blocks, info.block_size });
    if (info.has_cid != 0) try w.print(", cid {s}", .{&std.fmt.bytesToHex(info.cid, .lower)});
    if (info.has_csd != 0) try w.print(", csd {s}", .{&std.fmt.bytesToHex(info.csd, .lower)});
    try w.writeByte('\n');
}

pub fn memtestCover(w: *Writer, covered_mib: u64, left_mib: u64) Writer.Error!void {
    try w.print("[hwtest] memtest covers {d} MiB, {d} MiB left out\n", .{ covered_mib, left_mib });
}

pub fn memtestLine(w: *Writer, at: Loop, result: Result, mib: u64, s: *const memtest.Stats) Writer.Error!void {
    try begin(w, .memtest, at, result);
    if (s.errors > 0) try w.print(" {d} errors,", .{s.errors});
    try w.print(" {d} MiB, lanes {d}/{d}, masks 0x{x:0>4}\n", .{ mib, s.lanes[0], s.lanes[1], s.mask });
    if (s.first_len == 0) return;
    try w.writeAll("[hwtest] memtest bad");
    for (s.first[0..s.first_len]) |a| try w.print(" 0x{x}", .{a});
    try w.writeByte('\n');
}

pub const DmaStats = struct {
    reads: u32 = 0,
    errors: u32 = 0,
    repeats: u32 = 0,
    /// Reference reads that did not read the same two times.
    unstable: u32 = 0,
    first: ?struct { lba: u64, mode: abi.Mode, off: usize } = null,

    pub fn fault(s: *DmaStats, lba: u64, mode: abi.Mode, off: usize) void {
        s.errors += 1;
        if (s.first == null) s.first = .{ .lba = lba, .mode = mode, .off = off };
    }
};

pub fn dmaLine(w: *Writer, at: Loop, result: Result, s: *const DmaStats) Writer.Error!void {
    try begin(w, .sd_dma, at, result);
    const f = s.first orelse return w.print(" {d} reads\n", .{s.reads});
    try w.print(" {d} errors, first lba {d} mode {t} off 0x{x}, repeats {d}", .{ s.errors, f.lba, f.mode, f.off, s.repeats });
    if (s.unstable > 0) try w.print(", unstable {d}", .{s.unstable});
    try w.writeByte('\n');
}

pub const ScratchStats = struct {
    kib: u64 = 0,
    write_kib_s: u64 = 0,
    read_kib_s: u64 = 0,
    errors: u32 = 0,
    first: u64 = 0,
    slow: bool = false,
};

pub fn scratchLine(w: *Writer, at: Loop, result: Result, s: *const ScratchStats, min_kib_s: u32) Writer.Error!void {
    try begin(w, .sd_scratch, at, result);
    try w.print(" {d} KiB, write {d} KiB/s, read {d} KiB/s", .{ s.kib, s.write_kib_s, s.read_kib_s });
    if (s.errors > 0) try w.print(", {d} errors, first lba {d}", .{ s.errors, s.first });
    if (s.slow) try w.print(", read below {d} KiB/s", .{min_kib_s});
    try w.writeByte('\n');
}

pub fn hashLine(w: *Writer, at: Loop, result: Result, lba: u64, count: u64) Writer.Error!void {
    try begin(w, .sd_hash, at, result);
    try w.print(" lba {d} count {d}{s}\n", .{ lba, count, if (result == .fail) ", hash differs" else "" });
}

const testing = std.testing;

test "the header and the memtest line" {
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try header(&w, .production, 0x1234, 0);
    const s: memtest.Stats = .{};
    try memtestLine(&w, .{}, .pass, 480, &s);
    try testing.expectEqualStrings(
        "[hwtest] profile production, seed 0x1234, part 0x0\n" ++
            "[hwtest] memtest pass 480 MiB, lanes 0/0, masks 0x0000\n",
        w.buffered(),
    );
}

test "the sd_dma fail line has the first bad read" {
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    const s: DmaStats = .{ .reads = 180, .errors = 3, .repeats = 3, .first = .{ .lba = 81920, .mode = .read_same, .off = 0x1e00 } };
    try dmaLine(&w, .{}, .fail, &s);
    try testing.expectEqualStrings("[hwtest] sd_dma fail 3 errors, first lba 81920 mode read_same off 0x1e00, repeats 3\n", w.buffered());
}

test "a loop count of more than 1 comes after the name" {
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try note(&w, .sd_hash, .{ .n = 2, .total = 3 }, .skip, "no hash");
    try note(&w, .sd_dma, .{ .n = 7, .total = 0 }, .skip, "no harbor sd");
    try testing.expectEqualStrings(
        "[hwtest] sd_hash loop 2/3 skipped (no hash)\n" ++
            "[hwtest] sd_dma loop 7 skipped (no harbor sd)\n",
        w.buffered(),
    );
}
