//! Guarded register access for the BAR regions of one PCI function. A read
//! that faults gives all ones, and a fault of a read or a write marks the
//! function dead. After that, the regions do no access.

const std = @import("std");
const conduit = @import("conduit");
const guard = @import("guard.zig");

const virtio_transport = conduit.driver.virtio_transport;

/// A virtio-pci function has four regions: common, notify, ISR and device.
pub const max_regions = 4;

/// The guard state of one function. It must stay at a stable address, because
/// each region keeps a pointer to it.
pub const Function = struct {
    dead: bool = false,
    regions: [max_regions]Region = undefined,
    count: usize = 0,

    /// A conduit Mmio for the region at `cpu_addr`.
    pub fn region(self: *Function, cpu_addr: u64) conduit.Mmio {
        std.debug.assert(self.count < max_regions);
        const r = &self.regions[self.count];
        self.count += 1;
        r.* = .{ .base = @intCast(cpu_addr), .owner = self };
        return .{ .ctx = r, .base = cpu_addr, .read_fn = read, .write_fn = write };
    }

    /// The factory that gives conduit's virtio-pci transport guarded regions.
    pub fn factory(self: *Function) virtio_transport.MmioFactory {
        return .{ .ctx = self, .make = makeRegion };
    }
};

fn makeRegion(ctx: ?*anyopaque, cpu_addr: u64) conduit.Mmio {
    const self: *Function = @ptrCast(@alignCast(ctx.?));
    return self.region(cpu_addr);
}

const Region = struct { base: usize, owner: *Function };

fn read(ctx: ?*anyopaque, off: usize, width: conduit.Mmio.Width) u64 {
    const r: *Region = @ptrCast(@alignCast(ctx.?));
    return switch (width) {
        .byte => load(u8, r, off),
        .half => load(u16, r, off),
        .word => load(u32, r, off),
        .dword => load(u64, r, off),
    };
}

fn load(comptime T: type, r: *Region, off: usize) u64 {
    if (!r.owner.dead) {
        if (guard.read(T, r.base + off)) |value| return value;
        r.owner.dead = true;
    }
    return std.math.maxInt(T);
}

fn write(ctx: ?*anyopaque, off: usize, width: conduit.Mmio.Width, value: u64) void {
    const r: *Region = @ptrCast(@alignCast(ctx.?));
    switch (width) {
        .byte => store(u8, r, off, @truncate(value)),
        .half => store(u16, r, off, @truncate(value)),
        .word => store(u32, r, off, @truncate(value)),
        .dword => store(u64, r, off, value),
    }
}

fn store(comptime T: type, r: *Region, off: usize, value: T) void {
    if (r.owner.dead) return;
    if (!guard.write(T, r.base + off, value)) r.owner.dead = true;
}
