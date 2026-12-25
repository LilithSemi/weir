//! ECAM configuration access for bus 0.

const scan = @import("soc").pci_scan;

var base: usize = 0;

fn address(at: scan.Address, offset: u12) usize {
    return base | @as(usize, at.dev) << 15 | @as(usize, at.func) << 12 | offset;
}

fn read(_: *anyopaque, at: scan.Address, offset: u12) u32 {
    const p: *const volatile u32 = @ptrFromInt(address(at, offset));
    return p.*;
}

fn write(_: *anyopaque, at: scan.Address, offset: u12, value: u32) void {
    const p: *volatile u32 = @ptrFromInt(address(at, offset));
    p.* = value;
}

/// The config accessor for the ECAM window at `ecam_base`.
pub fn config(ecam_base: usize) scan.Config {
    base = ecam_base;
    return .{ .ctx = @ptrCast(&base), .readFn = read, .writeFn = write };
}
