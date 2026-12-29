//! Block devices whose controller does DMA. On an Albion SoC the enclave closes
//! the firmware image to DMA masters, so each transfer goes through a buffer in
//! the dma region. On other SoCs the device is used as it is.

const soc = @import("soc");
const block = @import("block.zig");
const chunks = @import("chunks.zig");
const dma = @import("../dma.zig");

pub const Bounce = struct {
    inner: block.Device,

    /// The device to give to the block layers. On an Albion SoC it copies
    /// between the caller's buffer and the dma region, `dma.bounce_size` bytes
    /// at a time. All devices share the one bounce buffer, so block I/O must
    /// not overlap.
    pub fn wrap(self: *Bounce, inner: block.Device) block.Device {
        if (comptime soc.albion == null) return inner;
        self.inner = inner;
        var dev = inner;
        dev.ctx = self;
        dev.read_blocks = read;
        if (inner.write_blocks != null) dev.write_blocks = write;
        return dev;
    }

    fn read(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]u8) bool {
        const self: *Bounce = @ptrCast(@alignCast(ctx));
        return chunks.read(&self.inner, &dma.region.bounce, lba, count, buf);
    }

    fn write(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]const u8) bool {
        const self: *Bounce = @ptrCast(@alignCast(ctx));
        return chunks.write(&self.inner, &dma.region.bounce, lba, count, buf);
    }
};
