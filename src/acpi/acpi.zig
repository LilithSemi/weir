//! ACPI table construction. The platform supplies the DSDT (raw AML) through
//! `-Daml`. Weir wraps it in the minimum HW-reduced RISC-V table set
//! (RSDP -> XSDT -> FADT, with FADT.X_DSDT pointing at the AML in place).
//! almanac's Builder lays the tables into the ACPI-reclaim pool and stamps every
//! checksum. The tables MUST sit in that pool (see mem.zig / qemu.zig): the EFI
//! memory map marks it EfiACPIReclaimMemory, so the OS maps and reads the tables.
//! Tables left in reserved firmware memory fault the OS's ACPI table setup
//! (Linux acpi_tb_init_table_descriptor) while it reads each table header.

const std = @import("std");
const almanac = @import("conduit").almanac;
const console = @import("../console/console.zig");
const soc = @import("soc");
const board = @import("../board.zig");
const cppc = @import("../sbi/cppc.zig");
const qemu = @import("qemu.zig");
const aml = @import("aml.zig");
const madt = @import("madt.zig");
const tables = @import("tables.zig");
const structs = @import("structs.zig");
const conduit = @import("conduit");
const early_display = @import("../display/early.zig");
const measure = @import("../measure/measure.zig");

/// Build the table set referencing `dsdt` (raw AML) and report a summary. No
/// paging here, so virtual == physical and the pool base is a plain address.
pub fn setup(dsdt: ?[]const u8) void {
    build(dsdt) catch {
        console.err.writeAll("[acpi] table construction failed (buffer too small)\n") catch {};
    };
}

// The PLIC's ACPI identity. One PLIC exists on every River SoC today, so it is
// PLIC 0 and it owns the global system interrupts from 0 up. `plic_gsi_base`
// must equal the `_GSB` the DSDT gives the same PLIC (see buildDsdt below): an
// OS matches the two to attach the MADT record to the DSDT device, and without
// a match it never probes the PLIC at all.
const plic_id: u8 = 0;
const plic_gsi_base: u32 = 0;

// Highest priority the Harbor PLIC accepts. It has 3 priority bits, and the
// device tree has no property for it, so it is stated here.
const plic_max_priority: u16 = 7;

// The PLIC's hardware ID, the same string as the DSDT device's _HID. The field
// is informational and no OS driver reads it, but a value is more use than zero
// to anyone dumping the table.
const plic_hw_id = "RSCV0001".*;

// The contexts the PLIC declares, in the layout the MADT builder wants.
const plic_contexts_arr: [soc.plic_contexts.len]madt.Context = blk: {
    var arr: [soc.plic_contexts.len]madt.Context = undefined;
    for (soc.plic_contexts, 0..) |c, i| arr[i] = .{ .hart_id = c.hart_id, .cause = c.cause };
    break :blk arr;
};

// The AIA of the tree, when it has a supervisor IMSIC. The MADT then has the
// IMSIC and APLIC records and no PLIC record.
const madt_aia: ?madt.Aia = blk: {
    if (soc.aia == null) break :blk null;
    const info = &soc.aia.?;
    const s = info.supervisorImsic() orelse break :blk null;
    const aplic = info.supervisorAplic() catch |e|
        @compileError("the supervisor APLIC of the tree: " ++ @errorName(e));
    break :blk .{
        .imsic = .{
            .base = s.base,
            .num_ids = @intCast(s.num_ids),
            .num_guest_ids = @intCast(s.num_guest_ids),
            .guest_index_bits = @intCast(s.guest_index_bits),
            .hart_index_bits = @intCast(s.hartIndexBits()),
            .group_index_shift = @intCast(s.group_index_shift),
        },
        .aplic = if (aplic) |a| .{
            .num_sources = @intCast(a.num_sources),
            .base = a.base,
            .size = @intCast(a.size),
        } else null,
    };
};

const madt_controller: madt.Controller = if (madt_aia) |a| .{ .aia = a } else .{ .plic = .{
    .id = plic_id,
    .hw_id = plic_hw_id,
    .num_irqs = @intCast(soc.plic_ndev),
    .max_priority = plic_max_priority,
    .size = @intCast(soc.plic_size),
    .base = soc.plic_base,
    .gsi_base = plic_gsi_base,
} };

fn imsicIndex(comptime hart: u64) u32 {
    if (madt_aia == null) return 0;
    const info = &soc.aia.?;
    return info.hartIndex(info.supervisorImsic().?, hart) orelse @compileError(std.fmt.comptimePrint(
        "hart {d} is not in the interrupts-extended of the supervisor IMSIC",
        .{hart},
    ));
}

// One RINTC per hart, each naming the PLIC context that drives that hart's
// supervisor external interrupt. On an AIA tree the RINTC instead gives the
// supervisor IMSIC file of the hart, and names no PLIC context. Weir owns the
// machine context, so it is never named here. Both the hart list and the context list come from the device
// tree, so they describe the interrupt wiring the SoC really has.
const madt_harts: [soc.hart_count]madt.Hart = blk: {
    var arr: [soc.hart_count]madt.Hart = undefined;
    for (soc.harts, 0..) |hart, i| arr[i] = .{
        .hart_id = hart,
        .uid = @intCast(i),
        .context = madt.supervisorContext(&plic_contexts_arr, hart),
        .imsic_index = imsicIndex(hart),
    };
    break :blk arr;
};

// The RHCT hart nodes use the same UIDs as the RINTCs, so the OS finds the
// ISA of each hart.
const rhct_uids: [soc.hart_count]u32 = blk: {
    var arr: [soc.hart_count]u32 = undefined;
    for (madt_harts, 0..) |h, i| arr[i] = h.uid;
    break :blk arr;
};

const cppc_values = cppc.fromClock(if (board.info.cpu) |c| c.clock_hz else 0, soc.timebase_hz);

var madt_buf: [madt.bodyLen(soc.hart_count, madt_controller)]u8 = undefined;

fn madtBody() []const u8 {
    return madt.build(&madt_buf, &madt_harts, madt_controller);
}

// Backing storage for the translated device list, filled from soc.devices and
// consumed by buildScope within the same call. Module-level to keep it off the
// stack. The DSDT AML body lands in dsdt_body.
const max_dsdt_devs = 24;
var dsdt_devs: [max_dsdt_devs]aml.Device = undefined;
var dsdt_mem: [max_dsdt_devs][4]aml.MemRegion = undefined;
var dsdt_irqs: [max_dsdt_devs][8]u32 = undefined;
// The most _DSD properties of one device: a UART has a clock, a register
// shift and a register width.
const max_props = 3;
var dsdt_props: [max_dsdt_devs][max_props]aml.Prop = undefined;
var dsdt_body: [8192]u8 = undefined;

fn digit(v: usize) u8 {
    return '0' + @as(u8, @intCast(v % 10));
}

/// The native RISC-V ACPI HID for an interrupt controller, from its compatible.
/// The kernel binds these directly and registers an irqchip, so device GSIs map.
fn intcHid(m: *const conduit.Match) []const u8 {
    for (m.ids.slice()) |id| {
        if (std.mem.indexOf(u8, id, "aplic") != null) return "RSCV0002"; // APLIC
    }
    return "RSCV0001"; // PLIC
}

/// Add a clock-frequency property from the node's clock, if it has one.
fn addClock(m: *const conduit.Match, props: *[max_props]aml.Prop, pi: *usize) void {
    if (m.clock()) |c| if (c.freq_hz) |hz| {
        props[pi.*] = .{ .key = "clock-frequency", .value = .{ .int = hz } };
        pi.* += 1;
    };
}

/// Add every interrupt (GSI) the node declares to its _CRS.
fn addIrqs(m: *const conduit.Match, irqs: *[8]u32) usize {
    var qi: usize = 0;
    while (qi < irqs.len) : (qi += 1) {
        const q = m.irq(qi) orelse break;
        irqs[qi] = q.number;
    }
    return qi;
}

/// An IMSIC, and an AIA node that the OS must not see, get no DSDT device.
fn dsdtHides(m: *const conduit.Match) bool {
    const info = soc.aia orelse return false;
    const r = m.mmio() orelse return false;
    return info.dsdtHides(@intCast(r.base));
}

/// Translate the device tree into the DSDT AML body when the platform supplies
/// none. Well-known RISC-V devices use their native ACPI HID so the kernel binds
/// them directly: the interrupt controller (RSCV0001 PLIC / RSCV0002 APLIC, with
/// a _GSB, which registers the irqchip) and the 16550 UART (RSCV0003). Every
/// other node becomes a PRP0001 device whose driver matches the _DSD "compatible"
/// property, the device-tree bridge. conduit already resolved each node's
/// resources and compatible ids (soc.devices).
fn buildDsdt() []u8 {
    var n: usize = 0;
    for ([_]conduit.Class{ .intc, .uart, .block }) |class| {
        var it = conduit.discover.ofClass(soc.devices, class);
        while (it.next()) |m| {
            if (dsdtHides(m)) continue;
            if (n >= max_dsdt_devs) break;

            var mi: usize = 0;
            while (mi < dsdt_mem[n].len) : (mi += 1) {
                const r = m.mmioAt(mi) orelse break;
                dsdt_mem[n][mi] = .{ .base = @intCast(r.base), .size = @intCast(r.size) };
            }

            var qi: usize = 0;
            var pi: usize = 0;
            var hid: []const u8 = "PRP0001";
            var gsb: ?u32 = null;
            switch (class) {
                // The interrupt controller: source of interrupts, no _DSD. Its
                // native HID + _GSB is what registers the irqchip.
                .intc => {
                    hid = intcHid(m);
                    gsb = plic_gsi_base;
                },
                // The 16550 UART: the kernel's RISC-V 8250 ACPI driver binds
                // RSCV0003 and reads the baud clock from _DSD. (PRP0001/of_serial
                // does not bind it.)
                .uart => {
                    hid = "RSCV0003";
                    qi = addIrqs(m, &dsdt_irqs[n]);
                    addClock(m, &dsdt_props[n], &pi);
                    if (m.mmio()) |r| if (r.base == soc.uart_base and soc.uart_io_width != 1) {
                        dsdt_props[n][pi] = .{ .key = "reg-shift", .value = .{ .int = soc.uart_reg_shift } };
                        dsdt_props[n][pi + 1] = .{ .key = "reg-io-width", .value = .{ .int = soc.uart_io_width } };
                        pi += 2;
                    };
                },
                // Everything else: the PRP0001 device-tree bridge.
                else => {
                    qi = addIrqs(m, &dsdt_irqs[n]);
                    dsdt_props[n][pi] = .{ .key = "compatible", .value = .{ .strs = m.ids.slice() } };
                    pi += 1;
                    addClock(m, &dsdt_props[n], &pi);
                },
            }

            dsdt_devs[n] = .{
                .name = .{ 'D', digit(n / 100), digit(n / 10), digit(n) },
                .uid = @intCast(n),
                .hid = hid,
                .gsb = gsb,
                .mem = dsdt_mem[n][0..mi],
                .irqs = dsdt_irqs[n][0..qi],
                .props = dsdt_props[n][0..pi],
            };
            n += 1;
        }
    }
    return aml.buildScope(&dsdt_body, dsdt_devs[0..n], cppcCpus());
}

fn cppcCpus() ?aml.Cpus {
    const v = cppc_values orelse return null;
    return .{
        .uids = &rhct_uids,
        .values = .{ .perf = v.perf, .reference_perf = v.reference_perf, .freq_mhz = v.freq_mhz },
    };
}

var cppc_ssdt_body: [128 + soc.hart_count * 128]u8 = undefined;

// The provided AML has the processor devices but no `_CPC`. An SSDT adds
// `_OSC` and the `_CPC` of each processor.
fn cppcSsdt(b: *almanac.Builder) !?u64 {
    const cpus = cppcCpus() orelse return null;
    const phys = try b.addTable("SSDT", aml.buildCppcScope(&cppc_ssdt_body, cpus), 2);
    console.out.print("[acpi] SSDT @ {x} (cppc)\n", .{phys}) catch {};
    return phys;
}

fn build(dsdt: ?[]const u8) !void {
    // Lay the tables into the ACPI-reclaim pool, not a static buffer, so the OS
    // maps and reads them. See the file header.
    const pool: [*]u8 = @ptrFromInt(qemu.POOL_BASE);
    const buf = pool[0..qemu.POOL_SIZE];
    const base = qemu.POOL_BASE;
    var b = almanac.Builder.init(buf, base);
    b.oem_id = "LILSMI".*;
    b.oem_table_id = "WEIR    ".*;
    b.creator_id = "WEIR".*;

    // Copy the provided AML (DSDT) into the pool and point X_DSDT at the copy.
    // The embedded blob lives in reserved firmware rodata, which the OS cannot
    // map for ACPI; the pool is EfiACPIReclaimMemory.
    //
    // ACPICA (acpi_tb_parse_fadt) always installs the DSDT the FADT names and
    // reads its header, so the FADT must point at a real, backed table. With no
    // AML, translate the device tree into the DSDT: without device objects the OS
    // enumerates nothing (pnp: found 0 devices), so console=ttyS0 points at a tty
    // that never registers and the disks never appear.
    const dsdt_phys: u64 = if (dsdt) |d| try b.addRaw(d) else try b.addTable("DSDT", buildDsdt(), 2);

    // ACPI 6.6 (revision 6, minor version 6). It is the first revision that
    // defines the RISC-V RINTC and PLIC structures the MADT below carries, so
    // an older claimed revision would not describe the table Weir writes.
    const fadt_phys = try b.fadt(.{
        .dsdt_phys = dsdt_phys,
        .hw_reduced = true,
        .minor_version = 6,
    });
    // The provided AML is only the DSDT, so build the tables an OS needs to run
    // in ACPI mode: MADT (harts + PLIC), RHCT (hart ISA/timebase), and SPCR (the
    // console). Without these an OS that sees the RSDP finds no CPUs and hangs.
    const madt_phys = try b.addTable("APIC", madtBody(), madt.revision);
    var rhct_buf: [512 + soc.hart_count * @sizeOf(structs.RhctHartInfo)]u8 = undefined;
    const rhct = tables.rhct(&rhct_buf, soc.timebase_hz, soc.cpu_isa, soc.mmu_type, &rhct_uids);
    const rhct_phys = try b.addTable("RHCT", rhct, 1);
    var pptt_buf: [tables.ppttLen(soc.hart_count, 2)]u8 = undefined;
    const pptt = tables.pptt(&pptt_buf, &rhct_uids, toTablesCache(soc.l1i), toTablesCache(soc.l1d));
    const pptt_phys = try b.addTable("PPTT", pptt, 3);
    const spcr_phys: u64 = if (soc.spcr) blk: {
        const spcr = tables.spcr(soc.uart_base, soc.uart_io_width);
        break :blk try b.addTable("SPCR", std.mem.asBytes(&spcr), 2);
    } else 0;
    // With no SPCR, the next table takes its entry.
    var entries = [_]u64{ fadt_phys, madt_phys, rhct_phys, pptt_phys, spcr_phys, 0, 0, 0, 0, 0 };
    var count: usize = if (soc.spcr) 5 else 4;
    if (dsdt != null) if (try cppcSsdt(&b)) |phys| {
        entries[count] = phys;
        count += 1;
    };
    if (try pciHost(&b)) |pci_phys| {
        entries[count..][0..2].* = pci_phys;
        count += 2;
    }
    // The log comes before the splash, so the BMP cannot take its pool space.
    if (ccelTable(&b)) |ccel_phys| {
        entries[count] = ccel_phys;
        count += 1;
    }
    if (bootGraphics(&b)) |bgrt_phys| {
        entries[count] = bgrt_phys;
        count += 1;
    }
    const xsdt_phys = try b.xsdt(entries[0..count]);
    const rsdp_phys = try b.rsdp(xsdt_phys);
    // Publish through the shared RSDP accessor, the same one the UEFI config
    // table reads, so the OS finds these tables.
    qemu.setRsdp(@intCast(rsdp_phys));

    console.out.print("[acpi] RSDP @ {x}\n", .{rsdp_phys}) catch {};
    console.out.print("[acpi] XSDT @ {x}\n", .{xsdt_phys}) catch {};
    console.out.print("[acpi] FADT @ {x}\n", .{fadt_phys}) catch {};
    reportMadt(madt_phys);
    console.out.print("[acpi] RHCT @ {x}\n", .{rhct_phys}) catch {};
    console.out.print("[acpi] PPTT @ {x}, {d} byte(s)\n", .{ pptt_phys, pptt.len }) catch {};
    if (soc.spcr) {
        console.out.print("[acpi] SPCR @ {x}: 16550 @ {x}\n", .{ spcr_phys, soc.uart_base }) catch {};
    }

    if (dsdt) |d| {
        // The AML blob is itself an SDT: signature[4], length at offset 4.
        const sig = d[0..4];
        const len = std.mem.readInt(u32, d[4..8], .little);
        console.out.print(
            "[acpi] DSDT @ {x}: '{s}', {d} bytes (provided AML)\n",
            .{ dsdt_phys, sig, len },
        ) catch {};
    } else {
        console.out.print(
            "[acpi] no AML provided. DSDT @ {x} translated from the device tree\n",
            .{dsdt_phys},
        ) catch {};
    }

    reportChecksums(rsdp_phys, xsdt_phys, fadt_phys);
}

fn reportMadt(phys: u64) void {
    switch (madt_controller) {
        .plic => |p| console.out.print(
            "[acpi] MADT @ {x}: {d} hart(s), PLIC @ {x}, {d} sources, GSI base {d}, S-context {?d}\n",
            .{ phys, madt_harts.len, p.base, p.num_irqs, p.gsi_base, madt_harts[0].context },
        ) catch {},
        .aia => |a| if (a.aplic) |ap| console.out.print(
            "[acpi] MADT @ {x}: {d} hart(s), IMSIC @ {x}, APLIC @ {x}, {d} sources, GSI base {d}\n",
            .{ phys, madt_harts.len, a.imsic.base, ap.base, ap.num_sources, ap.gsi_base },
        ) catch {} else console.out.print(
            "[acpi] MADT @ {x}: {d} hart(s), IMSIC @ {x}, no APLIC\n",
            .{ phys, madt_harts.len, a.imsic.base },
        ) catch {},
    }
}

fn toTablesCache(cache: ?soc.Cache) ?tables.Cache {
    const c = cache orelse return null;
    return .{ .size = c.size, .line = c.line, .sets = c.sets };
}

var pci_ssdt_body: [512]u8 = undefined;

// The MCFG and an SSDT with the host bridge, when the device tree has one.
// Returns the addresses of both tables.
fn pciHost(b: *almanac.Builder) !?[2]u64 {
    const host = soc.pci_host orelse return null;
    // Each bus takes 1 MiB of ECAM space.
    comptime if ((@as(u64, host.bus_end) + 1) << 20 > host.ecam_size) {
        @compileError("the bus range of the pci host is larger than its ECAM region");
    };
    comptime for (.{ host.windows.mem, host.windows.pref }) |window| {
        if (window) |w| if (@as(u128, w.bus) + w.size > 1 << 64) {
            @compileError("a window of the pci host passes the end of the 64 bit bus address space");
        };
    };
    const compat = [_][]const u8{"harbor,msi"};
    const msi: ?aml.Device = if (host.msi) |m| .{
        .name = "MSI0".*,
        .uid = 0,
        .mem = &.{.{ .base = @intCast(m.base), .size = @intCast(m.size) }},
        .irqs = m.irqs[0..m.irq_count],
        .props = &.{.{ .key = "compatible", .value = .{ .strs = &compat } }},
    } else null;
    const ssdt = aml.buildPciScope(&pci_ssdt_body, .{
        .bus_end = host.bus_end,
        .mem = amlWindow(host.windows.mem),
        .pref = amlWindow(host.windows.pref),
        .msi = msi,
    });
    const mcfg = tables.mcfg(host.ecam_base, host.bus_end);
    const mcfg_phys = try b.addTable("MCFG", std.mem.asBytes(&mcfg), 1);
    const ssdt_phys = try b.addTable("SSDT", ssdt, 2);
    console.out.print("[acpi] MCFG @ {x}, SSDT @ {x} (pci host)\n", .{ mcfg_phys, ssdt_phys }) catch {};
    return .{ mcfg_phys, ssdt_phys };
}

fn amlWindow(window: ?soc.pci_scan.Window) ?aml.Window {
    const w = window orelse return null;
    return .{ .min = w.bus, .len = w.size, .tra = w.cpu -% w.bus };
}

// The BGRT names the splash, so the OS can keep it on the screen while it
// starts. The BMP goes to the ACPI pool, which the OS maps and keeps until it
// has read the tables.
fn bootGraphics(b: *almanac.Builder) ?u64 {
    const offset = early_display.shownSplash() orelse return null;
    const image_phys = b.addRaw(early_display.splashFile()) catch {
        console.out.writeAll("[acpi] no BGRT, the splash does not fit in the ACPI pool\n") catch {};
        return null;
    };
    const body = tables.bgrt(image_phys, offset.x, offset.y);
    const table_phys = b.addTable("BGRT", std.mem.asBytes(&body), 1) catch return null;
    console.out.print("[acpi] BGRT @ {x}, image @ {x}\n", .{ table_phys, image_phys }) catch {};
    return table_phys;
}

// The CC event log and the final events table sit in the ACPI pool, so the OS
// can read them after ExitBootServices.
var ccel_log: [16384]u8 = @splat(0);
var ccel_final: [4096]u8 = @splat(0);

fn ccelTable(b: *almanac.Builder) ?u64 {
    if (measure.backend != .albion) return null;
    const log_phys = b.addRaw(&ccel_log) catch return null;
    const final_phys = b.addRaw(&ccel_final) catch return null;
    const body = tables.ccel(log_phys, ccel_log.len);
    const phys = b.addTable("CCEL", std.mem.asBytes(&body), 1) catch return null;
    measure.setLogArea(@intCast(log_phys), ccel_log.len);
    measure.setFinalArea(@intCast(final_phys), ccel_final.len);
    console.out.print("[acpi] CCEL @ {x}, log @ {x} ({d} bytes)\n", .{ phys, log_phys, ccel_log.len }) catch {};
    return phys;
}

fn reportChecksums(rsdp_phys: u64, xsdt_phys: u64, fadt_phys: u64) void {
    const rsdp_b: [*]const u8 = @ptrFromInt(@as(usize, @intCast(rsdp_phys)));
    const xsdt_b: [*]const u8 = @ptrFromInt(@as(usize, @intCast(xsdt_phys)));
    const fadt_b: [*]const u8 = @ptrFromInt(@as(usize, @intCast(fadt_phys)));
    const ok_rsdp = almanac.checksum.valid(rsdp_b[0..36]);
    const xsdt_len = std.mem.readInt(u32, xsdt_b[4..8], .little);
    const ok_xsdt = almanac.checksum.valid(xsdt_b[0..xsdt_len]);
    const ok_fadt = almanac.checksum.valid(fadt_b[0..276]); // ACPI 6.x FADT
    console.out.print(
        "[acpi] checksums: RSDP={s} XSDT={s} FADT={s}\n",
        .{ okStr(ok_rsdp), okStr(ok_xsdt), okStr(ok_fadt) },
    ) catch {};
}

fn okStr(ok: bool) []const u8 {
    return if (ok) "ok" else "FAIL";
}
