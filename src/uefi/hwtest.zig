//! The Weir hwtest protocol. It gives the hwtest app the storage, raw SD
//! reads for the DMA test and a place for the result record.

const std = @import("std");
const efi = std.os.uefi;
const abi = @import("../hwtest/abi.zig");
const hwtest = @import("../hwtest/hwtest.zig");
const storage = @import("../block/storage.zig");
const gpt = @import("../block/gpt.zig");
const sdhci = @import("../drivers/sdhci.zig");
const soc = @import("soc");
const handledb = @import("handledb.zig");
const core = @import("uefi.zig");

const Status = efi.Status;

var proto: abi.Protocol = .{
    .revision = abi.Protocol.revision_1,
    .device_count = deviceCount,
    .device_info = deviceInfo,
    .read = read,
    .claim_scratch = claimScratch,
    .write = write,
    .sd_dma = sdDma,
    .publish = publish,
};

var claim: ?hwtest.Claim = null;

pub fn install() void {
    claim = null;
    // It fails only when the handle table is full, which cannot happen here.
    _ = handledb.install(null, &abi.Protocol.guid, @ptrCast(&proto)); // zippy:ignore discarded_error
}

fn device(dev: u32) ?*const storage.Device {
    const list = storage.devices();
    return if (dev < list.len) &list[dev] else null;
}

fn inRange(d: *const storage.Device, lba: u64, count: u64) bool {
    return count > 0 and lba <= d.dev.num_blocks and count <= d.dev.num_blocks - lba;
}

fn deviceCount() callconv(.c) u32 {
    return @intCast(storage.devices().len);
}

fn deviceInfo(dev: u32, out: *abi.DeviceInfo) callconv(.c) Status {
    const d = device(dev) orelse return .invalid_parameter;
    out.* = .{ .num_blocks = d.dev.num_blocks, .block_size = d.dev.block_size, .kind = @backingInt(d.kind) };
    if (soc.sdhci_controllers.len > 0 and d.kind == .sdhci) if (sdhci.hostIndex(d.base)) |idx| {
        out.harbor_sd = 1;
        out.has_cid = 1;
        out.cid = sdhci.cidInfo(idx).raw;
        out.has_csd = 1;
        out.csd = sdhci.Cid.fromR2(sdhci.csd(idx)).raw;
    };
    return .success;
}

fn read(dev: u32, lba: u64, count: u32, buf: [*]u8) callconv(.c) Status {
    const d = device(dev) orelse return .invalid_parameter;
    if (!inRange(d, lba, count)) return .invalid_parameter;
    const len = @as(usize, count) * d.dev.block_size;
    return if (d.dev.readBlocks(lba, count, buf[0..len])) .success else .device_error;
}

fn claimScratch(dev: u32, lba: u64, count: u64) callconv(.c) Status {
    claim = null;
    const d = device(dev) orelse return .invalid_parameter;
    if (!inRange(d, lba, count)) return .invalid_parameter;
    return switch (gpt.freeRange(&d.dev, lba, count)) {
        .free => blk: {
            claim = .{ .dev = dev, .first = lba, .end = lba + count };
            break :blk .success;
        },
        .overlap => .access_denied,
        .no_gpt => .not_found,
    };
}

fn write(dev: u32, lba: u64, count: u32, buf: [*]const u8) callconv(.c) Status {
    if (!hwtest.writeAllowed(claim, dev, lba, count)) return .access_denied;
    const d = device(dev) orelse return .invalid_parameter;
    if (!d.dev.writable()) return .write_protected;
    const len = @as(usize, count) * d.dev.block_size;
    return if (d.dev.writeBlocks(lba, count, buf[0..len])) .success else .device_error;
}

/// A DMA write can reach M-mode memory, because PMP does not stop DMA. So the
/// buffer and `abi.near` bytes on each side must be AllocatePages memory of the caller.
fn sdDma(dev: u32, lba: u64, count: u32, buf: [*]u8, mode: abi.Mode) callconv(.c) Status {
    switch (mode) {
        .none, .read_same, .read_near => {},
        _ => return .invalid_parameter,
    }
    const d = device(dev) orelse return .invalid_parameter;
    const idx = (if (d.kind == .sdhci) sdhci.hostIndex(d.base) else null) orelse return .unsupported;
    if (!inRange(d, lba, count)) return .invalid_parameter;
    const len = @as(usize, count) * d.dev.block_size;
    if (@intFromPtr(buf) % 4 != 0 or @intFromPtr(buf) +% len > 1 << 32) return .invalid_parameter;
    if (!core.callerPages(@intFromPtr(buf) -% abi.near, len + 2 * abi.near)) return .access_denied;
    return raw(idx, lba, count, buf, mode);
}

/// The most blocks of one ADMA transfer in conduit.
const chunk_blocks = 16;

/// What the CPU does on the lines of one chunk while its transfer is in flight.
const Spin = struct {
    /// The chunk, from `first` to `end`.
    first: usize,
    end: usize,
    /// The bytes that the caller owns, from `lo` to `hi`.
    lo: usize,
    hi: usize,
    mode: abi.Mode,
    at: usize = 0,

    const lines_per_step = 8;

    fn touch(s: *const Spin, addr: usize) void {
        const p: *const volatile u8 = @ptrFromInt(std.math.clamp(addr, s.lo, s.hi - 1));
        _ = p.*;
    }

    fn step(ctx: ?*anyopaque) void {
        const s: *Spin = @ptrCast(@alignCast(ctx));
        switch (s.mode) {
            .none, _ => {},
            .read_same => {
                for (0..lines_per_step) |_| {
                    s.touch(s.first + s.at);
                    s.at = (s.at + abi.line) % (s.end - s.first);
                }
            },
            .read_near => {
                var addr = std.mem.alignBackward(usize, s.first, abi.line) - abi.near;
                while (addr < s.first) : (addr += abi.line) s.touch(addr);
                addr = std.mem.alignBackward(usize, s.end, abi.line);
                const stop = std.mem.alignForward(usize, s.end, abi.line) + abi.near;
                while (addr < stop) : (addr += abi.line) s.touch(addr);
            },
        }
    }
};

fn raw(idx: usize, lba: u64, count: u32, buf: [*]u8, mode: abi.Mode) Status {
    const start = @intFromPtr(buf);
    const len = @as(usize, count) * 512;
    var done: u32 = 0;
    while (done < count) {
        const n = @min(count - done, chunk_blocks);
        const first = start + @as(usize, done) * 512;
        var spin: Spin = .{
            .first = first,
            .end = first + @as(usize, n) * 512,
            .lo = start - abi.near,
            .hi = start + len + abi.near,
            .mode = mode,
        };
        const busy: sdhci.Busy = .{ .ctx = &spin, .step = Spin.step };
        if (!sdhci.readRaw(idx, lba + done, n, buf + @as(usize, done) * 512, busy)) return .device_error;
        done += n;
    }
    return .success;
}

fn publish(r: *const abi.record.Record, wait: u8) callconv(.c) Status {
    if (wait > 1) return .invalid_parameter;
    return if (hwtest.publish(r, wait == 1)) .success else .invalid_parameter;
}
