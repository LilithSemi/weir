//! The interface between Weir and the hwtest app.

const std = @import("std");
const efi = std.os.uefi;
pub const record = @import("record.zig");

/// The cache line that the DMA test puts buffers against.
pub const line = 32;
/// The bytes that `read_near` reads on each side of the buffer. The caller
/// must own them with the buffer.
pub const near = 128;

/// What the CPU does on the buffer while a raw read is in flight.
pub const Mode = enum(u32) { none = 0, read_same = 1, read_near = 2, _ };

pub const DeviceInfo = extern struct {
    num_blocks: u64 = 0,
    block_size: u32 = 0,
    /// 0 virtio, 1 Harbor SD, 2 SD on SPI, 3 RAM, 4 virtio on PCI.
    kind: u8 = 0,
    harbor_sd: u8 = 0,
    has_cid: u8 = 0,
    has_csd: u8 = 0,
    cid: [16]u8 = @splat(0),
    csd: [16]u8 = @splat(0),
};

pub const Protocol = extern struct {
    revision: u32,
    device_count: *const fn () callconv(.c) u32,
    device_info: *const fn (dev: u32, out: *DeviceInfo) callconv(.c) efi.Status,
    read: *const fn (dev: u32, lba: u64, count: u32, buf: [*]u8) callconv(.c) efi.Status,
    /// Checks the range against the GPT. `write` works only in the last claimed range.
    claim_scratch: *const fn (dev: u32, lba: u64, count: u64) callconv(.c) efi.Status,
    write: *const fn (dev: u32, lba: u64, count: u32, buf: [*]const u8) callconv(.c) efi.Status,
    /// A raw ADMA read with no bounce and no flush. `unsupported` on a device
    /// that is not a Harbor SD controller.
    sd_dma: *const fn (dev: u32, lba: u64, count: u32, buf: [*]u8, mode: Mode) callconv(.c) efi.Status,
    /// `wait` is 0 or 1. With 1, Weir waits for the host after the app exits.
    publish: *const fn (r: *const record.Record, wait: u8) callconv(.c) efi.Status,

    pub const revision_1: u32 = 0x0001_0000;

    // 5f0b7c1e-9a4d-4c3b-8e61-2d7a9c4b1f30
    pub const guid align(8) = efi.Guid{
        .time_low = 0x5f0b7c1e,
        .time_mid = 0x9a4d,
        .time_high_and_version = 0x4c3b,
        .clock_seq_high_and_reserved = 0x8e,
        .clock_seq_low = 0x61,
        .node = .{ 0x2d, 0x7a, 0x9c, 0x4b, 0x1f, 0x30 },
    };
};

// The app and the firmware ship apart, so the layout must not change.
comptime {
    std.debug.assert(@sizeOf(DeviceInfo) == 48);
    std.debug.assert(@sizeOf(Protocol) == 64);
    std.debug.assert(@offsetOf(Protocol, "device_count") == 8);
    std.debug.assert(@offsetOf(Protocol, "device_info") == 16);
    std.debug.assert(@offsetOf(Protocol, "read") == 24);
    std.debug.assert(@offsetOf(Protocol, "claim_scratch") == 32);
    std.debug.assert(@offsetOf(Protocol, "write") == 40);
    std.debug.assert(@offsetOf(Protocol, "sd_dma") == 48);
    std.debug.assert(@offsetOf(Protocol, "publish") == 56);
}
