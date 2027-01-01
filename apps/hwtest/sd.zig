//! The SD tests: identify, the DMA race, the scratch writes and the hash.

const std = @import("std");
const abi = @import("hwtest_abi");
const config = @import("config.zig");
const memory = @import("memory.zig");
const report = @import("report.zig");

const efi = std.os.uefi;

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

pub fn dmaRace(c: *Ctx, slot: *abi.record.Slot, at: report.Loop) abi.record.Result {
    _ = slot;
    report.note(c.out, .sd_dma, at, .skip, "not in this build") catch {};
    return .skip;
}

pub fn scratch(c: *Ctx, slot: *abi.record.Slot, at: report.Loop) abi.record.Result {
    _ = slot;
    report.note(c.out, .sd_scratch, at, .skip, "not in this build") catch {};
    return .skip;
}

pub fn hash(c: *Ctx, slot: *abi.record.Slot, at: report.Loop) abi.record.Result {
    _ = slot;
    report.note(c.out, .sd_hash, at, .skip, "not in this build") catch {};
    return .skip;
}
