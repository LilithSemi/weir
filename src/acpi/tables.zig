//! Bodies of the small fixed ACPI tables Weir writes: SPCR, RHCT, BGRT and MCFG.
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
