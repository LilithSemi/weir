//! virtio-gpu boot display over conduit's virtio_gpu driver. Weir uses the
//! first GPU: the virtio-mmio slots first, then the virtio-pci functions in
//! bus order. The device DMAs into the module-level `dev`, at a stable address.

const conduit = @import("conduit");
const soc = @import("soc");
const clint = @import("../arch/riscv/clint.zig");
const pci = @import("../pci/pci.zig");
const mailbox = @import("../mailbox/mailbox.zig");

const virtio_gpu = conduit.driver.virtio_gpu;
const gpu_type = 16;

var dev: virtio_gpu.Virtio = undefined; // zippy:ignore unsafe_undefined
var probed = false;
var found = false;
var ready = false;
// The function in the PCI device table of a PCI GPU.
var pci_index: ?usize = null;

/// Starts the first virtio-gpu and returns its size, or null with no GPU.
pub fn init() ?virtio_gpu.Display {
    if (!probed) {
        probed = true;
        found = probe();
    }
    return if (found) dev.displayInfo() else null;
}

fn probe() bool {
    const options: virtio_gpu.Options = .{ .now_us = clint.nowUs };
    for (soc.virtio_devices) |vd| {
        dev = virtio_gpu.bindTransport(.{ .mmio = .{
            .regs = if (mailbox.enabled) mailbox.regs(vd.base) else conduit.Mmio.direct(vd.base),
        } }, options);
        if (dev.start()) return true;
    }
    for (0..pci.functions().len) |index| {
        const kind = pci.virtioType(index) orelse continue;
        if (kind != gpu_type) continue;
        const transport = pci.openVirtio(index) orelse continue;
        dev = virtio_gpu.bindTransport(.{ .pci = transport }, options);
        if (!pci.enableBusMaster(index)) continue;
        const started = dev.start();
        if (!pci.checkDead(index) and started) {
            pci_index = index;
            return true;
        }
    }
    return false;
}

/// Shows `fb` on the scanout. Call once after init.
pub fn attach(fb: [*]u8, width: u32, height: u32) bool {
    ready = found and dev.setup(fb, width, height);
    if (found and !ready) checkDead();
    return ready;
}

/// Copies the framebuffer to the screen.
pub fn present() void {
    if (ready and !dev.present()) checkDead();
}

fn checkDead() void {
    if (pci_index) |index| _ = pci.checkDead(index);
}
