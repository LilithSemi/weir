//! The device structs that DMA masters read and write. They live in the dma
//! region of the layout and not in the image. On an Albion SoC the enclave
//! closes the image to DMA after its check.

const conduit = @import("conduit");
const soc = @import("soc");
const mem = @import("mem.zig");
const blk = @import("virtio/blk.zig");
const sd_trace = @import("drivers/sd_trace.zig");

pub const Region = struct {
    eth: conduit.driver.harbor_eth.Buffers,
    sdio: [soc.sdhci_count]conduit.driver.harbor_sdio.HarborSdio,
    disks: [blk.max_disks]blk.Disk,
    gpu: conduit.driver.virtio_gpu.Virtio,
    spi: [soc.spi_count]conduit.driver.sd_spi.SdSpi,
    trace: sd_trace.Buffers,
    bounce: [bounce_size]u8 align(8),
};

/// The bytes of one SD block transfer through the dma region.
pub const bounce_size = 4096;

comptime {
    if (@sizeOf(Region) > mem.dma_size) @compileError("the device structs do not fit in the dma region");
    if (mem.dma_base % @alignOf(Region) != 0) @compileError("the dma region is not aligned for the device structs");
}

/// The drivers set each struct before they use it.
pub const region: *Region = @ptrFromInt(mem.dma_base);
