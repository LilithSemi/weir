//! virtio-blk boot storage over conduit's virtio_blk driver. Weir binds every
//! virtio disk: the virtio-mmio slots of the device tree first, then the
//! virtio-pci functions in bus order. The devices DMA into `disks`, so each
//! disk stays at a stable address.

const conduit = @import("conduit");
const soc = @import("soc");
const block = @import("../block/block.zig");
const clint = @import("../arch/riscv/clint.zig");
const pci = @import("../pci/pci.zig");
const mailbox = @import("../mailbox/mailbox.zig");

const virtio_blk = conduit.driver.virtio_blk;
const block_type = 2;

// One slot for each function of the PCI device table, when the tree has a host.
const pci_slots = if (soc.pci_host != null) soc.pci_scan.max_functions else 0;
pub const max_disks = soc.virtio_count + pci_slots;

pub const Disk = struct {
    driver: virtio_blk.Virtio,
    /// The function in the PCI device table, or null for a virtio-mmio disk.
    pci_index: ?usize,
    /// The MMIO base, or the bus, device and function of a PCI disk.
    base: u64,
};

// init() fills a disk before any reader sees it.
var disks: [max_disks]Disk = undefined; // zippy:ignore unsafe_undefined
var count: usize = 0;
var probed = false;

/// Binds every virtio disk once. Gives the disks that started, in boot order.
pub fn init() []Disk {
    if (probed) return disks[0..count];
    probed = true;
    const options: virtio_blk.Options = .{ .now_us = clint.nowUs };
    for (soc.virtio_devices) |vd| {
        const disk = &disks[count];
        disk.* = .{
            .driver = virtio_blk.bindTransport(.{ .mmio = .{
                .regs = if (mailbox.enabled) mailbox.regs(vd.base) else conduit.Mmio.direct(vd.base),
            } }, options),
            .pci_index = null,
            .base = vd.base,
        };
        if (disk.driver.start()) count += 1;
    }
    if (pci_slots > 0) bindPci(options);
    return disks[0..count];
}

fn bindPci(options: virtio_blk.Options) void {
    for (0..pci.functions().len) |index| {
        const kind = pci.virtioType(index) orelse continue;
        if (kind != block_type) continue;
        const transport = pci.openVirtio(index) orelse continue;
        const disk = &disks[count];
        disk.* = .{
            .driver = virtio_blk.bindTransport(.{ .pci = transport }, options),
            .pci_index = index,
            .base = pci.bdf(index),
        };
        if (!pci.enableBusMaster(index)) continue;
        const started = disk.driver.start();
        if (pci.checkDead(index) or !started) continue;
        count += 1;
    }
}

/// The disk as a generic block device. A failed read or write of a PCI disk
/// checks whether its function is dead.
pub fn device(disk: *Disk) block.Device {
    var dev = disk.driver.block();
    dev.ctx = disk;
    dev.read_blocks = readBlocks;
    if (dev.write_blocks != null) dev.write_blocks = writeBlocks;
    return dev;
}

fn readBlocks(ctx: ?*anyopaque, lba: u64, n: u32, buf: [*]u8) bool {
    const disk: *Disk = @ptrCast(@alignCast(ctx.?));
    if (disk.driver.read(lba, n, buf)) return true;
    if (disk.pci_index) |index| _ = pci.checkDead(index);
    return false;
}

fn writeBlocks(ctx: ?*anyopaque, lba: u64, n: u32, buf: [*]const u8) bool {
    const disk: *Disk = @ptrCast(@alignCast(ctx.?));
    if (disk.driver.write(lba, n, buf)) return true;
    if (disk.pci_index) |index| _ = pci.checkDead(index);
    return false;
}
