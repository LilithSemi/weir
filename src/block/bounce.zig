//! Block devices whose controller does DMA. On an Albion SoC the enclave closes
//! the firmware image to DMA masters, so each transfer goes through a buffer in
//! the dma region. On other SoCs the device is used as it is.

const soc = @import("soc");
const block = @import("block.zig");
const dma = @import("../dma.zig");

pub const Bounce = struct {
    inner: block.Device,

    /// The device to give to the block layers. On an Albion SoC it copies
    /// between the caller's buffer and the dma region, `dma.bounce_size` bytes
    /// at a time.
    pub fn wrap(self: *Bounce, inner: block.Device) block.Device {
        if (comptime soc.albion == null) return inner;
        self.inner = inner;
        var dev = inner;
        dev.ctx = self;
        dev.read_blocks = read;
        if (inner.write_blocks != null) dev.write_blocks = write;
        return dev;
    }

    fn chunk(self: *const Bounce) u32 {
        return @intCast(dma.bounce_size / self.inner.block_size);
    }

    fn read(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]u8) bool {
        const self: *Bounce = @ptrCast(@alignCast(ctx));
        const bs = self.inner.block_size;
        const bounce = &dma.region.bounce;
        var done: u32 = 0;
        while (done < count) {
            const n = @min(count - done, self.chunk());
            if (!self.inner.readBlocks(lba + done, n, bounce[0 .. n * bs])) return false;
            @memcpy(buf[done * bs ..][0 .. n * bs], bounce[0 .. n * bs]);
            done += n;
        }
        return true;
    }

    fn write(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]const u8) bool {
        const self: *Bounce = @ptrCast(@alignCast(ctx));
        const bs = self.inner.block_size;
        const bounce = &dma.region.bounce;
        var done: u32 = 0;
        while (done < count) {
            const n = @min(count - done, self.chunk());
            @memcpy(bounce[0 .. n * bs], buf[done * bs ..][0 .. n * bs]);
            if (!self.inner.writeBlocks(lba + done, n, bounce[0 .. n * bs])) return false;
            done += n;
        }
        return true;
    }
};
