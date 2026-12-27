//! Applies a UEFI capsule in M-mode: check it, write the image to the firmware
//! region, read it back and keep the result in `WeirCapsuleResult`.

const std = @import("std");
const builtin = @import("builtin");
const soc = @import("soc");
const capsule_options = @import("capsule_options");
const console = @import("../console/console.zig");
const cfi = @import("../flash/cfi.zig");
const spi_nor = @import("../flash/spi_nor.zig");
const var_store = @import("../var/store.zig");
const uswid = @import("../uswid.zig");
const format = @import("format.zig");
const write = @import("write.zig");

pub const Region = struct { base: usize, size: usize };

/// The values are part of the SBI capsule call.
pub const Efi = enum(u32) {
    success = 0,
    unsupported = 1,
    invalid_parameter = 2,
    access_denied = 3,
    device_error = 4,
    out_of_resources = 5,
};

pub const Outcome = struct { status: format.Status, efi: Efi, version: u32 };

const Backend = enum { spi, cfi, none };

const backend: Backend = if (soc.flash_ctrl_base != null and soc.firmware_partition_index != null)
    .spi
else if (capsule_options.test_region and soc.cfi_vars_base != null)
    .cfi
else
    .none;

/// The CFI test region is past the variable store, in the second CFI bank.
const cfi_test_region: Region = .{ .base = 16 << 20, .size = 4 << 20 };

/// The `river-firmware` partition on SPI, the CFI test region, or null.
pub const region: ?Region = switch (backend) {
    .spi => .{
        .base = @intCast(soc.flash_partitions[soc.firmware_partition_index.?].offset),
        .size = @intCast(soc.flash_partitions[soc.firmware_partition_index.?].size),
    },
    .cfi => cfi_test_region,
    .none => null,
};

const target: format.Target = .{
    .fw_class = format.guidFromText(&uswid.tag_id),
    .tag_id = uswid.tag_id,
    .max_image = if (region) |r| r.size else 0,
};

const SpiFlash = struct {
    pub const erase_size = spi_nor.sector_size;
    const index = soc.firmware_partition_index.?;
    const xip = soc.flash_xip orelse @compileError("the SPI flash needs an xip region in reg-names");

    comptime {
        const r = region.?;
        if (index >= 32) @compileError("the lock mask holds at most 32 flash partitions");
        if (r.base % erase_size != 0) @compileError("the river-firmware partition must start on a sector");
        if (r.size % erase_size != 0) @compileError("the river-firmware partition must be whole sectors");
        if (r.base + r.size > xip.size) @compileError("the river-firmware partition is past the xip region");
        if (r.base + r.size > 1 << 24) @compileError("the river-firmware partition must be in the first 16 MiB of the flash");
    }

    driver: spi_nor.Driver(spi_nor.Mmio),

    pub fn locked(self: *SpiFlash) bool {
        return (self.driver.lockMask() >> index) & 1 != 0;
    }

    pub fn erase(self: *SpiFlash, off: usize) bool {
        return self.driver.eraseSector(@intCast(off));
    }

    /// The data cache can hold old lines of the xip window. On River only
    /// `fence.i` empties it, so the read back gets the bytes from the flash.
    pub fn program(self: *SpiFlash, off: usize, bytes: []const u8) bool {
        const ok = self.driver.program(@intCast(off), bytes);
        switch (builtin.cpu.arch) {
            .riscv64 => asm volatile ("fence.i" ::: .{ .memory = true }),
            else => @compileError("the SPI flash needs riscv64"),
        }
        return ok;
    }

    pub fn read(self: *SpiFlash, off: usize, buf: []u8) void {
        _ = self;
        const src: [*]const u8 = @ptrFromInt(xip.base + off);
        @memcpy(buf, src[0..buf.len]);
    }
};

const CfiFlash = struct {
    pub const erase_size = 256 * 1024;

    comptime {
        const r = region.?;
        if (r.base < 2 * erase_size) @compileError("the CFI test region overlaps the variable store");
        if (r.base + r.size > cfi.SIZE) @compileError("the CFI test region is past the flash");
        if (r.base % erase_size != 0 or r.size % erase_size != 0) @compileError("the CFI test region must be whole blocks");
    }

    bank: cfi.Bank,

    pub fn locked(self: *CfiFlash) bool {
        _ = self;
        return false;
    }

    pub fn erase(self: *CfiFlash, off: usize) bool {
        return self.bank.eraseBlock(off);
    }

    /// The bank programs whole words, so the last word gets 0xff bytes after the image.
    pub fn program(self: *CfiFlash, off: usize, bytes: []const u8) bool {
        const whole = bytes.len & ~@as(usize, 3);
        if (!self.bank.program(off, bytes[0..whole])) return false;
        if (whole == bytes.len) return true;
        var last: [4]u8 = @splat(0xff);
        @memcpy(last[0 .. bytes.len - whole], bytes[whole..]);
        return self.bank.program(off + whole, &last);
    }

    pub fn read(self: *CfiFlash, off: usize, buf: []u8) void {
        self.bank.read(off, buf);
    }
};

var spi_bus: spi_nor.Mmio = .{ .base = soc.flash_ctrl_base orelse 0 };

fn writeRegion(image: []const u8) format.Status {
    switch (backend) {
        .spi => {
            var f: SpiFlash = .{ .driver = .{ .bus = &spi_bus } };
            return write.writeImage(SpiFlash, &f, region.?.base, image);
        },
        .cfi => {
            const bank = cfi.Bank.init(soc.cfi_vars_base.?) orelse return .unsuccessful;
            if (bank.block_size != CfiFlash.erase_size) return .unsuccessful;
            var f: CfiFlash = .{ .bank = bank };
            return write.writeImage(CfiFlash, &f, region.?.base, image);
        },
        .none => unreachable,
    }
}

const result_name = std.unicode.utf8ToUtf16LeStringLiteral("WeirCapsuleResult");
const nv_bs: u32 = 0x3;

/// Checks the capsule, then erases, programs and reads back the image.
pub fn apply(capsule: []const u8) Outcome {
    if (region == null) return .{ .status = .unsuccessful, .efi = .unsupported, .version = 0 };
    const checked = format.check(capsule, target) catch |err| {
        if (err == error.NotFmp or err == error.WrongClass)
            return .{ .status = .invalid_format, .efi = .invalid_parameter, .version = 0 };
        return finish(.{ .status = format.statusOf(err), .efi = .invalid_parameter, .version = 0 });
    };
    const status = writeRegion(checked.image);
    const efi: Efi = switch (status) {
        .success => .success,
        .auth_error => .access_denied,
        else => .device_error,
    };
    return finish(.{ .status = status, .efi = efi, .version = checked.fw_version });
}

fn finish(outcome: Outcome) Outcome {
    var data: [8]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], outcome.version, .little);
    std.mem.writeInt(u32, data[4..8], @backingInt(outcome.status), .little);
    _ = var_store.set(result_name, &var_store.weir_guid, nv_bs, data.len, &data);
    console.out.print("[capsule] {s} version {x}\n", .{ @tagName(outcome.status), outcome.version }) catch {};
    return outcome;
}

pub const LastResult = struct { version: u32, status: format.Status };

/// The last stored result. No result gives version 0 and success.
pub fn lastResult() LastResult {
    var data: [8]u8 = undefined;
    var size: usize = data.len;
    var attributes: u32 = 0;
    const none: LastResult = .{ .version = 0, .status = .success };
    if (var_store.get(result_name, &var_store.weir_guid, &attributes, &size, &data) != .success) return none;
    if (size != data.len or attributes != nv_bs) return none;
    const status = std.enums.fromInt(format.Status, std.mem.readInt(u32, data[4..8], .little)) orelse return none;
    return .{ .version = std.mem.readInt(u32, data[0..4], .little), .status = status };
}
