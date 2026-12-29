//! Harbor SD-in-SPI adapter. Weir binds conduit's sd_spi driver over a Harbor
//! SPI master at a raw MMIO base. A board can wire more than one SPI master, so
//! this module is instance-oriented: `bind` returns one card and storage.zig
//! owns the instances at stable addresses. The card exposes a generic block
//! device and its identification data through methods on the returned value.

const conduit = @import("conduit");

pub const SdSpi = conduit.driver.sd_spi.SdSpi;
/// The SD/MMC CID accessor (manufacturer, product, serial, date). Shared with
/// the native SD host, so storage.zig fills one Info from either.
pub const Cid = SdSpi.Cid;
pub const Date = Cid.Date;

// DMA block reads. The earlier LBA1+ corruption traced to the marginal 33 MHz
// core clock (SPI mis-execution); at the reliable lower clock the DMA read path
// is sound and it removes the per-byte PIO overhead that dominates a slow core.
const force_pio = false;

const divider_reg = 0x18;

/// Bind the SPI master at `base` and run the SD identification sequence in
/// `slot`. Read `cardPresent()` on the slot to learn whether a card answered.
/// Set `dma` when the controller has the block DMA engine, so block reads use it
/// over the poll. conduit's bind() builds the card on the stack, and the
/// identification does DMA into it, so the card is set up in `slot` instead.
pub fn bindInto(slot: *SdSpi, base: usize, dma: bool) void {
    const mmio = conduit.Mmio.direct(base);
    const opts: conduit.driver.sd_spi.Options = .{ .dma = dma and !force_pio };
    slot.* = .{ .spi = conduit.driver.harbor_spi.bind(mmio, .{
        .divider = opts.init_divider,
        .mode = 0,
        .dma = opts.dma,
    }) };
    if (slot.init() and opts.data_divider != 0) {
        mmio.write(u32, divider_reg, opts.data_divider);
    }
}
