//! The PCI host bridge of a `pci-host-ecam-generic` device tree node.

const std = @import("std");
const dt_reg = @import("../dt_reg.zig");
const scan = @import("scan.zig");

pub const Msi = struct { base: u64, size: u64, irqs: [8]u32, irq_count: u8 };

pub const Host = struct {
    ecam_base: u64,
    ecam_size: u64,
    bus_end: u8,
    windows: scan.Windows,
    /// The HOST_STATUS register of a Harbor bridge, null on other hosts.
    host_status: ?u64,
    msi: ?Msi,
};

const host_id = "pci-host-ecam-generic";
const msi_id = "harbor,msi";
const host_status_offset = 0x400;
const pci_addr_cells = 3;
const ecam_bus_shift = 20;

fn cell(bytes: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, bytes[index * 4 ..][0..4], .big);
}

// A value of one or two cells.
fn cellsAt(bytes: []const u8, index: usize, n: u32) u64 {
    return if (n == 1) cell(bytes, index) else @as(u64, cell(bytes, index)) << 32 | cell(bytes, index + 1);
}

/// Reads the memory windows of a `ranges` property. Each entry has three PCI
/// address cells, `parent_cells` CPU address cells and `size_cells` size cells.
/// The 32-bit window is mem.
/// A 64-bit window without the prefetch bit is pref only when there is a 32-bit window and no prefetchable one.
pub fn parseRanges(bytes: []const u8, parent_cells: u32, size_cells: u32) scan.Windows {
    std.debug.assert(parent_cells >= 1 and parent_cells <= 2 and size_cells >= 1 and size_cells <= 2);
    const entry_cells = pci_addr_cells + parent_cells + size_cells;
    std.debug.assert(bytes.len % (entry_cells * 4) == 0);
    var mem32: ?scan.Window = null;
    var mem64: ?scan.Window = null;
    var pref: ?scan.Window = null;
    var i: usize = 0;
    while (i < bytes.len / 4) : (i += entry_cells) {
        const flags = cell(bytes, i);
        const window = scan.Window{
            .bus = cellsAt(bytes, i + 1, 2),
            .cpu = cellsAt(bytes, i + 3, parent_cells),
            .size = cellsAt(bytes, i + 3 + parent_cells, size_cells),
        };
        const space = (flags >> 24) & 0x3;
        if (space < 2) continue;
        if (flags & 0x4000_0000 != 0) {
            if (pref == null) pref = window;
        } else if (space == 2) {
            if (mem32 == null) mem32 = window;
        } else if (mem64 == null) mem64 = window;
    }
    if (mem32) |m| return .{ .mem = m, .pref = pref orelse mem64 };
    return .{ .mem = mem64, .pref = pref };
}

/// The last bus that an ECAM region of `ecam_size` bytes holds, at most 255.
/// Null when the region is smaller than one bus.
pub fn defaultBusEnd(ecam_size: u64) ?u8 {
    const buses = ecam_size >> ecam_bus_shift;
    if (buses == 0) return null;
    return @intCast(@min(buses - 1, 255));
}

/// The first enabled host node of `dtb`, or null when it has none.
pub fn fromDtb(comptime dtb: []const u8) ?Host {
    const n = dt_reg.firstEnabled(dtb, host_id) orelse return null;
    const reg = dt_reg.nth(dtb, host_id, n) orelse @compileError("the " ++ host_id ++ " node has no reg");
    const ranges = dt_reg.nthPropBytes(dtb, host_id, n, "ranges") orelse @compileError("the " ++ host_id ++ " node has no ranges");
    const node_cells = dt_reg.nthCells(dtb, host_id, n).?;
    if (node_cells.addr != pci_addr_cells) @compileError("the " ++ host_id ++ " node does not have #address-cells = <3>");
    if (node_cells.parent_addr < 1 or node_cells.parent_addr > 2) @compileError("the bus above the " ++ host_id ++ " node does not have 1 or 2 address cells");
    if (node_cells.size < 1 or node_cells.size > 2) @compileError("the " ++ host_id ++ " node does not have 1 or 2 size cells");
    const entry_bytes = (pci_addr_cells + node_cells.parent_addr + node_cells.size) * 4;
    if (ranges.len % entry_bytes != 0) @compileError("the ranges of the " ++ host_id ++ " node do not match its cells");
    var bus_end: u8 = defaultBusEnd(reg.size) orelse @compileError("the ECAM region of the " ++ host_id ++ " node is smaller than one bus");
    if (dt_reg.nthPropBytes(dtb, host_id, n, "bus-range")) |range| {
        if (range.len != 8 or cell(range, 0) != 0) @compileError("the bus-range of the " ++ host_id ++ " node does not start at 0");
        if (cell(range, 1) > 255) @compileError("the bus-range of the " ++ host_id ++ " node ends above bus 255");
        bus_end = @intCast(cell(range, 1));
    }
    return .{
        .ecam_base = reg.base,
        .ecam_size = reg.size,
        .bus_end = bus_end,
        .windows = parseRanges(ranges, node_cells.parent_addr, node_cells.size),
        .host_status = if (harborMsi(dtb, n)) |m| m.base + host_status_offset else null,
        .msi = harborMsi(dtb, n),
    };
}

fn harborMsi(comptime dtb: []const u8, comptime n: usize) ?Msi {
    const phandle = dt_reg.nthPropU32(dtb, host_id, n, "msi-parent") orelse return null;
    const parent = dt_reg.byPhandle(dtb, phandle) orelse @compileError("the msi-parent of the " ++ host_id ++ " node names no node with a reg");
    for (0..dt_reg.count(dtb, msi_id)) |i| {
        const r = dt_reg.nth(dtb, msi_id, i).?;
        if (r.base != parent.base) continue;
        var msi = Msi{ .base = r.base, .size = r.size, .irqs = @splat(0), .irq_count = 0 };
        if (dt_reg.nthPropBytes(dtb, msi_id, i, "interrupts")) |irqs| {
            if (irqs.len / 4 > msi.irqs.len) @compileError("the " ++ msi_id ++ " node has more than 8 interrupts");
            for (0..irqs.len / 4) |k| msi.irqs[k] = cell(irqs, k);
            msi.irq_count = @intCast(irqs.len / 4);
        }
        return msi;
    }
    return null;
}

const testing = std.testing;

fn cells(comptime words: []const u32) [words.len * 4]u8 {
    var out: [words.len * 4]u8 = undefined;
    for (words, 0..) |w, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], w, .big);
    return out;
}

test "the qemu ranges give a 32-bit mem window and the 64-bit window as pref" {
    const bytes = cells(&.{
        0x1000000, 0, 0,          0, 0x3000000,  0, 0x10000,
        0x2000000, 0, 0x40000000, 0, 0x40000000, 0, 0x40000000,
        0x3000000, 4, 0,          4, 0,          4, 0,
    });
    const w = parseRanges(&bytes, 2, 2);
    try testing.expectEqual(scan.Window{ .cpu = 0x40000000, .bus = 0x40000000, .size = 0x40000000 }, w.mem.?);
    try testing.expectEqual(scan.Window{ .cpu = 0x4_0000_0000, .bus = 0x4_0000_0000, .size = 0x4_0000_0000 }, w.pref.?);
}

test "a prefetchable entry is the pref window and a lone 64-bit mem entry is mem" {
    const bytes = cells(&.{
        0x3000000,  1, 0, 1, 0, 0, 0x10000000,
        0x43000000, 8, 0, 8, 0, 0, 0x40000000,
    });
    const w = parseRanges(&bytes, 2, 2);
    try testing.expectEqual(@as(u64, 0x1_0000_0000), w.mem.?.bus);
    try testing.expectEqual(@as(u64, 0x8_0000_0000), w.pref.?.bus);
}

test "io entries are ignored" {
    const bytes = cells(&.{ 0x1000000, 0, 0, 0, 0x3000000, 0, 0x10000 });
    const w = parseRanges(&bytes, 2, 2);
    try testing.expect(w.mem == null and w.pref == null);
}

test "the ranges of a host under a one cell bus have one CPU address cell" {
    const bytes = cells(&.{
        0x2000000,  0, 0x40000000, 0x40000000, 0, 0x10000000,
        0x43000000, 4, 0,          0x60000000, 0, 0x10000000,
    });
    const w = parseRanges(&bytes, 1, 2);
    try testing.expectEqual(scan.Window{ .cpu = 0x40000000, .bus = 0x40000000, .size = 0x10000000 }, w.mem.?);
    try testing.expectEqual(scan.Window{ .cpu = 0x60000000, .bus = 0x4_0000_0000, .size = 0x10000000 }, w.pref.?);
}

test "the last bus without a bus-range comes from the ECAM size" {
    try testing.expectEqual(@as(?u8, 0), defaultBusEnd(0x10_0000));
    try testing.expectEqual(@as(?u8, 15), defaultBusEnd(0x100_0000));
    try testing.expectEqual(@as(?u8, 255), defaultBusEnd(0x1000_0000));
    try testing.expectEqual(@as(?u8, 255), defaultBusEnd(0x2000_0000));
    try testing.expectEqual(@as(?u8, null), defaultBusEnd(0xF_FFFF));
}
