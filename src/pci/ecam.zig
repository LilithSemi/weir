//! ECAM configuration access for bus 0.

const scan = @import("soc").pci_scan;
const guard = @import("guard.zig");

var base: usize = 0;

fn address(ecam_base: usize, at: scan.Address, offset: u12) usize {
    return ecam_base | @as(usize, at.dev) << 15 | @as(usize, at.func) << 12 | offset;
}

fn read(_: *anyopaque, at: scan.Address, offset: u12) u32 {
    const p: *const volatile u32 = @ptrFromInt(address(base, at, offset));
    return p.*;
}

fn write(_: *anyopaque, at: scan.Address, offset: u12, value: u32) void {
    const p: *volatile u32 = @ptrFromInt(address(base, at, offset));
    p.* = value;
}

/// The config accessor for the ECAM window at `ecam_base`.
pub fn config(ecam_base: usize) scan.Config {
    base = ecam_base;
    return .{ .ctx = @ptrCast(&base), .readFn = read, .writeFn = write };
}

/// A config read that gives all ones when the access faults.
pub fn guardedRead(ecam_base: usize, at: scan.Address, offset: u12) u32 {
    return guard.read(u32, address(ecam_base, at, offset)) orelse 0xffff_ffff;
}

/// A config write. Gives false when the access faults.
pub fn guardedWrite(ecam_base: usize, at: scan.Address, offset: u12, value: u32) bool {
    return guard.write(u32, address(ecam_base, at, offset), value);
}
