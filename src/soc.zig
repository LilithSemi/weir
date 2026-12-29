//! SoC parameters. conduit's Builder discovers them from the embedded device
//! tree at comptime. Everything here bakes into the binary. Weir and the FSBL do
//! no runtime device lookup. The addresses are known at compile time, so boot
//! pays zero discovery cost. The same tree drives the linker base in build.zig,
//! so the layout and the link address stay in sync. With no -Ddtb, these fall
//! back to the common addresses.

const std = @import("std");
const conduit = @import("conduit");
const flash_dt = @import("flash_dt.zig");
const dt_reg = @import("dt_reg.zig");
const pci_dt = @import("pci/dt.zig");
const aia_dt = @import("aia_dt.zig");
/// The scan code shares one module with the host reader above.
pub const pci_scan = @import("pci/scan.zig");
const has_dt = @import("build_options").has_dtb;

// One matcher per SoC device class that Weir bakes in. conduit walks the
// embedded DTB once at comptime. It lowers each matched node's reg into an MMIO
// resource, and its clock frequency into a Clock resource.
const matchers = [_]conduit.Matcher{
    .{ .class = .uart, .dt_compatible = &.{ "ns16550a", "ns16550", "snps,dw-apb-uart" } },
    .{ .class = .timer, .dt_compatible = &.{ "riscv,clint0", "sifive,clint0" } },
    // The /memory node has no compatible property. conduit exposes its device_type.
    .{ .class = .memory, .dt_compatible = &.{"memory"} },
    .{ .class = .flash, .dt_compatible = &.{"jedec,spi-nor"} },
    .{ .class = .sdram, .dt_compatible = &.{ "harbor,ddr3-sdram", "harbor,sdram-controller" } },
    .{ .class = .tpm, .dt_compatible = &.{ "tcg,tpm-tis-mmio", "tcg,tpm-tis" } },
    // A goldfish RTC (QEMU virt). Only this RTC IP is matched today, so time.zig
    // binds it directly. A new RTC needs its compatible here and a bind arm there.
    .{ .class = .rtc, .dt_compatible = &.{"google,goldfish-rtc"} },
    // A native SD/MMC host, or a virtio-mmio transport (QEMU). Both are the
    // `.block` class; storage.zig picks the driver by the matched compatible.
    .{ .class = .block, .dt_compatible = &.{ "harbor,sd-host", "harbor,sd-host-emmc", "harbor,sdhci", "harbor,sdio", "virtio,mmio" } },
    // The external interrupt controller (PLIC or APLIC), for the ACPI MADT and DSDT.
    .{ .class = .intc, .dt_compatible = &.{ "riscv,plic0", "sifive,plic-1.0.0", "riscv,aplic" } },
    // A Harbor SPI master. On creek it carries an SD card in SPI mode (PmodSD).
    // storage.zig probes it for a card when there is no native SD host.
    .{ .class = .spi, .dt_compatible = &.{ "harbor,spi", "midstall,harbor-spi" } },
};

// The baked device table. Comptime only, and empty if no -Ddtb was embedded.
/// Every device conduit matched in the tree, with resolved resources (MMIO,
/// IRQ, clock) and the node's compatible ids. acpi.zig translates these into the
/// DSDT; the accessors below pull single values out.
pub const devices: []const conduit.Match = if (has_dt) blk: {
    @setEvalBranchQuota(4_000_000);
    var rd = conduit.dtree.Reader.initBuffer(@embedFile("soc_dtb")) catch
        @compileError("soc_dtb: invalid device tree");
    var be = conduit.backend.dtree.DtBackend.init(&rd);
    break :blk conduit.Builder.scan(&be, &matchers);
} else &.{};

fn firstMmio(class: conduit.Class) ?conduit.Resource.MmioRegion {
    @setEvalBranchQuota(4_000_000);
    var it = conduit.discover.ofClass(devices, class);
    while (it.next()) |m| if (m.mmio()) |r| return r;
    return null;
}
fn firstClockHz(class: conduit.Class) ?u64 {
    @setEvalBranchQuota(4_000_000);
    var it = conduit.discover.ofClass(devices, class);
    while (it.next()) |m| if (m.clock()) |c| return c.freq_hz;
    return null;
}

// Two devices can share a class (a native SD host and virtio are both `.block`),
// so these filter by the matched compatible as well.
fn hasId(m: *const conduit.Match, ids: []const []const u8) bool {
    for (m.ids.slice()) |x|
        for (ids) |want|
            if (std.mem.eql(u8, x, want)) return true;
    return false;
}
fn firstMmioId(class: conduit.Class, ids: []const []const u8) ?conduit.Resource.MmioRegion {
    @setEvalBranchQuota(4_000_000);
    var it = conduit.discover.ofClass(devices, class);
    while (it.next()) |m| if (hasId(m, ids)) if (m.mmio()) |r| return r;
    return null;
}
fn firstClockHzId(class: conduit.Class, ids: []const []const u8) ?u64 {
    @setEvalBranchQuota(4_000_000);
    var it = conduit.discover.ofClass(devices, class);
    while (it.next()) |m| if (hasId(m, ids)) if (m.clock()) |c| return c.freq_hz;
    return null;
}
fn countMmioId(class: conduit.Class, ids: []const []const u8) usize {
    @setEvalBranchQuota(4_000_000);
    var n: usize = 0;
    var it = conduit.discover.ofClass(devices, class);
    while (it.next()) |m| if (hasId(m, ids)) {
        if (m.mmio()) |_| n += 1;
    };
    return n;
}

const sdhci_ids = [_][]const u8{ "harbor,sd-host", "harbor,sd-host-emmc", "harbor,sdhci", "harbor,sdio" };
const virtio_ids = [_][]const u8{"virtio,mmio"};

pub const uart_base: usize = if (firstMmio(.uart)) |r| @intCast(r.base) else 0x10000000;
// The UART's own baud clock, which `uartDivisor` divides. This
// one IS a device clock, so the node's `clock-frequency` is the right source.
// The default is a guess for a tree that omits it, and a guess here sets every
// baud rate wrong. A board declares the rate instead of relying on it.
pub const uart_clock: usize = if (firstClockHz(.uart)) |hz| @intCast(hz) else 24000000;

const uart_ids = [_][]const u8{ "ns16550a", "ns16550", "snps,dw-apb-uart" };

fn uartProp(name: []const u8) ?u32 {
    if (!has_dt) return null;
    @setEvalBranchQuota(8_000_000);
    for (uart_ids) |id| {
        if (dt_reg.first(@embedFile("soc_dtb"), id) == null) continue;
        return dt_reg.propU32(@embedFile("soc_dtb"), id, name);
    }
    return null;
}

/// The shift from a UART register number to its byte offset (`reg-shift`).
pub const uart_reg_shift: u6 = blk: {
    const shift = uartProp("reg-shift") orelse 0;
    if (shift > 3) @compileError("the UART reg-shift in the device tree is over 3");
    break :blk shift;
};

/// The bytes in one access to a UART register (`reg-io-width`): 1 or 4.
pub const uart_io_width: u8 = blk: {
    const width = uartProp("reg-io-width") orelse 1;
    if (width != 1 and width != 4) @compileError("the UART reg-io-width in the device tree is not 1 or 4");
    break :blk width;
};

/// Access to the UART by register number, for conduit's ns16550a driver.
pub fn uartMmio() conduit.Mmio {
    return .{
        .ctx = @ptrFromInt(uart_base),
        .base = uart_base,
        .read_fn = uartRead,
        .write_fn = uartWrite,
    };
}

/// Reads the UART register with the number `index`.
pub inline fn uartRegister(index: usize) u8 {
    return @truncate(uartRead(@ptrFromInt(uart_base), index, .byte));
}

fn uartRead(ctx: ?*anyopaque, index: usize, _: conduit.Mmio.Width) u64 {
    const addr = @intFromPtr(ctx) + (index << uart_reg_shift);
    if (uart_io_width == 4) return @as(u8, @truncate(@as(*volatile u32, @ptrFromInt(addr)).*));
    return @as(*volatile u8, @ptrFromInt(addr)).*;
}

fn uartWrite(ctx: ?*anyopaque, index: usize, _: conduit.Mmio.Width, value: u64) void {
    const addr = @intFromPtr(ctx) + (index << uart_reg_shift);
    const byte: u8 = @truncate(value);
    if (uart_io_width == 4) {
        @as(*volatile u32, @ptrFromInt(addr)).* = byte;
    } else {
        @as(*volatile u8, @ptrFromInt(addr)).* = byte;
    }
}

/// The 16550 divisor latch value for `baud`. The UART sends at the clock divided
/// by 16 and by the divisor. Null when the nearest divisor is 0 or over 0xffff.
pub fn uartDivisor(baud: u32) ?u16 {
    if (baud == 0) return null;
    const step = 16 * @as(u64, baud);
    const div = (uart_clock + step / 2) / step;
    if (div == 0 or div > 0xffff) return null;
    return @intCast(div);
}
pub const clint_base: usize = if (firstMmio(.timer)) |r| @intCast(r.base) else 0x2000000;

/// The architectural timebase: the rate the RISC-V `time` counter (CLINT mtime)
/// increments at. conduit reads it from the platform description, never from a
/// timer device's own clock. The two are different things, and a CLINT normally
/// declares no clock of its own, so a device-class lookup finds nothing.
///
/// Null means the description does not say. Weir then has to pick a value, and
/// `timebase_known` reports that it did.
const timebase_from_platform: ?u64 = if (has_dt) readTimebaseHz() else null;

/// True when `timebase_hz` came from the platform description. False means
/// `timebase_hz` is the QEMU-virt default, which is wrong on every other board:
/// every delay Weir computes is then scaled by the ratio, and the timebase Weir
/// reports to the OS in the ACPI RHCT is wrong by the same ratio. platform.zig
/// says so on the console at boot.
pub const timebase_known: bool = timebase_from_platform != null;

// QEMU's virt machine runs mtime at 10 MHz. No other platform is promised that
// rate, so this default is correct for QEMU virt and for nothing else. A board
// declares `timebase-frequency` on its cpu node instead of relying on it.
const qemu_virt_timebase_hz: u64 = 10_000_000;

/// Ticks per second of the CLINT mtime counter. Every computed delay and every
/// reported time scales with it, so a wrong value is a proportional error in
/// all of them.
pub const timebase_hz: u64 = timebase_from_platform orelse qemu_virt_timebase_hz;

fn readTimebaseHz() ?u64 {
    @setEvalBranchQuota(4_000_000);
    var rd = conduit.dtree.Reader.initBuffer(@embedFile("soc_dtb")) catch return null;
    var be = conduit.backend.dtree.DtBackend.init(&rd);
    return conduit.Builder.timebaseHz(&be);
}

// A real-time clock, if the platform has one. 0 base means none, and time.zig
// falls back to a software clock from the UNIX epoch.
const rtc_mmio = firstMmio(.rtc);
pub const rtc_present: bool = rtc_mmio != null;
pub const rtc_base: usize = if (rtc_mmio) |r| @intCast(r.base) else 0;
pub const ram_base: usize = if (firstMmio(.memory)) |r| @intCast(r.base) else 0x80000000;
pub const ram_size: usize = if (firstMmio(.memory)) |r| @intCast(r.size) else 0x10000000;
pub const flash_base: usize = if (firstMmio(.flash)) |r| @intCast(r.base) else 0x20000000;

/// The compatible ids of the memory controller node. It is empty when the tree
/// has no memory controller.
pub const sdram_ids: []const []const u8 = blk: {
    @setEvalBranchQuota(4_000_000);
    var it = conduit.discover.ofClass(devices, .sdram);
    break :blk if (it.next()) |m| m.ids.slice() else &.{};
};

// The SPI flash write port, the flash partitions and the CFI banks, read from
// the tree in one walk.
// A function, so the scan result exists at comptime only and takes no image space.
fn flashScan() flash_dt.Scan {
    return comptime if (has_dt) blk: {
        @setEvalBranchQuota(8_000_000);
        break :blk flash_dt.scan(@embedFile("soc_dtb"));
    } else .{};
}

pub const FlashPartition = flash_dt.Partition;

/// The write port of the SPI flash controller. Null when the tree has none.
pub const flash_ctrl_base: ?usize = if (flashScan().norRegion("ctrl")) |r| @intCast(r.base) else null;

/// The memory mapped read region that `reg-names` calls "xip". Null when the tree has none.
pub const flash_xip: ?struct { base: usize, size: usize } = if (flashScan().norRegion("xip")) |r|
    .{ .base = @intCast(r.base), .size = @intCast(r.size) }
else
    null;

comptime {
    if (flashScan().malformed)
        @compileError("a flash partition node in the device tree has a reg that does not decode");
    if (flashScan().count > flash_dt.max_partitions)
        @compileError("the device tree has more flash partitions than flash_dt.max_partitions");
}

const flash_partitions_arr: [flashScan().partitions().len]FlashPartition = blk: {
    var arr: [flashScan().partitions().len]FlashPartition = undefined;
    for (flashScan().partitions(), 0..) |p, i| arr[i] = p;
    break :blk arr;
};

/// Every flash partition, in device tree order. The index is the bit number in
/// the lock mask.
pub const flash_partitions: []const FlashPartition = &flash_partitions_arr;

/// The Albion enclave of the host, when the tree has its mailbox.
pub const Albion = struct {
    /// Channel 0 starts here. Channel 1 follows at 8 KiB.
    mailbox: usize,
    /// The read only boot status port.
    boot: usize,
    /// The `river-albion` flash partition with the enclave firmware.
    firmware: FlashPartition,
};

pub const albion: ?Albion = if (!has_dt) null else blk: {
    @setEvalBranchQuota(4_000_000);
    const dtb = @embedFile("soc_dtb");
    const mailbox_node = dt_reg.first(dtb, "lilithsemi,albion-mailbox") orelse break :blk null;
    const boot = dt_reg.first(dtb, "lilithsemi,albion-boot-status") orelse
        @compileError("the tree has an Albion mailbox but no lilithsemi,albion-boot-status node");
    const index = flash_dt.findPartition(flash_partitions, "river-albion") orelse
        @compileError("the tree has an Albion mailbox but no river-albion flash partition");
    if (mailbox_node.base % 0x2000 != 0) @compileError("the Albion mailbox is not on an 8 KiB boundary");
    break :blk .{ .mailbox = @intCast(mailbox_node.base), .boot = @intCast(boot.base), .firmware = flash_partitions[index] };
};

/// The partitions of the `harbor,spi-flash-port` node as a Linux `mtdparts=`
/// argument. Under ACPI, Linux reads no partitions from the tree. The mtd id is
/// the `label` of the port node, or `harbor-spi-flash`, the name of the Harbor
/// driver. Empty when the tree has no port node or it has no partitions.
pub const mtdparts: []const u8 = blk: {
    const found = flashScan();
    if (!found.port_found or found.osPartitions().len == 0) break :blk "";
    break :blk flash_dt.mtdparts(if (found.port_label.len > 0) found.port_label else "harbor-spi-flash", found.osPartitions());
};

/// Index of the `river-vars` partition in `flash_partitions`.
pub const vars_partition_index: ?usize = flash_dt.findPartition(flash_partitions, "river-vars");

/// Index of the `river-firmware` partition in `flash_partitions`.
pub const firmware_partition_index: ?usize = flash_dt.findPartition(flash_partitions, "river-firmware");

/// The second bank of a `cfi-flash` node (QEMU virt). The variable store uses it.
pub const cfi_vars_base: ?usize = if (flashScan().cfiBank(1)) |r| @intCast(r.base) else null;

/// The Harbor unit ID block. Null when the tree has none.
pub const unit_id_base: ?usize = if (has_dt) blk: {
    @setEvalBranchQuota(8_000_000);
    const r = dt_reg.first(@embedFile("soc_dtb"), "harbor,unit-id") orelse break :blk null;
    break :blk @intCast(r.base);
} else null;

pub const Syscon = struct { address: usize, value: u32 };

fn syscon(comptime id: []const u8) ?Syscon {
    @setEvalBranchQuota(8_000_000);
    const dtb = @embedFile("soc_dtb");
    if (dt_reg.count(dtb, id) == 0) return null;
    // Without a regmap, the parent node has the registers.
    const regmap = if (dt_reg.propU32(dtb, id, "regmap")) |handle|
        dt_reg.byPhandle(dtb, handle) orelse
            @compileError("the regmap of the " ++ id ++ " node names no node with a reg")
    else
        dt_reg.parentOf(dtb, id) orelse
            @compileError("the " ++ id ++ " node has no regmap and no parent with a reg");
    return .{
        .address = @intCast(regmap.base + (dt_reg.propU32(dtb, id, "offset") orelse 0)),
        .value = dt_reg.propU32(dtb, id, "value") orelse return null,
    };
}

// A build without a tree is for QEMU virt, which has the SiFive test device.
const qemu_test_base = 0x100000;

/// The register write that turns the power off. Null when the tree has no
/// `syscon-poweroff` node.
pub const poweroff: ?Syscon = if (has_dt)
    syscon("syscon-poweroff")
else
    .{ .address = qemu_test_base, .value = 0x5555 };

/// The register write that resets the system. Null when the tree has no
/// `syscon-reboot` node.
pub const reboot: ?Syscon = if (has_dt)
    syscon("syscon-reboot")
else
    .{ .address = qemu_test_base, .value = 0x7777 };

/// The start of the boot ROM, where a hart starts after a reset. Null when the
/// tree has no `harbor,maskrom` node.
pub const restart_vector: ?usize = if (has_dt) blk: {
    @setEvalBranchQuota(8_000_000);
    const r = dt_reg.first(@embedFile("soc_dtb"), "harbor,maskrom") orelse break :blk null;
    break :blk @intCast(r.base);
} else null;

/// The Harbor power controller, from the `harbor,power-controller` node.
pub const PowerController = struct {
    base: usize,
    /// The RESET value that starts a reboot.
    reset_value: u32,
    warm: bool,
    cold: bool,
    /// The SLP_TYP of the soft off state. Null when the block has no s5.
    soft_off: ?u32,
};

pub const power_controller: ?PowerController = if (has_dt) blk: {
    @setEvalBranchQuota(8_000_000);
    const dtb = @embedFile("soc_dtb");
    const id = "harbor,power-controller";
    const r = dt_reg.first(dtb, id) orelse break :blk null;
    const s5 = dt_reg.propStringIndex(dtb, id, "sleep-states", "s5");
    break :blk .{
        .base = @intCast(r.base),
        .reset_value = dt_reg.propU32(dtb, id, "reset-value") orelse 0xA5,
        .warm = dt_reg.propStringIndex(dtb, id, "reboot-levels", "warm") != null,
        .cold = dt_reg.propStringIndex(dtb, id, "reboot-levels", "cold") != null,
        .soft_off = if (s5) |i|
            dt_reg.propCell(dtb, id, "sleep-types", i) orelse
                @compileError("the sleep-types of the " ++ id ++ " node have no s5 value")
        else
            null,
    };
} else null;

/// The Harbor reset controller. Null when the tree has none.
pub const reset_controller_base: ?usize = if (has_dt) blk: {
    @setEvalBranchQuota(8_000_000);
    const r = dt_reg.first(@embedFile("soc_dtb"), "harbor,reset-controller") orelse break :blk null;
    break :blk @intCast(r.base);
} else null;

/// One pin of a Harbor GPIO block, from a `gpios` property.
pub const Pin = struct {
    /// The register block of the GPIO.
    base: usize,
    pin: u5,
    active_low: bool,
};

fn pin(comptime id: []const u8, comptime name: []const u8) ?Pin {
    const dtb = @embedFile("soc_dtb");
    const handle = dt_reg.propCell(dtb, id, name, 0) orelse return null;
    const block = dt_reg.byPhandle(dtb, handle) orelse
        @compileError("the " ++ name ++ " of the " ++ id ++ " node names no node with a reg");
    const number = dt_reg.propCell(dtb, id, name, 1) orelse
        @compileError("the " ++ name ++ " of the " ++ id ++ " node has no pin number");
    if (number > 31) @compileError("the " ++ name ++ " of the " ++ id ++ " node has a pin number over 31");
    const flags = dt_reg.propCell(dtb, id, name, 2) orelse 0;
    return .{ .base = @intCast(block.base), .pin = @intCast(number), .active_low = flags & 1 != 0 };
}

/// An ESP32 with the AT command firmware on a UART.
pub const EspAt = struct {
    uart_base: usize,
    uart_clock: u32,
    reg_shift: u6,
    io_width: u8,
    /// The baud rate of the module after a reset, from `current-speed`.
    baud: u32,
    /// The baud rate for the data, from `max-speed`.
    max_baud: u32,
    /// The pin that lets the module run. The module is in reset without it.
    enable: Pin,
    /// The pin that connects the module to the UART, on a board that has one.
    select: ?Pin,
};

/// The PCI host bridge, or null when the tree has none.
pub const pci_host: ?pci_dt.Host = if (has_dt) blk: {
    @setEvalBranchQuota(16_000_000);
    break :blk pci_dt.fromDtb(@embedFile("soc_dtb"));
} else null;

/// The AIA interrupt controllers, or null when the tree has none.
pub const aia: ?aia_dt.Info = if (has_dt) blk: {
    @setEvalBranchQuota(16_000_000);
    const info = aia_dt.parse(@embedFile("soc_dtb")) catch |e|
        @compileError("the AIA nodes of the tree: " ++ @errorName(e));
    break :blk if (info.imsic_count == 0 and info.aplic_count == 0) null else info;
} else null;

const aia_hidden_found = blk: {
    var out: [aia_dt.hidden_max]aia_dt.Path = undefined;
    const n = if (aia) |info| info.hidden(&out) else 0;
    var paths: [n]aia_dt.Path = undefined;
    for (out[0..n], 0..) |p, i| paths[i] = p;
    const final = paths;
    break :blk final;
};

const aia_hidden_arr: [aia_hidden_found.len][]const u8 = blk: {
    var names: [aia_hidden_found.len][]const u8 = undefined;
    for (&aia_hidden_found, 0..) |*p, i| names[i] = p.slice();
    break :blk names;
};

/// The full paths of the AIA nodes that the OS must not see.
pub const aia_hidden: []const []const u8 = &aia_hidden_arr;

const esp_at_id = "espressif,esp-at";

/// The module of the `espressif,esp-at` node. The UART is the parent of that
/// node. Null when the tree has no such node.
pub const esp_at: ?EspAt = if (has_dt) blk: {
    @setEvalBranchQuota(16_000_000);
    const dtb = @embedFile("soc_dtb");
    if (dt_reg.count(dtb, esp_at_id) == 0) break :blk null;
    const uart = dt_reg.parentOf(dtb, esp_at_id) orelse
        @compileError("the parent of the " ++ esp_at_id ++ " node has no reg");
    if (uart.base == uart_base) @compileError("the " ++ esp_at_id ++ " node is on the console UART");
    const baud = dt_reg.propU32(dtb, esp_at_id, "current-speed") orelse 115200;
    for (uart_ids) |id| {
        for (0..dt_reg.count(dtb, id)) |i| {
            if (dt_reg.nth(dtb, id, i).?.base != uart.base) continue;
            const width = dt_reg.nthPropU32(dtb, id, i, "reg-io-width") orelse 1;
            if (width != 1 and width != 4) @compileError("the reg-io-width of the modem UART is not 1 or 4");
            break :blk .{
                .uart_base = @intCast(uart.base),
                .uart_clock = dt_reg.nthPropU32(dtb, id, i, "clock-frequency") orelse
                    @compileError("the modem UART has no clock-frequency"),
                .reg_shift = @intCast(dt_reg.nthPropU32(dtb, id, i, "reg-shift") orelse 0),
                .io_width = @intCast(width),
                .baud = baud,
                .max_baud = dt_reg.propU32(dtb, esp_at_id, "max-speed") orelse baud,
                .enable = pin(esp_at_id, "enable-gpios") orelse
                    @compileError("the " ++ esp_at_id ++ " node has no enable-gpios"),
                .select = pin(esp_at_id, "select-gpios"),
            };
        }
    }
    @compileError("the parent of the " ++ esp_at_id ++ " node is not a 16550 UART");
} else null;

pub const Eth = struct {
    /// The register block.
    base: usize,
    /// The clock of the MDIO divider.
    clock_hz: u32,
    /// The address of the PHY on the MDIO bus. Null makes the driver scan
    /// the bus.
    phy_addr: ?u5,
    /// The PHY adds the RGMII clock delays (phy-mode "rgmii-id").
    rgmii_delays: bool,
    max_speed_mbps: u32,
    /// The address from the tree, if it has one.
    mac: ?[6]u8,
};

const eth_id = "harbor,ethernet-1";

/// The first `harbor,ethernet-1` node that is not disabled. Null when the
/// tree has none.
pub const eth: ?Eth = if (has_dt) blk: {
    @setEvalBranchQuota(8_000_000);
    const dtb = @embedFile("soc_dtb");
    const n = dt_reg.firstEnabled(dtb, eth_id) orelse break :blk null;
    const r = dt_reg.nth(dtb, eth_id, n).?;
    const phy_addr: ?u5 = if (dt_reg.nthPropU32(dtb, eth_id, n, "phy-handle")) |handle| addr: {
        const phy = dt_reg.byPhandle(dtb, handle) orelse
            @compileError("the phy-handle of the " ++ eth_id ++ " node names no node with a reg");
        if (phy.base > 31) @compileError("the PHY address of the " ++ eth_id ++ " node is over 31");
        break :addr @intCast(phy.base);
    } else null;
    const phy_mode = if (dt_reg.nthPropBytes(dtb, eth_id, n, "phy-mode")) |b| std.mem.sliceTo(b, 0) else "";
    if (std.mem.eql(u8, phy_mode, "rgmii-rxid") or std.mem.eql(u8, phy_mode, "rgmii-txid"))
        @compileError("phy-mode \"" ++ phy_mode ++ "\" of the " ++ eth_id ++ " node is not supported");
    break :blk .{
        .base = @intCast(r.base),
        .clock_hz = dt_reg.nthPropU32(dtb, eth_id, n, "clock-frequency") orelse
            @compileError("the " ++ eth_id ++ " node has no clock-frequency"),
        .phy_addr = phy_addr,
        .rgmii_delays = std.mem.eql(u8, phy_mode, "rgmii-id"),
        .max_speed_mbps = dt_reg.nthPropU32(dtb, eth_id, n, "max-speed") orelse 1000,
        .mac = ethMac(dtb, n),
    };
} else null;

/// The first of `local-mac-address` and `mac-address` that is not all zero.
fn ethMac(comptime dtb: []const u8, comptime n: usize) ?[6]u8 {
    for ([_][]const u8{ "local-mac-address", "mac-address" }) |name| {
        const bytes = dt_reg.nthPropBytes(dtb, eth_id, n, name) orelse continue;
        if (bytes.len != 6) @compileError("the " ++ name ++ " of the " ++ eth_id ++ " node is not 6 bytes");
        const mac: [6]u8 = bytes[0..6].*;
        if (std.mem.allEqual(u8, &mac, 0)) continue;
        if (mac[0] & 1 != 0) @compileError("the " ++ name ++ " of the " ++ eth_id ++ " node is a multicast address");
        return mac;
    }
    return null;
}

pub const Framebuffer = struct { base: usize, size: usize };

/// The memory of a `simple-framebuffer` node. Null when the tree has none.
pub const framebuffer: ?Framebuffer = if (has_dt) blk: {
    @setEvalBranchQuota(8_000_000);
    const r = dt_reg.first(@embedFile("soc_dtb"), "simple-framebuffer") orelse break :blk null;
    break :blk .{ .base = @intCast(r.base), .size = @intCast(r.size) };
} else null;

pub const Display = struct {
    /// The register block.
    base: usize,
    /// The framebuffer of a build with a fixed one, from `memory-region`.
    fixed: ?Framebuffer,
    /// The memory that the display can show, from `harbor,scanout-memory`.
    scanout: ?Framebuffer,
};

const display_id = "harbor,display";

const display_count: usize = if (has_dt) blk: {
    @setEvalBranchQuota(8_000_000);
    break :blk dt_reg.count(@embedFile("soc_dtb"), display_id);
} else 0;

const displays_arr: [display_count]Display = blk: {
    @setEvalBranchQuota(8_000_000);
    var arr: [display_count]Display = undefined;
    for (&arr, 0..) |*display, i| {
        const dtb = @embedFile("soc_dtb");
        const reg = dt_reg.nth(dtb, display_id, i) orelse
            @compileError("a display node in the device tree has a reg that does not decode");
        const region: ?dt_reg.Region = if (dt_reg.nthPropU32(dtb, display_id, i, "memory-region")) |phandle|
            dt_reg.byPhandle(dtb, phandle) orelse
                @compileError("the memory-region of a display node names no node with a reg")
        else
            null;
        display.* = .{
            .base = @intCast(reg.base),
            .fixed = if (region) |r| .{ .base = @intCast(r.base), .size = @intCast(r.size) } else null,
            .scanout = if (dt_reg.nthPropRegion(dtb, display_id, i, "harbor,scanout-memory")) |r|
                .{ .base = @intCast(r.base), .size = @intCast(r.size) }
            else
                null,
        };
    }
    break :blk arr;
};

/// Every Harbor display, in device tree order.
pub const displays: []const Display = &displays_arr;

const tpm_mmio = firstMmio(.tpm);
pub const tpm_present: bool = tpm_mmio != null;
pub const tpm_base: usize = if (tpm_mmio) |r| @intCast(r.base) else 0x04000000;

// The PLIC record of the MADT uses this value only. On an AIA tree it is the first APLIC.
const plic_mmio = firstMmio(.intc);
pub const plic_base: usize = if (plic_mmio) |r| @intCast(r.base) else 0x0c000000;
pub const plic_size: usize = if (plic_mmio) |r| @intCast(r.size) else 0x0400_0000;

// The PLIC's source count and its contexts, both read from the PLIC node of the
// device tree. The ACPI MADT reports them, and on the ACPI path they are the
// only place an OS can get them from: the DSDT carries the register window and
// the GSI base, never the source count or the context map.

/// Number of external interrupt sources the PLIC implements (`riscv,ndev`). An
/// OS sizes its interrupt domain from it. Falls back to the architectural
/// maximum when the tree does not say, which is safe but wasteful.
pub const plic_ndev: u32 = if (has_dt) readPlicNdev() else 1023;

/// One PLIC context. The PLIC node's `interrupts-extended` lists the contexts
/// in context order, so the index into `plic_contexts` is the context number
/// the PLIC decodes. Each entry names the hart it interrupts and the local
/// interrupt cause it drives (11 = machine external, 9 = supervisor external).
pub const PlicContext = struct { hart_id: u64, cause: u32 };

const plic_context_count: usize = if (has_dt) countPlicContexts() else 0;
const plic_contexts_arr: [plic_context_count]PlicContext =
    if (has_dt) readPlicContexts(plic_context_count) else .{};

/// Every PLIC context, in context order. Empty when no tree is embedded.
pub const plic_contexts: []const PlicContext = &plic_contexts_arr;

/// Number of harts in the tree. At least one: a tree with no cpu node is
/// broken, and Weir is running, so a hart exists.
pub const hart_count: usize = if (has_dt) countHarts() else 1;

const harts_arr: [hart_count]u64 = if (has_dt) readHarts(hart_count) else .{0};

/// Every hart id, in device-tree order. The first is the boot hart.
pub const harts: []const u64 = &harts_arr;

/// The largest hart id in the tree, plus 1.
pub const hart_id_limit: usize = blk: {
    var limit: u64 = 1;
    for (harts_arr) |id| limit = @max(limit, id +| 1);
    break :blk @intCast(@min(limit, std.math.maxInt(usize)));
};

/// A device-tree address cell pair, either one or two cells wide.
fn readCells(v: []const u8) u64 {
    if (v.len >= 8) return std.mem.readInt(u64, v[0..8], .big);
    if (v.len >= 4) return std.mem.readInt(u32, v[0..4], .big);
    return 0;
}

/// The raw value of `want` on the PLIC node, or null.
///
/// The PLIC is found by its `compatible`, not by its node name, because the
/// name differs between generators (`plic@`, `plic-1-0-0@`). Properties can
/// come in any order, so the value is only accepted once the node ends and the
/// compatible is known.
fn plicProp(want: []const u8) ?[]const u8 {
    @setEvalBranchQuota(8_000_000);
    var rd = conduit.dtree.Reader.initBuffer(@embedFile("soc_dtb")) catch return null;
    var it = rd.nodeIterator();
    var depth: usize = 0;
    var is_plic = false;
    var value: ?[]const u8 = null;
    while (it.next() catch return null) |node| switch (node) {
        // Do not reset while inside the PLIC's own subtree, so a child node
        // cannot drop the properties collected from the PLIC itself.
        .begin => |bg| if (!is_plic or bg.depth <= depth) {
            depth = bg.depth;
            is_plic = false;
            value = null;
        },
        // A property reports the depth of its node plus one.
        .prop => |p| if (p.depth == depth + 1) {
            if (std.mem.eql(u8, p.name, "compatible") and
                std.mem.indexOf(u8, p.value, "plic") != null) is_plic = true;
            if (std.mem.eql(u8, p.name, want)) value = p.value;
        },
        .end => |e| if (e.depth == depth and is_plic) return value,
    };
    return null;
}

// A PLIC decodes sources 1 to 1023, so 1023 is both the architectural maximum
// and the safe fallback when the tree does not say.
const plic_max_sources: u32 = 1023;

fn readPlicNdev() u32 {
    const v = plicProp("riscv,ndev") orelse return plic_max_sources;
    if (v.len < 4) return plic_max_sources;
    return @min(std.mem.readInt(u32, v[0..4], .big), plic_max_sources);
}

// `interrupts-extended` holds one phandle plus one interrupt cell per context.
// The hart local interrupt controller declares `#interrupt-cells = <1>`, so an
// entry is 8 bytes.
const plic_context_entry_len = 8;

fn countPlicContexts() usize {
    @setEvalBranchQuota(8_000_000);
    const v = plicProp("interrupts-extended") orelse return 0;
    return v.len / plic_context_entry_len;
}

fn readPlicContexts(comptime n: usize) [n]PlicContext {
    @setEvalBranchQuota(8_000_000);
    var arr: [n]PlicContext = undefined;
    const v = plicProp("interrupts-extended") orelse return arr;
    for (0..n) |i| {
        const e = v[i * plic_context_entry_len ..][0..plic_context_entry_len];
        arr[i] = .{
            .hart_id = phandleToHart(std.mem.readInt(u32, e[0..4], .big)) orelse 0,
            .cause = std.mem.readInt(u32, e[4..8], .big),
        };
    }
    return arr;
}

/// The hart that owns the local interrupt controller with this phandle. The
/// controller is a child of the cpu node, and the cpu node's `reg` is the hart
/// id, so the walk carries the last cpu node seen.
fn phandleToHart(phandle: u32) ?u64 {
    @setEvalBranchQuota(8_000_000);
    var rd = conduit.dtree.Reader.initBuffer(@embedFile("soc_dtb")) catch return null;
    var it = rd.nodeIterator();
    var cpu_depth: ?usize = null;
    var hart: u64 = 0;
    while (it.next() catch return null) |node| switch (node) {
        .begin => |bg| {
            if (std.mem.startsWith(u8, bg.name, "cpu@")) {
                cpu_depth = bg.depth;
                hart = 0;
            } else if (cpu_depth) |d| {
                if (bg.depth <= d) cpu_depth = null;
            }
        },
        .prop => |p| if (cpu_depth) |d| {
            if (p.depth == d + 1 and std.mem.eql(u8, p.name, "reg")) hart = readCells(p.value);
            if (p.depth == d + 2 and std.mem.eql(u8, p.name, "phandle") and p.value.len >= 4 and
                std.mem.readInt(u32, p.value[0..4], .big) == phandle) return hart;
        },
        .end => {},
    };
    return null;
}

fn countHarts() usize {
    @setEvalBranchQuota(8_000_000);
    var rd = conduit.dtree.Reader.initBuffer(@embedFile("soc_dtb")) catch return 1;
    var it = rd.nodeIterator();
    var n: usize = 0;
    while (it.next() catch return 1) |node| switch (node) {
        .begin => |bg| if (std.mem.startsWith(u8, bg.name, "cpu@")) {
            n += 1;
        },
        .prop, .end => {},
    };
    return if (n == 0) 1 else n;
}

/// The harts take the store bus error interrupt (cause 16) and have its CSRs
/// 0x7c7 and 0xfc1. Only true when every cpu node has the property.
pub const store_bus_error_irq: bool = has_dt and cpusWith(@embedFile("soc_dtb"), "lilith,store-bus-error-irq") == hart_count;

fn cpusWith(dtb: []const u8, prop: []const u8) usize {
    @setEvalBranchQuota(8_000_000);
    var rd = conduit.dtree.Reader.initBuffer(dtb) catch return 0;
    var it = rd.nodeIterator();
    var n: usize = 0;
    var cpu_depth: ?usize = null;
    while (it.next() catch return 0) |node| switch (node) {
        .begin => |bg| {
            if (std.mem.startsWith(u8, bg.name, "cpu@")) {
                cpu_depth = bg.depth;
            } else if (cpu_depth) |d| {
                if (bg.depth <= d) cpu_depth = null;
            }
        },
        .prop => |p| if (cpu_depth) |d| {
            if (p.depth == d + 1 and std.mem.eql(u8, p.name, prop)) n += 1;
        },
        .end => {},
    };
    return n;
}

fn readHarts(comptime n: usize) [n]u64 {
    @setEvalBranchQuota(8_000_000);
    var arr: [n]u64 = @splat(0);
    var rd = conduit.dtree.Reader.initBuffer(@embedFile("soc_dtb")) catch return arr;
    var it = rd.nodeIterator();
    var i: usize = 0;
    var cpu_depth: ?usize = null;
    while (it.next() catch return arr) |node| switch (node) {
        .begin => |bg| {
            if (std.mem.startsWith(u8, bg.name, "cpu@") and i < n) {
                cpu_depth = bg.depth;
            } else if (cpu_depth) |d| {
                if (bg.depth <= d) cpu_depth = null;
            }
        },
        .prop => |p| if (cpu_depth) |d| {
            if (p.depth == d + 1 and std.mem.eql(u8, p.name, "reg")) {
                arr[i] = readCells(p.value);
                i += 1;
                cpu_depth = null;
            }
        },
        .end => {},
    };
    return arr;
}

// The boot hart's ISA string, read from the device tree (/cpus/cpu@N's
// `riscv,isa`) for the ACPI RHCT. An OS validates it against the hardware, so it
// must be the real string (e.g. QEMU's long rv64imafdc_zicsr_... form), never an
// assumption. Falls back to the mandatory base when no tree is embedded.
pub const cpu_isa: []const u8 = if (has_dt) readCpuIsa() else "rv64imac_zicsr_zifencei";

fn readCpuIsa() []const u8 {
    @setEvalBranchQuota(8_000_000);
    const fallback = "rv64imac_zicsr_zifencei";
    var rd = conduit.dtree.Reader.initBuffer(@embedFile("soc_dtb")) catch return fallback;
    var it = rd.nodeIterator();
    var in_cpu = false;
    while (it.next() catch return fallback) |node| switch (node) {
        .begin => |bg| in_cpu = std.mem.startsWith(u8, bg.name, "cpu@"),
        .prop => |p| if (in_cpu and std.mem.eql(u8, p.name, "riscv,isa")) {
            // The property is a null-terminated string; drop the terminator.
            const v = p.value;
            return if (v.len > 0 and v[v.len - 1] == 0) v[0 .. v.len - 1] else v;
        },
        .end => {},
    };
    return fallback;
}

// The board name and the core name, for the SMBIOS tables. The root `model`
// names the board. A `model` in the cpu node names the core.
pub const model: []const u8 = if (has_dt) readModel(.root, "River") else "River";
pub const cpu_model: []const u8 = if (has_dt) readModel(.cpu, "River") else "River";

fn readModel(comptime where: enum { root, cpu }, comptime fallback: []const u8) []const u8 {
    @setEvalBranchQuota(8_000_000);
    var rd = conduit.dtree.Reader.initBuffer(@embedFile("soc_dtb")) catch return fallback;
    var it = rd.nodeIterator();
    var depth: usize = 0;
    var root_depth: ?usize = null;
    var in_cpu = false;
    while (it.next() catch return fallback) |node| switch (node) {
        .begin => |bg| {
            depth = bg.depth;
            if (root_depth == null) root_depth = bg.depth;
            in_cpu = std.mem.startsWith(u8, bg.name, "cpu@");
        },
        .prop => |p| {
            const here = switch (where) {
                .root => p.depth == root_depth.? + 1,
                .cpu => in_cpu and p.depth == depth + 1,
            };
            if (here and std.mem.eql(u8, p.name, "model")) {
                const v = p.value;
                const s = if (v.len > 0 and v[v.len - 1] == 0) v[0 .. v.len - 1] else v;
                return if (s.len > 0) s else fallback;
            }
        },
        .end => {},
    };
    return fallback;
}

// The hart's virtual-memory scheme, read from the device tree (cpu node's
// `mmu-type`), for the ACPI RHCT MMU node. An OS needs it to set up paging.
// 0 = Sv39, 1 = Sv48, 2 = Sv57.
pub const mmu_type: u8 = if (has_dt) readMmuType() else 0;

fn readMmuType() u8 {
    @setEvalBranchQuota(8_000_000);
    var rd = conduit.dtree.Reader.initBuffer(@embedFile("soc_dtb")) catch return 0;
    var it = rd.nodeIterator();
    var in_cpu = false;
    while (it.next() catch return 0) |node| switch (node) {
        .begin => |bg| in_cpu = std.mem.startsWith(u8, bg.name, "cpu@"),
        .prop => |p| if (in_cpu and std.mem.eql(u8, p.name, "mmu-type")) {
            const v = p.value;
            if (std.mem.indexOf(u8, v, "sv57") != null) return 2;
            if (std.mem.indexOf(u8, v, "sv48") != null) return 1;
            return 0; // sv39
        },
        .end => {},
    };
    return 0;
}

/// The geometry of one cache, in bytes and sets.
pub const Cache = struct { size: u32, line: u32, sets: u32 };

/// The L1 caches of each hart, from the cpu node props of the Devicetree
/// specification. Every cpu node must give the same values.
pub const l1i: ?Cache = if (has_dt) cacheOf(@embedFile("soc_dtb"), "i-cache") else null;
pub const l1d: ?Cache = if (has_dt) cacheOf(@embedFile("soc_dtb"), "d-cache") else null;

fn cacheOf(comptime dtb: []const u8, comptime prefix: []const u8) ?Cache {
    return comptime cpuCache(dtb, prefix) catch @compileError(
        "the cpu nodes give different " ++ prefix ++ "-size, " ++ prefix ++ "-line-size or " ++ prefix ++ "-sets values",
    );
}

const CacheProps = struct { size: ?u32 = null, line: ?u32 = null, sets: ?u32 = null };

fn cacheFromProps(p: CacheProps) ?Cache {
    const size = p.size orelse return null;
    const line = p.line orelse return null;
    if (size == 0 or line == 0) return null;
    const sets = p.sets orelse return null;
    if (sets == 0) return null;
    return .{ .size = size, .line = line, .sets = sets };
}

/// The cache that `prefix` (`i-cache` or `d-cache`) names in each cpu node.
/// Null when the first cpu node does not give the size, the line size and the sets.
fn cpuCache(dtb: []const u8, prefix: []const u8) error{Mismatch}!?Cache {
    @setEvalBranchQuota(8_000_000);
    var rd = conduit.dtree.Reader.initBuffer(dtb) catch return null;
    var it = rd.nodeIterator();
    var cpu_depth: ?usize = null;
    var props: CacheProps = .{};
    var first: ?(?Cache) = null;
    while (it.next() catch return null) |node| switch (node) {
        .begin => |bg| {
            if (std.mem.startsWith(u8, bg.name, "cpu@")) {
                cpu_depth = bg.depth;
                props = .{};
            }
        },
        .prop => |p| if (cpu_depth) |d| if (p.depth == d + 1 and p.value.len == 4 and
            std.mem.startsWith(u8, p.name, prefix))
        {
            const value = std.mem.readInt(u32, p.value[0..4], .big);
            const rest = p.name[prefix.len..];
            if (std.mem.eql(u8, rest, "-size")) props.size = value;
            if (std.mem.eql(u8, rest, "-line-size")) props.line = value;
            if (std.mem.eql(u8, rest, "-sets")) props.sets = value;
        },
        .end => |e| if (cpu_depth) |d| if (e.depth == d) {
            cpu_depth = null;
            const cache = cacheFromProps(props);
            if (first) |f| {
                if (!std.meta.eql(f, cache)) return error.Mismatch;
            } else first = cache;
        },
    };
    return first orelse null;
}

// The QEMU fw-cfg MMIO base, read from the device tree (`qemu,fw-cfg-mmio`).
// Weir pulls the machine's own ACPI tables through it (see acpi/qemu.zig). It is
// not a conduit device class, so read it straight from the tree. Zero when no
// fw-cfg node is present (a real River SoC has none). The base is the node's
// reg address; QEMU's virt tree uses two address cells, so it is reg[0..8].
pub const fwcfg_base: usize = if (has_dt) readFwcfgBase() else 0;

fn readFwcfgBase() usize {
    @setEvalBranchQuota(8_000_000);
    var rd = conduit.dtree.Reader.initBuffer(@embedFile("soc_dtb")) catch return 0;
    var it = rd.nodeIterator();
    var in_fwcfg = false;
    while (it.next() catch return 0) |node| switch (node) {
        .begin => |bg| in_fwcfg = std.mem.startsWith(u8, bg.name, "fw-cfg@"),
        .prop => |p| if (in_fwcfg and std.mem.eql(u8, p.name, "reg") and p.value.len >= 8) {
            return @intCast(std.mem.readInt(u64, p.value[0..8], .big));
        },
        .end => {},
    };
    return 0;
}

// SD/MMC host, River's block device. Absent on creek. 0 means none.
pub const sdhci_base: usize = if (firstMmioId(.block, &sdhci_ids)) |r| @intCast(r.base) else 0;
// The host controller's input clock. The SD clock divider derives from it, so a
// wrong value clocks the card by the same ratio. 50 MHz is a guess for a tree
// that omits `clock-frequency`, not a property of any board here.
pub const sdhci_freq: u32 =
    if (firstClockHzId(.block, &sdhci_ids)) |hz| @intCast(hz) else 50_000_000;

// virtio-mmio transports from the device tree. A transport carries a block or
// other device; the class is read from its registers at boot, so storage.zig
// probes each for a block device. QEMU virt lays out 8; a real board may have 0.
// base+size+irq feed both the runtime probe and the generated DSDT (aml.zig).
pub const VirtioDev = struct { base: usize, size: usize, irq: u32 };
pub const virtio_count: usize = countMmioId(.block, &virtio_ids);
const virtio_devices_arr: [virtio_count]VirtioDev = blk: {
    @setEvalBranchQuota(4_000_000);
    var arr: [virtio_count]VirtioDev = undefined;
    var i: usize = 0;
    var it = conduit.discover.ofClass(devices, .block);
    while (it.next()) |m| if (hasId(m, &virtio_ids)) {
        if (m.mmio()) |r| {
            arr[i] = .{
                .base = @intCast(r.base),
                .size = @intCast(r.size),
                .irq = if (m.irq(0)) |q| q.number else 0,
            };
            i += 1;
        }
    };
    break :blk arr;
};
pub const virtio_devices: []const VirtioDev = &virtio_devices_arr;

// SPI masters that can carry an SD card in SPI mode. The device tree can
// declare more than one, so Weir bakes the full list and probes each at boot.
// One SPI IP exists today (Harbor). A new IP needs a new SoC matcher and a new
// SpiIp tag, and storage.zig gains an arm to bind it.
pub const SpiIp = enum { harbor };
// `dma` is set when the controller declares the `harbor,dma` capability in the
// device tree (or its ACPI _DSD). storage.zig passes it to the SD driver, which
// then uses the block DMA engine instead of the polled byte loop.
pub const SpiController = struct { base: usize, ip: SpiIp, dma: bool = false };

fn countMmio(class: conduit.Class) usize {
    @setEvalBranchQuota(4_000_000);
    var n: usize = 0;
    var it = conduit.discover.ofClass(devices, class);
    while (it.next()) |m| if (m.mmio()) |_| {
        n += 1;
    };
    return n;
}

/// Number of SPI masters in the device tree. Zero under QEMU (no SPI node).
pub const spi_count: usize = countMmio(.spi);

// The SPI masters, in device-tree order. Sized exactly to the tree, so an empty
// tree costs no storage. All Weir SoC `.spi` matches are Harbor today.
const spi_controllers_arr: [spi_count]SpiController = blk: {
    @setEvalBranchQuota(4_000_000);
    var arr: [spi_count]SpiController = undefined;
    var i: usize = 0;
    var it = conduit.discover.ofClass(devices, .spi);
    while (it.next()) |m| if (m.mmio()) |r| {
        arr[i] = .{ .base = @intCast(r.base), .ip = .harbor, .dma = m.hasFlag("harbor,dma") };
        i += 1;
    };
    break :blk arr;
};

/// Every SPI master, in device-tree order. A slice so callers index it with a
/// runtime value even when the tree declares none.
pub const spi_controllers: []const SpiController = &spi_controllers_arr;

// Native SD/MMC hosts (HarborSdioController). Like the SPI masters, the device
// tree can declare more than one, so Weir bakes the full list and probes each at
// boot. `freq` is the controller input clock, from the node's clock-frequency
// (the SD clock divider derives from it); it falls back to 50 MHz when the node
// omits it. Absent on creek. `sdhci_base`/`sdhci_freq` above stay as the first
// host, for callers that only want one.
/// The SD host properties come from its node: `bus-width` (4 when absent),
/// `cap-sd-highspeed` and `max-frequency` (0 when absent, no limit).
pub const SdhciController = struct {
    base: usize,
    freq: u32,
    bus_width: u32 = 4,
    high_speed: bool = false,
    max_hz: u32 = 0,
};

fn sdhciProps(base: u64) struct { bus_width: u32, high_speed: bool, max_hz: u32 } {
    const dtb = @embedFile("soc_dtb");
    for (sdhci_ids) |id| {
        for (0..dt_reg.count(dtb, id)) |i| {
            const reg = dt_reg.nth(dtb, id, i) orelse continue;
            if (reg.base != base) continue;
            return .{
                .bus_width = dt_reg.nthPropU32(dtb, id, i, "bus-width") orelse 4,
                .high_speed = dt_reg.nthHasProp(dtb, id, i, "cap-sd-highspeed"),
                .max_hz = dt_reg.nthPropU32(dtb, id, i, "max-frequency") orelse 0,
            };
        }
    }
    return .{ .bus_width = 4, .high_speed = false, .max_hz = 0 };
}

/// Number of native SD/MMC hosts in the device tree.
pub const sdhci_count: usize = countMmioId(.block, &sdhci_ids);

const sdhci_controllers_arr: [sdhci_count]SdhciController = blk: {
    @setEvalBranchQuota(4_000_000);
    var arr: [sdhci_count]SdhciController = undefined;
    var i: usize = 0;
    var it = conduit.discover.ofClass(devices, .block);
    while (it.next()) |m| if (hasId(m, &sdhci_ids)) {
        if (m.mmio()) |r| {
            arr[i] = .{
                .base = @intCast(r.base),
                .freq = if (m.clock()) |c|
                    (if (c.freq_hz) |hz| @as(u32, @intCast(hz)) else 50_000_000)
                else
                    50_000_000,
                .bus_width = sdhciProps(r.base).bus_width,
                .high_speed = sdhciProps(r.base).high_speed,
                .max_hz = sdhciProps(r.base).max_hz,
            };
            i += 1;
        }
    };
    break :blk arr;
};

/// Every native SD/MMC host, in device-tree order.
pub const sdhci_controllers: []const SdhciController = &sdhci_controllers_arr;

// These run on the host through `zig build test`, over the same embedded tree
// and the same comptime path the firmware uses.

test "the embedded device tree supplies the architectural timebase" {
    // Regression: the CLINT node carries no `clock-frequency`, so the timebase
    // used to be looked up on the timer device class, find nothing, and fall
    // silently to the QEMU-virt default. Every UEFI Stall then ran short and the
    // ACPI RHCT reported the wrong rate. A tree Weir is built against must
    // declare the timebase, and Weir must read it.
    if (!has_dt) return error.SkipZigTest;
    try std.testing.expect(timebase_known);
    try std.testing.expect(timebase_hz > 0);
}

test "with no platform description the timebase is the QEMU virt rate, and says so" {
    if (has_dt) return error.SkipZigTest;
    try std.testing.expect(!timebase_known);
    try std.testing.expectEqual(@as(u64, 10_000_000), timebase_hz);
}

test "a native SD host declares its own input clock" {
    // Same shape as the timebase defect: a missing `clock-frequency` silently
    // becomes 50 MHz, and the SD clock divider is then wrong by that ratio.
    if (sdhci_count == 0) return error.SkipZigTest;
    const declared = firstClockHzId(.block, &sdhci_ids) orelse return error.SdHostHasNoClock;
    try std.testing.expectEqual(declared, @as(u64, sdhci_freq));
}

test "the uart divisor counts 16 clocks for each bit" {
    const step = 16 * @as(u64, 115200);
    const want = (uart_clock + step / 2) / step;
    if (want == 0 or want > 0xffff) return error.SkipZigTest;
    try std.testing.expectEqual(@as(?u16, @intCast(want)), uartDivisor(115200));
    try std.testing.expectEqual(@as(?u16, null), uartDivisor(0));
    try std.testing.expectEqual(@as(?u16, null), uartDivisor(std.math.maxInt(u32)));
}

test "the uart clock comes from the uart node, not from a default" {
    // `uart_clock` uses the device-class clock lookup that the timebase must
    // not use. That is correct here: the rate belongs to the UART, and the
    // ns16550a node declares it.
    if (!has_dt or !uart_present) return error.SkipZigTest;
    try std.testing.expect(firstClockHz(.uart) != null);
    try std.testing.expectEqual(firstClockHz(.uart).?, @as(u64, uart_clock));
}

/// The training window of a Harbor DDR3 controller. Null when the build has none.
pub const ddr3_training: ?Ddr3Training = if (has_dt) ddr3TrainingFrom(@embedFile("soc_dtb")) else null;

pub const Ddr3Training = struct {
    base: usize,
    lanes: u32,
    ranks: u32,
};

fn ddr3TrainingFrom(dtb: []const u8) ?Ddr3Training {
    @setEvalBranchQuota(4_000_000);
    const id = "harbor,ddr3-sdram";
    const base = dt_reg.propU32(dtb, id, "harbor,training-base") orelse return null;
    return .{
        .base = base,
        .lanes = (dt_reg.propU32(dtb, id, "data-width") orelse 16) / 8,
        .ranks = dt_reg.propU32(dtb, id, "harbor,sdram-ranks") orelse 1,
    };
}

/// The spd_info block of a Harbor DDR3 controller that reads the SPD of its
/// module. Null when the build has none.
pub const spd_info_base: ?usize = if (!has_dt) null else blk: {
    @setEvalBranchQuota(4_000_000);
    const base = dt_reg.propU32(@embedFile("soc_dtb"), "harbor,ddr3-sdram", "harbor,spd-info-base") orelse break :blk null;
    break :blk base;
};

/// The base of the `river,ctrl-proto` device. Null when the build has none.
pub const rcp_base: ?usize = if (!has_dt) null else blk: {
    @setEvalBranchQuota(4_000_000);
    const r = dt_reg.first(@embedFile("soc_dtb"), "river,ctrl-proto") orelse break :blk null;
    break :blk @intCast(r.base);
};

/// The host mailbox of a Tenstorrent Blackhole X280 tile, and the loader that a
/// stopped hart jumps to.
pub const Mailbox = struct { base: usize, loader: usize };

const mailbox_id = "tenstorrent,blackhole-mailbox";

const MailboxNode = struct { base: usize, loader: ?usize };

/// A node with no loader gives a null `loader`. An error value would put its
/// name in the firmware.
fn mailboxFrom(dtb: []const u8) ?MailboxNode {
    const r = dt_reg.first(dtb, mailbox_id) orelse return null;
    const base: usize = @intCast(r.base);
    const high = dt_reg.propCell(dtb, mailbox_id, "tenstorrent,loader", 0) orelse return .{ .base = base, .loader = null };
    const low = dt_reg.propCell(dtb, mailbox_id, "tenstorrent,loader", 1) orelse return .{ .base = base, .loader = null };
    return .{ .base = base, .loader = @intCast(@as(u64, high) << 32 | low) };
}

/// Null when the tree has no mailbox node.
pub const mailbox: ?Mailbox = if (has_dt) blk: {
    @setEvalBranchQuota(8_000_000);
    const node = mailboxFrom(@embedFile("soc_dtb")) orelse break :blk null;
    break :blk .{
        .base = node.base,
        .loader = node.loader orelse
            @compileError("the " ++ mailbox_id ++ " node has no tenstorrent,loader of two cells"),
    };
} else null;

/// The tree has a 16550 UART. False when no tree is embedded.
pub const uart_present: bool = firstMmio(.uart) != null;

/// The ACPI tables have an SPCR. With no tree, Weir uses the default UART.
pub const spcr: bool = !has_dt or uart_present;

/// A child of /reserved-memory. Weir keeps its layout, its page pool and its
/// memory map out of it.
pub const Reserved = struct { base: usize, size: usize };

// The display code places a framebuffer that `memory-region` names.
fn isFramebuffer(r: dt_reg.Region) bool {
    for (displays_arr) |d| {
        if (d.fixed) |f| if (f.base == r.base) return true;
    }
    return false;
}

fn reservedKept(comptime dtb: []const u8) usize {
    @setEvalBranchQuota(16_000_000);
    var n: usize = 0;
    for (0..dt_reg.reservedCount(dtb)) |i| {
        const r = dt_reg.reservedNth(dtb, i) orelse
            @compileError("a /reserved-memory node in the device tree has a reg that does not decode");
        if (dt_reg.reservedTuples(dtb, i).? > 1)
            @compileError("a /reserved-memory node in the device tree has more than one reg entry");
        if (!isFramebuffer(r)) n += 1;
    }
    return n;
}

fn reservedList(comptime dtb: []const u8, comptime n: usize) [n]Reserved {
    @setEvalBranchQuota(16_000_000);
    var out: [n]Reserved = undefined;
    var i: usize = 0;
    for (0..dt_reg.reservedCount(dtb)) |child| {
        const r = dt_reg.reservedNth(dtb, child).?;
        if (isFramebuffer(r)) continue;
        out[i] = .{ .base = @intCast(r.base), .size = @intCast(r.size) };
        i += 1;
    }
    return out;
}

const reserved_len: usize = if (has_dt) reservedKept(@embedFile("soc_dtb")) else 0;
const reserved_arr: [reserved_len]Reserved = if (has_dt) reservedList(@embedFile("soc_dtb"), reserved_len) else .{};

/// Every child of /reserved-memory but the display framebuffers, in tree order.
pub const reserved: []const Reserved = &reserved_arr;

/// The status words of a Harbor DDR3 controller. Null when the build has none.
pub const ddr3_status: ?dt_reg.Region = if (!has_dt) null else blk: {
    @setEvalBranchQuota(4_000_000);
    break :blk dt_reg.first(@embedFile("soc_dtb"), "harbor,ddr3-status");
};

/// The tree has on-chip SRAM, where the FSBL keeps its state.
pub const sram_present: bool = has_dt and blk: {
    @setEvalBranchQuota(4_000_000);
    break :blk dt_reg.first(@embedFile("soc_dtb"), "mmio-sram") != null;
};

test "the pci host reader tests run with the soc tests" {
    _ = pci_dt;
}

fn mailboxTree(gpa: std.mem.Allocator, loader: bool) ![]u8 {
    var b = conduit.dtree.Builder.init(gpa);
    defer b.deinit();
    try b.beginNode("");
    try b.propU32("#address-cells", 2);
    try b.propU32("#size-cells", 2);
    try b.beginNode("mailbox@3f100000");
    try b.propString("compatible", mailbox_id);
    try b.propCells("reg", &.{ 0, 0x3f100000, 0, 0x100000 });
    if (loader) try b.propCells("tenstorrent,loader", &.{ 0x4000, 0x3f000000 });
    try b.endNode();
    try b.endNode();
    return b.finish();
}

test "the mailbox node gives the mailbox base and the loader" {
    const dtb = try mailboxTree(std.testing.allocator, true);
    defer std.testing.allocator.free(dtb);
    try std.testing.expectEqual(@as(?MailboxNode, .{ .base = 0x3f10_0000, .loader = 0x4000_3f00_0000 }), mailboxFrom(dtb));
}

test "a mailbox node with no loader has a null loader" {
    const dtb = try mailboxTree(std.testing.allocator, false);
    defer std.testing.allocator.free(dtb);
    try std.testing.expectEqual(@as(?usize, null), mailboxFrom(dtb).?.loader);
}

test "a tree with no mailbox node has no mailbox" {
    const dtb = try cacheTree(std.testing.allocator, 16384, true);
    defer std.testing.allocator.free(dtb);
    try std.testing.expectEqual(@as(?MailboxNode, null), mailboxFrom(dtb));
}

test "the loader of the mailbox is in a reserved range" {
    const m = mailbox orelse return error.SkipZigTest;
    for (reserved) |r| {
        if (r.base <= m.loader and m.loader < r.base + r.size) return;
    }
    return error.LoaderNotReserved;
}

test "the store bus error gate counts the cpu nodes with a property" {
    if (!has_dt) return error.SkipZigTest;
    const dtb = @embedFile("soc_dtb");
    try std.testing.expectEqual(hart_count, comptime cpusWith(dtb, "riscv,isa"));
    try std.testing.expectEqual(@as(usize, 0), comptime cpusWith(dtb, "lilith,no-such-property"));
}

fn cacheTree(gpa: std.mem.Allocator, second_d_size: ?u32, sets: bool) ![]u8 {
    var b = conduit.dtree.Builder.init(gpa);
    defer b.deinit();
    try b.beginNode("");
    try b.beginNode("cpus");
    for (0..2) |i| {
        try b.beginNode(if (i == 0) "cpu@0" else "cpu@1");
        try b.propU32("reg", @intCast(i));
        try b.propU32("i-cache-size", 32768);
        try b.propU32("i-cache-line-size", 32);
        if (sets) try b.propU32("i-cache-sets", 512);
        const d_size = if (i == 1) second_d_size else 16384;
        if (d_size) |s| try b.propU32("d-cache-size", s);
        try b.propU32("d-cache-line-size", 64);
        try b.propU32("d-cache-sets", 256);
        try b.beginNode("interrupt-controller");
        try b.propU32("i-cache-size", 1);
        try b.endNode();
        try b.endNode();
    }
    try b.endNode();
    try b.endNode();
    return b.finish();
}

test "the l1 caches come from the cache props of the cpu nodes" {
    const dtb = try cacheTree(std.testing.allocator, 16384, true);
    defer std.testing.allocator.free(dtb);
    try std.testing.expectEqual(@as(?Cache, .{ .size = 32768, .line = 32, .sets = 512 }), try cpuCache(dtb, "i-cache"));
    // d-cache-sets of 256 with 64 byte lines gives one way.
    try std.testing.expectEqual(@as(?Cache, .{ .size = 16384, .line = 64, .sets = 256 }), try cpuCache(dtb, "d-cache"));
}

test "cpu nodes that give different cache values are an error" {
    const dtb = try cacheTree(std.testing.allocator, 8192, false);
    defer std.testing.allocator.free(dtb);
    try std.testing.expectError(error.Mismatch, cpuCache(dtb, "d-cache"));
    const missing = try cacheTree(std.testing.allocator, null, false);
    defer std.testing.allocator.free(missing);
    try std.testing.expectError(error.Mismatch, cpuCache(missing, "d-cache"));
}

test "a cache with no size or no line size is not set" {
    try std.testing.expectEqual(@as(?Cache, null), cacheFromProps(.{ .line = 32 }));
    try std.testing.expectEqual(@as(?Cache, null), cacheFromProps(.{ .size = 32768 }));
    try std.testing.expectEqual(@as(?Cache, null), cacheFromProps(.{ .size = 0, .line = 32 }));
    try std.testing.expectEqual(@as(?Cache, null), cacheFromProps(.{ .size = 32768, .line = 0 }));
    try std.testing.expectEqual(@as(?Cache, null), try cpuCache(&.{}, "i-cache"));
}

test "a cache with no sets prop is not set" {
    try std.testing.expectEqual(@as(?Cache, null), cacheFromProps(.{ .size = 32768, .line = 32 }));
    try std.testing.expectEqual(@as(?Cache, null), cacheFromProps(.{ .size = 32768, .line = 32, .sets = 0 }));
    const dtb = try cacheTree(std.testing.allocator, 16384, false);
    defer std.testing.allocator.free(dtb);
    try std.testing.expectEqual(@as(?Cache, null), try cpuCache(dtb, "i-cache"));
    try std.testing.expect(try cpuCache(dtb, "d-cache") != null);
}

test "a tree with no UART node gets no SPCR" {
    if (!has_dt or uart_present) return error.SkipZigTest;
    try std.testing.expect(!spcr);
}

test "a tree with a UART node gets an SPCR" {
    if (!has_dt or !uart_present) return error.SkipZigTest;
    try std.testing.expect(spcr);
}
