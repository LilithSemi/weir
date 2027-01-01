//! The SD tests: identify, the DMA race, the scratch writes and the hash.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("hwtest_abi");
const config = @import("config.zig");
const dma = @import("dma.zig");
const memory = @import("memory.zig");
const memtest = @import("memtest.zig");
const report = @import("report.zig");

const efi = std.os.uefi;
const record = abi.record;
const Result = record.Result;
const Slot = record.Slot;

pub const Ctx = struct {
    out: *std.Io.Writer,
    bs: *efi.tables.BootServices,
    proto: *const abi.Protocol,
    cfg: *const config.Config,
    map: *const memory.Map,
    timebase: u64,
    info: abi.DeviceInfo = .{},
    have_dev: bool = false,
};

pub fn identify(c: *Ctx) void {
    const dev = c.cfg.sd_device;
    c.have_dev = c.proto.device_info(dev, &c.info) == .success;
    if (!c.have_dev) {
        c.out.print("[hwtest] sd device {d} not found\n", .{dev}) catch {};
        return;
    }
    report.identify(c.out, dev, &c.info) catch {};
}

/// The largest read or write of the tests, in blocks.
const chunk = 64;
/// Space in front of a buffer for the guard and the bytes that read_near reads.
const lead = 512;
const chunk_pages = (lead + chunk * dma.block_len + lead + 4095) / 4096;
const write_sizes = [_]u64{ 1, 8, 64 };
const modes = [_]abi.Mode{ .none, .read_same, .read_near };

/// Pages for one chunk with room on each side.
const Buf = struct {
    pages: []align(4096) efi.Page,

    fn base(b: Buf) [*]u8 {
        return @ptrCast(b.pages.ptr);
    }
    fn data(b: Buf, off: usize, len: usize) []u8 {
        return b.base()[lead + off ..][0..len];
    }
};

fn allocBuf(c: *Ctx) ?Buf {
    const p = memory.lowPages(c.bs, chunk_pages) catch return null;
    return .{ .pages = p };
}

fn freeBuf(c: *Ctx, b: Buf) void {
    c.bs.freePages(b.pages) catch {};
}

fn skip(c: *Ctx, id: record.TestId, at: report.Loop, why: []const u8) Result {
    report.note(c.out, id, at, .skip, why) catch {};
    return .skip;
}

fn fail(c: *Ctx, id: record.TestId, at: report.Loop, why: []const u8) Result {
    report.note(c.out, id, at, .fail, why) catch {};
    return .fail;
}

fn now() u64 {
    if (builtin.cpu.arch != .riscv64) return 0;
    return asm volatile ("rdtime %[t]"
        : [t] "=r" (-> u64),
    );
}

fn kibPerS(kib: u64, ticks: u64, timebase: u64) u64 {
    if (ticks == 0 or timebase == 0) return 0;
    return kib * timebase / ticks;
}

/// Reads the same blocks in the three modes into buffers at many addresses,
/// sizes and offsets, and checks them against a reference read.
pub fn dmaRace(c: *Ctx, slot: *Slot, at: report.Loop) Result {
    if (!c.have_dev or c.info.harbor_sd == 0) return skip(c, .sd_dma, at, "no harbor sd");
    const dev = c.cfg.sd_device;
    const ref_buf = allocBuf(c) orelse return fail(c, .sd_dma, at, "no memory");
    defer freeBuf(c, ref_buf);
    const again_buf = allocBuf(c) orelse return fail(c, .sd_dma, at, "no memory");
    defer freeBuf(c, again_buf);
    const ref = ref_buf.data(0, chunk * dma.block_len);
    const again = again_buf.data(0, chunk * dma.block_len);
    const lbas: u64 = if (c.cfg.short) 4 else 32;
    const regions: usize = if (c.cfg.short) 2 else 8;
    var s: report.DmaStats = .{};
    for (0..regions) |k| {
        const pages = memory.spreadPages(c.bs, c.map, k, regions, chunk_pages) catch return fail(c, .sd_dma, at, "no memory");
        defer c.bs.freePages(pages) catch {};
        const region: Buf = .{ .pages = pages };
        for (0..lbas) |j| {
            const lba = dma.spread(j, lbas, c.info.num_blocks, chunk);
            switch (c.proto.sd_dma(dev, lba, chunk, ref.ptr, .none)) {
                .success => {},
                .unsupported => return skip(c, .sd_dma, at, "no raw reads in this firmware"),
                else => {
                    s.fault(lba, .none, 0);
                    continue;
                },
            }
            if (c.proto.sd_dma(dev, lba, chunk, again.ptr, .none) != .success or !std.mem.eql(u8, ref, again)) {
                s.unstable += 1;
                s.fault(lba, .none, 0);
                continue;
            }
            for (dma.sizes) |blocks| {
                for (dma.offsets) |off| {
                    for (modes) |mode| readOne(c, region, lba, blocks, off, mode, ref, &s);
                }
            }
        }
    }
    const result: Result = if (s.errors == 0) .pass else .fail;
    if (s.first) |f| if (slot.errors == 0) {
        slot.first = f.lba;
        slot.lane0 = std.math.lossyCast(u32, f.off);
        slot.lane1 = @backingInt(f.mode);
    };
    slot.errors +|= s.errors;
    slot.data +|= s.repeats;
    report.dmaLine(c.out, at, result, &s) catch {};
    return result;
}

fn readOne(c: *Ctx, region: Buf, lba: u64, blocks: u32, off: usize, mode: abi.Mode, ref: []const u8, s: *report.DmaStats) void {
    const len = @as(usize, blocks) * dma.block_len;
    const start = lead + off;
    const before = region.base()[start - dma.guard_len .. start];
    const after = region.base()[start + len ..][0..dma.guard_len];
    const buf = region.data(off, len);
    dma.fillGuard(before);
    dma.fillGuard(after);
    @memset(buf, 0xee);
    s.reads += 1;
    if (c.proto.sd_dma(c.cfg.sd_device, lba, blocks, buf.ptr, mode) != .success) return s.fault(lba, mode, 0);
    const r = dma.check(ref, buf, before, after);
    if (r.ok()) return;
    if (r.repeat) s.repeats += 1;
    s.fault(lba, mode, r.bad orelse len);
}

/// Seeded data for the blocks from `lba`, one xorshift stream per block.
fn pattern(data: []u8, seed: u64, lba: u64) void {
    const words = std.mem.bytesAsSlice(u64, data);
    for (0..data.len / dma.block_len) |i| {
        var x = (seed ^ (lba + i) *% 0x9e37_79b9_7f4a_7c15) | 1;
        for (words[i * 64 ..][0..64]) |*w| w.* = memtest.xorshift(&x);
    }
}

/// Reads the range back and counts the chunks whose CRC32 is not the CRC32
/// of the seeded data.
fn readBack(c: *Ctx, raw: bool, b: Buf, want: Buf, first_lba: u64, end: u64, s: *report.ScratchStats) bool {
    var lba = first_lba;
    while (lba < end) {
        const n: u32 = @intCast(@min(chunk, end - lba));
        const len = @as(usize, n) * dma.block_len;
        const got = b.data(0, len);
        const status = if (raw)
            c.proto.sd_dma(c.cfg.sd_device, lba, n, got.ptr, .none)
        else
            c.proto.read(c.cfg.sd_device, lba, n, got.ptr);
        if (status == .unsupported) return false;
        const expect = want.data(0, len);
        pattern(expect, c.cfg.seed, lba);
        if (status != .success or std.hash.Crc32.hash(got) != std.hash.Crc32.hash(expect)) {
            if (s.errors == 0) s.first = lba;
            s.errors += 1;
        }
        lba += n;
    }
    return true;
}

/// Seeded writes into the scratch range in 1, 8 and 64 block writes, then a
/// read back through the driver path and through the raw read.
pub fn scratch(c: *Ctx, slot: *Slot, at: report.Loop) Result {
    if (!c.have_dev) return fail(c, .sd_scratch, at, "no device");
    if (c.info.block_size != dma.block_len) return fail(c, .sd_scratch, at, "block size is not 512");
    const dev = c.cfg.sd_device;
    const range = config.scratchRange(c.info.num_blocks, c.info.block_size, c.cfg.scratch_from_end, c.cfg.scratch_len) orelse
        return fail(c, .sd_scratch, at, "range is outside the card");
    switch (c.proto.claim_scratch(dev, range.lba, range.count)) {
        .success => {},
        .access_denied => return fail(c, .sd_scratch, at, "range overlaps a partition"),
        .not_found => return fail(c, .sd_scratch, at, "no gpt"),
        else => return fail(c, .sd_scratch, at, "claim failed"),
    }
    const b = allocBuf(c) orelse return fail(c, .sd_scratch, at, "no memory");
    defer freeBuf(c, b);
    const want = allocBuf(c) orelse return fail(c, .sd_scratch, at, "no memory");
    defer freeBuf(c, want);
    const end = range.lba + range.count;
    var s: report.ScratchStats = .{ .kib = range.count * dma.block_len / 1024 };

    const t0 = now();
    var lba = range.lba;
    var k: usize = 0;
    while (lba < end) : (k += 1) {
        const n: u32 = @intCast(@min(write_sizes[k % write_sizes.len], end - lba));
        const data = b.data(0, @as(usize, n) * dma.block_len);
        pattern(data, c.cfg.seed, lba);
        if (c.proto.write(dev, lba, n, data.ptr) != .success) {
            if (s.errors == 0) s.first = lba;
            s.errors += 1;
        }
        lba += n;
    }
    const t1 = now();
    _ = readBack(c, false, b, want, range.lba, end, &s);
    const t2 = now();
    if (c.info.harbor_sd != 0) _ = readBack(c, true, b, want, range.lba, end, &s);

    s.write_kib_s = kibPerS(s.kib, t1 - t0, c.timebase);
    s.read_kib_s = kibPerS(s.kib, t2 - t1, c.timebase);
    const min = c.cfg.sd_read_min_kib_s;
    s.slow = min != 0 and c.timebase != 0 and s.read_kib_s < min;
    const result: Result = if (s.errors == 0 and !s.slow) .pass else .fail;
    if (slot.errors == 0 and s.errors > 0) slot.first = s.first;
    slot.errors +|= s.errors;
    slot.data = std.math.lossyCast(u32, s.read_kib_s);
    report.scratchLine(c.out, at, result, &s, min) catch {};
    return result;
}

/// SHA-256 of the LBA range against the hash of the file.
pub fn hash(c: *Ctx, slot: *Slot, at: report.Loop) Result {
    const h = c.cfg.hash orelse return skip(c, .sd_hash, at, "no hash");
    if (!c.have_dev) return fail(c, .sd_hash, at, "no device");
    if (c.info.block_size != dma.block_len) return fail(c, .sd_hash, at, "block size is not 512");
    const end = std.math.add(u64, h.lba, h.count) catch return fail(c, .sd_hash, at, "range is outside the card");
    if (end > c.info.num_blocks) return fail(c, .sd_hash, at, "range is outside the card");
    const b = allocBuf(c) orelse return fail(c, .sd_hash, at, "no memory");
    defer freeBuf(c, b);
    var sha: std.crypto.hash.sha2.Sha256 = .init(.{});
    var lba = h.lba;
    while (lba < end) {
        const n: u32 = @intCast(@min(chunk, end - lba));
        const data = b.data(0, @as(usize, n) * dma.block_len);
        if (c.proto.read(c.cfg.sd_device, lba, n, data.ptr) != .success) {
            slot.errors +|= 1;
            slot.first = lba;
            return fail(c, .sd_hash, at, "read failed");
        }
        sha.update(data);
        lba += n;
    }
    var sum: [32]u8 = undefined;
    sha.final(&sum);
    const result: Result = if (std.mem.eql(u8, &sum, &h.sha256)) .pass else .fail;
    if (result == .fail) {
        slot.errors +|= 1;
        slot.first = h.lba;
    }
    report.hashLine(c.out, at, result, h.lba, h.count) catch {};
    return result;
}

const testing = std.testing;

const fake_blocks = 4096;
var fake_card: [fake_blocks * dma.block_len]u8 = undefined;
var fake_raw: enum { good, unsupported, corrupt_near, next_block } = .good;
var fake_drop_writes = false;
var fake_claim: efi.Status = .success;
/// The allocations that can give pages at or above 4 GiB.
var fake_high_allocs: u32 = 0;

fn fakeAlloc(kind: efi.tables.AllocateType, _: efi.tables.MemoryType, pages: usize, out: *[*]align(4096) efi.Page) callconv(efi.cc) efi.Status {
    if (kind != .max_address or @intFromPtr(out.*) >= 1 << 32) fake_high_allocs += 1;
    const p = testing.allocator.alignedAlloc(efi.Page, .fromByteUnits(4096), pages) catch return .out_of_resources;
    out.* = p.ptr;
    return .success;
}

fn fakeFree(ptr: [*]align(4096) efi.Page, pages: usize) callconv(efi.cc) efi.Status {
    testing.allocator.free(ptr[0..pages]);
    return .success;
}

fn fakeRead(_: u32, lba: u64, count: u32, buf: [*]u8) callconv(.c) efi.Status {
    const n = @as(usize, count) * dma.block_len;
    @memcpy(buf[0..n], fake_card[lba * dma.block_len ..][0..n]);
    return .success;
}

fn fakeWrite(_: u32, lba: u64, count: u32, buf: [*]const u8) callconv(.c) efi.Status {
    if (fake_drop_writes) return .success;
    const n = @as(usize, count) * dma.block_len;
    @memcpy(fake_card[lba * dma.block_len ..][0..n], buf[0..n]);
    return .success;
}

fn fakeClaim(_: u32, _: u64, _: u64) callconv(.c) efi.Status {
    return fake_claim;
}

fn fakeRaw(dev: u32, lba: u64, count: u32, buf: [*]u8, mode: abi.Mode) callconv(.c) efi.Status {
    if (fake_raw == .unsupported) return .unsupported;
    _ = fakeRead(dev, lba, count, buf);
    if (fake_raw == .corrupt_near and mode == .read_near) buf[5] ^= 0x10;
    if (fake_raw == .next_block and mode == .read_same and count == 1) _ = fakeRead(dev, lba + 1, 1, buf);
    return .success;
}

fn fillCard() void {
    for (0..fake_blocks) |lba| pattern(fake_card[lba * dma.block_len ..][0..dma.block_len], 7, lba);
}

const Rig = struct {
    bs: efi.tables.BootServices = undefined,
    proto: abi.Protocol = undefined,
    cfg: config.Config = config.defaults(.production),
    map: memory.Map = .{},
    buf: [1024]u8 = undefined,
    w: std.Io.Writer = undefined,
    ctx: Ctx = undefined,

    fn init(r: *Rig) void {
        fillCard();
        fake_raw = .good;
        fake_drop_writes = false;
        fake_claim = .success;
        fake_high_allocs = 0;
        r.bs._allocatePages = fakeAlloc;
        r.bs._freePages = fakeFree;
        r.proto.read = fakeRead;
        r.proto.write = fakeWrite;
        r.proto.claim_scratch = fakeClaim;
        r.proto.sd_dma = fakeRaw;
        r.cfg.scratch_from_end = 1 << 20;
        r.cfg.scratch_len = 512 << 10;
        r.w = .fixed(&r.buf);
        r.ctx = .{ .out = &r.w, .bs = &r.bs, .proto = &r.proto, .cfg = &r.cfg, .map = &r.map, .timebase = 0 };
        r.ctx.info = .{ .num_blocks = fake_blocks, .block_size = dma.block_len, .harbor_sd = 1 };
        r.ctx.have_dev = true;
    }

    fn said(r: *Rig) []const u8 {
        return r.w.buffered();
    }
};

test "the dma race skips when the firmware has no raw reads" {
    var r: Rig = .{};
    r.init();
    fake_raw = .unsupported;
    var slot: Slot = .{};
    try testing.expectEqual(Result.skip, dmaRace(&r.ctx, &slot, .{}));
    try testing.expectEqualStrings("[hwtest] sd_dma skipped (no raw reads in this firmware)\n", r.said());
    try testing.expectEqual(@as(u32, 0), slot.errors);
}

test "the dma race skips without a harbor sd" {
    var r: Rig = .{};
    r.init();
    r.ctx.info.harbor_sd = 0;
    var slot: Slot = .{};
    try testing.expectEqual(Result.skip, dmaRace(&r.ctx, &slot, .{}));
    try testing.expectEqualStrings("[hwtest] sd_dma skipped (no harbor sd)\n", r.said());
}

test "the dma race passes on a good reader" {
    var r: Rig = .{};
    r.init();
    var slot: Slot = .{};
    try testing.expectEqual(Result.pass, dmaRace(&r.ctx, &slot, .{}));
    try testing.expectEqualStrings("[hwtest] sd_dma pass 360 reads\n", r.said());
}

test "the dma race fails on a reader that changes a byte in one mode" {
    var r: Rig = .{};
    r.init();
    fake_raw = .corrupt_near;
    var slot: Slot = .{};
    try testing.expectEqual(Result.fail, dmaRace(&r.ctx, &slot, .{}));
    try testing.expect(slot.errors > 0);
    try testing.expectEqual(@as(u32, @backingInt(abi.Mode.read_near)), slot.lane1);
    try testing.expectEqual(@as(u32, 5), slot.lane0);
}

test "a read of the next block is a repeat of the reference" {
    var r: Rig = .{};
    r.init();
    fake_raw = .next_block;
    var slot: Slot = .{};
    try testing.expectEqual(Result.fail, dmaRace(&r.ctx, &slot, .{}));
    try testing.expectEqual(@as(u32, @backingInt(abi.Mode.read_same)), slot.lane1);
    try testing.expect(slot.data > 0);
}

test "the sd buffers are below 4 GiB" {
    var r: Rig = .{};
    r.init();
    var slot: Slot = .{};
    try testing.expectEqual(Result.pass, dmaRace(&r.ctx, &slot, .{}));
    try testing.expectEqual(Result.pass, scratch(&r.ctx, &slot, .{}));
    try testing.expectEqual(@as(u32, 0), fake_high_allocs);
}

test "the scratch test passes when the writes reach the card" {
    var r: Rig = .{};
    r.init();
    var slot: Slot = .{};
    try testing.expectEqual(Result.pass, scratch(&r.ctx, &slot, .{}));
    try testing.expectEqual(@as(u32, 0), slot.errors);
    try testing.expectEqualStrings("[hwtest] sd_scratch pass 512 KiB, write 0 KiB/s, read 0 KiB/s\n", r.said());
}

test "the scratch test fails when the writes are lost" {
    var r: Rig = .{};
    r.init();
    fake_drop_writes = true;
    var slot: Slot = .{};
    try testing.expectEqual(Result.fail, scratch(&r.ctx, &slot, .{}));
    try testing.expectEqual(@as(u32, 32), slot.errors);
    try testing.expectEqual(@as(u64, 2048), slot.first);
}

test "the scratch test stops when the range overlaps a partition" {
    var r: Rig = .{};
    r.init();
    fake_claim = .access_denied;
    var slot: Slot = .{};
    try testing.expectEqual(Result.fail, scratch(&r.ctx, &slot, .{}));
    try testing.expectEqualStrings("[hwtest] sd_scratch fail (range overlaps a partition)\n", r.said());
}

test "the hash test compares the sha256 of the range" {
    var r: Rig = .{};
    r.init();
    var slot: Slot = .{};
    try testing.expectEqual(Result.skip, hash(&r.ctx, &slot, .{}));

    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(fake_card[10 * dma.block_len ..][0 .. 100 * dma.block_len], &want, .{});
    r.cfg.hash = .{ .lba = 10, .count = 100, .sha256 = want };
    try testing.expectEqual(Result.pass, hash(&r.ctx, &slot, .{}));

    r.cfg.hash.?.sha256[0] ^= 1;
    try testing.expectEqual(Result.fail, hash(&r.ctx, &slot, .{}));
    try testing.expectEqual(@as(u32, 1), slot.errors);
    try testing.expectEqual(@as(u64, 10), slot.first);

    r.cfg.hash = .{ .lba = fake_blocks - 1, .count = 2, .sha256 = want };
    try testing.expectEqual(Result.fail, hash(&r.ctx, &slot, .{}));
}
