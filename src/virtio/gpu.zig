//! virtio-gpu boot display. A thin adapter over conduit's virtio_gpu driver.
//! The device DMAs into the module-level `dev`, at a stable address.

const conduit = @import("conduit");
const soc = @import("soc");

var dev: conduit.driver.virtio_gpu.Virtio = undefined; // zippy:ignore unsafe_undefined
var found = false;
var ready = false;

/// Starts the first virtio-gpu and returns its size, or null with no GPU.
pub fn init() ?conduit.driver.virtio_gpu.Display {
    if (found) return dev.displayInfo();
    for (soc.virtio_devices) |vd| {
        dev = conduit.driver.virtio_gpu.bind(conduit.Mmio.direct(vd.base));
        if (dev.start()) {
            found = true;
            return dev.displayInfo();
        }
    }
    return null;
}

/// Shows `fb` on the scanout. Call once after init.
pub fn attach(fb: [*]u8, width: u32, height: u32) bool {
    ready = found and dev.setup(fb, width, height);
    return ready;
}

/// Copies the framebuffer to the screen.
pub fn present() void {
    if (ready) _ = dev.present();
}
