//! Bodies of the small fixed ACPI tables Weir writes: SPCR, RHCT, PPTT, BGRT and MCFG.
//!
//! A body is the part after the 36-byte SDT header. This file has no platform
//! imports, so its tests run on the host.

const std = @import("std");
const structs = @import("structs.zig");

/// SPCR body: a full 16550 console at `uart_base`, 115200 8N1, polled. The
/// registers take accesses of `io_width` bytes, 1 or 4.
pub fn spcr(uart_base: u64, io_width: u8) structs.SpcrBody {
    return .{
        .base_address = .{
            .bit_width = io_width * 8,
            .access_size = if (io_width == 4) 3 else 1,
            .address = uart_base,
        },
        .baud_rate = 7,
        .stop_bits = 1,
    };
}

/// BGRT body for a BMP at `image_address` that is on the screen with its top
/// left corner at `x`, `y`.
pub fn bgrt(image_address: u64, x: u32, y: u32) structs.BgrtBody {
    return .{ .status = 1, .image_address = image_address, .offset_x = x, .offset_y = y };
}

/// CCEL body for an event log of `log_len` bytes at `log_address`.
pub fn ccel(log_address: u64, log_len: u64) structs.CcelBody {
    return .{ .log_area_minimum_length = log_len, .log_area_start_address = log_address };
}

/// MCFG body: the ECAM region at `ecam_base` for segment 0, buses 0 to `end_bus`.
pub fn mcfg(ecam_base: u64, end_bus: u8) structs.McfgBody {
    return .{ .base = ecam_base, .segment = 0, .start_bus = 0, .end_bus = end_bus };
}

fn store(buf: []u8, off: usize, value: anytype) void {
    @memcpy(buf[off..][0..@sizeOf(@TypeOf(value))], std.mem.asBytes(&value));
}

/// Build the RHCT body into `buf`: the hart timebase, then an ISA-string node,
/// an MMU node (the paging scheme the OS needs before it can enable paging), and
/// one hart-info node for each UID in `uids` that names both. Each UID must
/// match the MADT RINTC UID of its hart. Returns the used bytes.
pub fn rhct(buf: []u8, timebase: u64, isa: []const u8, mmu_type: u8, uids: []const u32) []const u8 {
    const isa_len = isa.len + 1; // with the NUL terminator
    const isa_node_len = std.mem.alignForward(usize, @sizeOf(structs.RhctIsaNode) + isa_len, 2);
    const isa_off = @sizeOf(structs.RhctBody);
    const mmu_off = isa_off + isa_node_len;
    const hart_off = mmu_off + @sizeOf(structs.RhctMmuNode);
    const len = hart_off + uids.len * @sizeOf(structs.RhctHartInfo);
    std.debug.assert(buf.len >= len);
    const body = buf[0..len];
    @memset(body, 0);

    store(body, 0, structs.RhctBody{
        .timebase_hz = timebase,
        .node_count = @intCast(2 + uids.len),
        .node_offset = structs.sdt_header_len + isa_off,
    });
    store(body, isa_off, structs.RhctIsaNode{
        .header = .{ .type = .isa_string, .length = @intCast(isa_node_len) },
        .isa_length = @intCast(isa_len),
    });
    @memcpy(body[isa_off + @sizeOf(structs.RhctIsaNode) ..][0..isa.len], isa);
    store(body, mmu_off, structs.RhctMmuNode{ .mmu_type = mmu_type });
    for (uids, 0..) |uid, n| {
        store(body, hart_off + n * @sizeOf(structs.RhctHartInfo), structs.RhctHartInfo{
            .uid = uid,
            .offsets = .{
                @intCast(structs.sdt_header_len + isa_off),
                @intCast(structs.sdt_header_len + mmu_off),
            },
        });
    }
    return body;
}

/// The geometry of one cache, in bytes and sets.
pub const Cache = struct { size: u32, line: u32, sets: u32 };

/// The bytes that `pptt` uses for `harts` harts.
pub fn ppttLen(harts: usize, caches: usize) usize {
    const hart_len = @sizeOf(structs.PpttProcessor) + caches * 4;
    return @sizeOf(structs.PpttProcessor) + harts * (hart_len + caches * @sizeOf(structs.PpttCache));
}

/// Build the PPTT body into `buf`: one physical package, a leaf node for each
/// UID in `uids`, and the private L1 caches of each hart. Each UID must match
/// the MADT RINTC UID of its hart. Each cache has its own ID, so the OS does
/// not see the caches as shared. Returns the used bytes.
pub fn pptt(buf: []u8, uids: []const u32, l1i: ?Cache, l1d: ?Cache) []const u8 {
    const P = structs.PpttProcessor;
    const caches = [2]?Cache{ l1i, l1d };
    const count = @as(usize, @intFromBool(l1i != null)) + @intFromBool(l1d != null);
    const hart_len = @sizeOf(P) + count * 4;
    const cache_off = @sizeOf(P) + uids.len * hart_len;
    const len = ppttLen(uids.len, count);
    std.debug.assert(buf.len >= len);
    const body = buf[0..len];

    store(body, 0, P{ .length = @sizeOf(P), .flags = P.physical_package });
    var next = cache_off;
    for (uids, 0..) |uid, n| {
        const off = @sizeOf(P) + n * hart_len;
        store(body, off, P{
            .length = @intCast(hart_len),
            .flags = P.id_valid | P.leaf,
            .parent = structs.sdt_header_len,
            .acpi_processor_id = uid,
            .private_count = @intCast(count),
        });
        var ref = off + @sizeOf(P);
        for (caches, [2]u8{ structs.PpttCache.instruction, structs.PpttCache.data }) |cache, kind| {
            const c = cache orelse continue;
            std.mem.writeInt(u32, body[ref..][0..4], @intCast(structs.sdt_header_len + next), .little);
            ref += 4;
            store(body, next, ppttCache(c, kind, @intCast((next - cache_off) / @sizeOf(structs.PpttCache) + 1)));
            next += @sizeOf(structs.PpttCache);
        }
    }
    return body;
}

fn ppttCache(c: Cache, kind: u8, id: u32) structs.PpttCache {
    const C = structs.PpttCache;
    const ways = c.size / @max(1, @as(u64, c.sets) * c.line);
    const ways_ok = ways >= 1 and ways <= std.math.maxInt(u8);
    const line_ok = c.line <= std.math.maxInt(u16);
    return .{
        .flags = C.size_valid | C.sets_valid | C.type_valid | C.id_valid |
            (if (ways_ok) C.ways_valid else 0) | (if (line_ok) C.line_valid else 0),
        .size = c.size,
        .sets = c.sets,
        .ways = if (ways_ok) @intCast(ways) else 0,
        .attributes = kind,
        .line_size = if (line_ok) @intCast(c.line) else 0,
        .id = id,
    };
}

test "the SPCR body describes a polled 16550 at the UART base" {
    const body = spcr(0x1000_0000, 1);
    try std.testing.expectEqualSlices(u8, &.{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x07, 0x00, 0x01, 0x00, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    }, std.mem.asBytes(&body));
}

test "the SPCR body of a UART with 4 byte registers has dword access" {
    const body = spcr(0x1000_0000, 4);
    try std.testing.expectEqual(@as(u8, 32), body.base_address.bit_width);
    try std.testing.expectEqual(@as(u8, 3), body.base_address.access_size);
}

test "the RHCT body holds an ISA node, an MMU node and a hart node that names both" {
    var buf: [512]u8 = undefined;
    const body = rhct(&buf, 10_000_000, "rv64imac", 0, &.{0});
    try std.testing.expectEqualSlices(u8, &.{
        // flags, time base, node count, offset of the first node
        0x00, 0x00, 0x00, 0x00, 0x80, 0x96, 0x98, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x38, 0x00, 0x00, 0x00,
        // ISA string node, 18 bytes with the pad
        0x00, 0x00, 0x12, 0x00, 0x01, 0x00, 0x09, 0x00, 'r',  'v',
        '6',  '4',  'i',  'm',  'a',  'c',  0x00, 0x00,
        // MMU node
        0x02, 0x00,
        0x08, 0x00, 0x01, 0x00, 0x00, 0x00,
        // hart info node: UID 0, then the table offsets of the ISA and MMU nodes
        0xff, 0xff, 0x14, 0x00,
        0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x38, 0x00,
        0x00, 0x00, 0x4a, 0x00, 0x00, 0x00,
    }, body);
}

test "an ISA node that is already even gets no pad" {
    var buf: [512]u8 = undefined;
    const body = rhct(&buf, 1, "rv64ima", 1, &.{0});
    // Node length: 8 header bytes + 7 characters + NUL = 16, already even.
    try std.testing.expectEqual(@as(u16, 16), std.mem.readInt(u16, body[22..24], .little));
    try std.testing.expectEqual(@as(usize, 20 + 16 + 8 + 20), body.len);
    try std.testing.expectEqual(@as(u8, 1), body[20 + 16 + 7]); // MMU type: Sv48
}

test "the RHCT body has one hart node for each hart, all naming the same nodes" {
    var buf: [512]u8 = undefined;
    const body = rhct(&buf, 1, "rv64ima", 0, &.{ 0, 1 });
    const hart_off = 20 + 16 + 8;
    const info_len = @sizeOf(structs.RhctHartInfo);
    try std.testing.expectEqual(@as(usize, hart_off + 2 * info_len), body.len);
    try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, body[12..16], .little));
    for (0..2) |n| {
        const node = body[hart_off + n * info_len ..][0..info_len];
        try std.testing.expectEqual(@as(u16, 0xffff), std.mem.readInt(u16, node[0..2], .little));
        try std.testing.expectEqual(@as(u32, @intCast(n)), std.mem.readInt(u32, node[8..12], .little));
        try std.testing.expectEqualSlices(u8, body[hart_off..][12..20], node[12..20]);
    }
}

test "the BGRT body names a BMP that is on the screen" {
    const body = bgrt(0x8040_1000, 160, 140);
    const expected = [_]u8{
        1, 0, // version
        1, // status: displayed
        0, // image type: BMP
        0x00, 0x10, 0x40, 0x80, 0, 0, 0, 0, // image address
        160, 0, 0, 0, // offset x
        140, 0, 0, 0, // offset y
    };
    try std.testing.expectEqualSlices(u8, &expected, std.mem.asBytes(&body));
}

test "ccel body gives the log length and then its address" {
    const body = ccel(0x8000_1000, 16384);
    const b = std.mem.asBytes(&body);
    try std.testing.expectEqual(@as(usize, 20), b.len);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, b[0..4]);
    try std.testing.expectEqual(@as(u64, 16384), std.mem.readInt(u64, b[4..12], .little));
    try std.testing.expectEqual(@as(u64, 0x8000_1000), std.mem.readInt(u64, b[12..20], .little));
}

test "the MCFG body names one ECAM region for segment 0 from bus 0" {
    const body = mcfg(0x3000_0000, 0);
    const expected = [_]u8{
        0, 0, 0, 0, 0, 0, 0, 0, // reserved
        0x00, 0x00, 0x00, 0x30, 0, 0, 0, 0, // ECAM base
        0, 0, // segment
        0, // start bus
        0, // end bus
        0, 0, 0, 0, // reserved
    };
    try std.testing.expectEqualSlices(u8, &expected, std.mem.asBytes(&body));
}

test "the PPTT body has a package, a node for each hart and the private L1 caches of each hart" {
    var buf: [256]u8 = undefined;
    const l1: Cache = .{ .size = 32768, .line = 32, .sets = 1024 };
    const body = pptt(&buf, &.{ 0, 1 }, l1, l1);
    const hart_len = 20 + 2 * 4;
    const cache_off = 20 + 2 * hart_len;
    try std.testing.expectEqual(@as(usize, cache_off + 4 * 28), body.len);

    try std.testing.expectEqualSlices(u8, &.{
        0x00, 20, 0x00, 0x00, // processor node
        0x01, 0x00, 0x00, 0x00, // physical package
        0x00, 0x00, 0x00, 0x00, // no parent
        0x00, 0x00, 0x00, 0x00, // processor ID
        0x00, 0x00, 0x00, 0x00, // no private resources
    }, body[0..20]);
    for (0..2) |n| {
        const node = body[20 + n * hart_len ..][0..hart_len];
        const first_cache: u32 = @intCast(structs.sdt_header_len + cache_off + n * 2 * 28);
        var want: [hart_len]u8 = undefined;
        @memcpy(want[0..4], &[_]u8{ 0x00, hart_len, 0x00, 0x00 });
        std.mem.writeInt(u32, want[4..8], 0x0a, .little); // ID valid, leaf
        std.mem.writeInt(u32, want[8..12], structs.sdt_header_len, .little);
        std.mem.writeInt(u32, want[12..16], @intCast(n), .little);
        std.mem.writeInt(u32, want[16..20], 2, .little);
        std.mem.writeInt(u32, want[20..24], first_cache, .little);
        std.mem.writeInt(u32, want[24..28], first_cache + 28, .little);
        try std.testing.expectEqualSlices(u8, &want, node);
    }
    try std.testing.expectEqualSlices(u8, &.{
        0x01, 28, 0x00, 0x00, // cache node
        0xd7, 0x00, 0x00, 0x00, // size, sets, ways, type, line size and ID are valid
        0x00, 0x00, 0x00, 0x00, // no next level
        0x00, 0x80, 0x00, 0x00, // 32 KiB
        0x00, 0x04, 0x00, 0x00, // 1024 sets
        0x01, // direct mapped
        0x04, // instruction
        0x20, 0x00, // 32 byte lines
        0x01, 0x00, 0x00, 0x00, // cache ID
    }, body[cache_off..][0..28]);
    const data = body[cache_off + 28 ..][0..28];
    try std.testing.expectEqual(@as(u8, 0x00), data[21]);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, data[24..28], .little));
    // The caches of the second hart have their own IDs.
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, body[cache_off + 2 * 28 + 24 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, body[cache_off + 3 * 28 + 24 ..][0..4], .little));
}

test "with no caches the PPTT body has the package and the hart nodes only" {
    var buf: [256]u8 = undefined;
    const body = pptt(&buf, &.{ 0, 1 }, null, null);
    try std.testing.expectEqual(@as(usize, 20 + 2 * 20), body.len);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, body[20 + 16 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, body[40 + 12 ..][0..4], .little));
}

test "the PPTT ways of a cache come from its size, sets and line size" {
    var buf: [256]u8 = undefined;
    const body = pptt(&buf, &.{0}, null, .{ .size = 32768, .line = 64, .sets = 128 });
    try std.testing.expectEqual(@as(u8, 4), body[20 + 24 + 20]);
    try std.testing.expectEqual(@as(u8, 0x00), body[20 + 24 + 21]); // data
    // A fully associative cache of more than 255 ways cannot give its ways.
    const full = pptt(&buf, &.{0}, .{ .size = 32768, .line = 32, .sets = 1 }, null);
    try std.testing.expectEqual(@as(u32, 0xd3), std.mem.readInt(u32, full[20 + 24 + 4 ..][0..4], .little));
    try std.testing.expectEqual(@as(u8, 0), full[20 + 24 + 20]);
}
