//! Harbor SD/MMC boot storage. Thin adapter over conduit's harbor_sdio driver:
//! keeps the init/device/cardPresent surface storage.zig uses, while the SD init
//! sequence and the ADMA block transfers live once in conduit. One instance per
//! host lives in `devs`, at a stable module address so each block device's ctx
//! pointer stays valid (like the SPI cards in storage.zig).

const conduit = @import("conduit");
const soc = @import("soc");
const block = @import("../block/block.zig");
const clint = @import("../arch/riscv/clint.zig");
const console = @import("../console/console.zig");
const dma = @import("../dma.zig");
const Bounce = @import("../block/bounce.zig").Bounce;

// One driver instance per native SD/MMC host. init() binds a slot before any
// accessor reads it. A zero-length array when the platform has no host.
const devs = &dma.region.sdio;
var bounce: [soc.sdhci_count]Bounce = undefined;

/// The SD/MMC CID accessor, shared with the SPI card path.
pub const Cid = conduit.driver.harbor_sdio.HarborSdio.Cid;

/// Bring up host `idx` and initialise the inserted card. Returns true on success.
pub fn init(idx: usize, host: soc.SdhciController) bool {
    const opts: conduit.driver.harbor_sdio.Options = .{
        .freq = host.freq,
        .bus_width = if (host.bus_width == 1) .one else .four,
        .now_us = nowUs,
        .high_speed = host.high_speed,
        .max_hz = host.max_hz,
    };
    // bind() builds the driver on the stack, and init() does DMA into it. The
    // driver is set up in its dma region slot instead.
    devs[idx] = .{
        .mmio = conduit.Mmio.direct(host.base),
        .clk_freq = opts.freq,
        .bus_width = opts.bus_width,
        .data_hz = opts.data_hz,
        .now_us = opts.now_us,
        .high_speed = opts.high_speed,
        .max_hz = opts.max_hz,
        .busy_timeout_clocks = opts.busy_timeout_clocks,
    };
    _ = devs[idx].init();
    return devs[idx].cardPresent();
}

fn nowUs() u64 {
    const ticks_per_us = comptime @max(1, soc.timebase_hz / 1_000_000);
    return clint.time() / ticks_per_us;
}

/// Present host `idx`'s card as a generic block device for the partition/FS layers.
pub fn device(idx: usize) block.Device {
    var dev = devs[idx].block();
    dev.read_blocks = readReported;
    return bounce[idx].wrap(dev);
}

// The INT_STATUS bits of a Harbor SD host that explain a failed read.
const int_bits = [_]struct { mask: u32, name: []const u8 }{
    .{ .mask = 0x08, .name = "data-crc" },
    .{ .mask = 0x10, .name = "cmd-timeout" },
    .{ .mask = 0x40, .name = "rx-overrun" },
    .{ .mask = 0x80, .name = "dma-error" },
    .{ .mask = 0x100, .name = "data-timeout" },
    .{ .mask = 0x200, .name = "resp-crc" },
    .{ .mask = 0x400, .name = "resp-end" },
    .{ .mask = 0x800, .name = "resp-index" },
};

// Weir does not retry a failed read. The caller gets the error.
fn readReported(ctx: ?*anyopaque, lba: u64, count: u32, buf: [*]u8) bool {
    const dev: *conduit.driver.harbor_sdio.HarborSdio = @ptrCast(@alignCast(ctx));
    if (dev.block().read_blocks(ctx, lba, count, buf)) return true;
    const out = console.out;
    out.print("[weir] sd: read of {d} blocks at lba {d} failed, no retry", .{ count, lba }) catch {};
    if (dev.read_fault) |f| {
        out.print(": cmd{d} arg 0x{x} blocks {d} int_status 0x{x:0>3} status 0x{x} response {s} cmd12 {s}", .{
            f.cmd,
            f.card_addr,
            f.blocks,
            f.int_status,
            f.status,
            if (f.responded) "ok" else "bad",
            if (f.stopped) "ok" else "bad",
        }) catch {};
        if (f.int_status & 0x02 == 0) out.writeAll(" no-data-done") catch {};
        for (int_bits) |b| if (f.int_status & b.mask != 0) out.print(" {s}", .{b.name}) catch {};
    } else {
        out.writeAll(": before a command") catch {};
    }
    out.writeAll("\n") catch {};
    return false;
}

pub fn cardPresent(idx: usize) bool {
    return devs[idx].cardPresent();
}

/// Host `idx`'s card identity, read from its CID at bring-up.
pub fn cidInfo(idx: usize) Cid {
    return devs[idx].cidInfo();
}

/// The host index of the controller at `base`.
pub fn hostIndex(base: u64) ?usize {
    for (soc.sdhci_controllers, 0..) |ctrl, i| {
        if (ctrl.base == base) return i;
    }
    return null;
}

pub const Busy = conduit.driver.harbor_sdio.HarborSdio.Busy;

/// A raw ADMA read into `buf` with no bounce and no flush. `busy` runs while
/// the controller is busy.
pub fn readRaw(idx: usize, lba: u64, count: u32, buf: [*]u8, busy: ?Busy) bool {
    if (soc.sdhci_count == 0) unreachable;
    return devs[idx].readRaw(lba, count, buf, busy);
}

/// Host `idx`'s CSD words from bring-up.
pub fn csd(idx: usize) [4]u32 {
    if (soc.sdhci_count == 0) unreachable;
    return devs[idx].csd;
}

/// How to address the card on host `idx`.
pub const CardAddress = struct { rca: u32, high_capacity: bool };

/// The address data from bring-up, or null when the host has no card.
pub fn cardAddress(idx: usize) ?CardAddress {
    if (soc.sdhci_count == 0) return null;
    if (!devs[idx].cardPresent()) return null;
    return .{ .rca = devs[idx].rca, .high_capacity = devs[idx].high_capacity };
}

/// The interrupt status and the card status of the last failed write on host
/// `idx`. The card status is 0xffffffff when the card did not answer.
pub fn fault(idx: usize) [2]u32 {
    if (soc.sdhci_count == 0) unreachable;
    const f = devs[idx].fault;
    return .{ f.int_status, f.card_status orelse 0xffff_ffff };
}

/// The bus mode of the card on host `idx`.
pub const Speed = struct { high_speed: bool, clock_hz: u32, bus_width: u8 };

pub fn speed(idx: usize) Speed {
    if (soc.sdhci_count == 0) unreachable;
    const dev = &devs[idx];
    return .{
        .high_speed = dev.in_high_speed,
        .clock_hz = dev.clock_hz,
        .bus_width = if (dev.bus_width == .four) 4 else 1,
    };
}
