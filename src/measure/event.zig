//! The event struct that EFI_TCG2_PROTOCOL and EFI_CC_MEASUREMENT_PROTOCOL
//! pass to HashLogExtendEvent: a u32 size, then a packed header of a u32
//! header size, a u16 header version, a u32 register index and a u32 event
//! type, then the event data.

const std = @import("std");
const authenticode = @import("authenticode.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = error{ InvalidParameter, Unsupported };

pub const flag_extend_only: u64 = 0x1;
pub const flag_pe_coff_image: u64 = 0x10;

pub const Parsed = struct {
    index: u32,
    event_type: u32,
    /// The event data after the header.
    event: []const u8,
    /// The bytes to hash.
    data: []const u8,
};

const header_size = 14;
const header_version = 1;
const event_data_at = 4 + header_size;
// A boot loader event is a short string or a few structs.
const max_event_size = 65536;

pub fn parse(event_addr: usize, data_addr: usize, data_len: usize) Error!Parsed {
    if (event_addr == 0) return error.InvalidParameter;
    const head: *const [4]u8 = @ptrFromInt(event_addr);
    const size = std.mem.readInt(u32, head, .little);
    if (size < event_data_at or size > max_event_size) return error.InvalidParameter;
    const event = @as([*]const u8, @ptrFromInt(event_addr))[0..size];
    if (std.mem.readInt(u32, event[4..8], .little) != header_size) return error.InvalidParameter;
    if (std.mem.readInt(u16, event[8..10], .little) != header_version) return error.Unsupported;
    if (data_addr == 0 and data_len != 0) return error.InvalidParameter;
    const data: []const u8 = if (data_len == 0) &.{} else @as([*]const u8, @ptrFromInt(data_addr))[0..data_len];
    return .{
        .index = std.mem.readInt(u32, event[10..14], .little),
        .event_type = std.mem.readInt(u32, event[14..18], .little),
        .event = event[event_data_at..],
        .data = data,
    };
}

/// The hash of the data of an event. With the PE flag the data is a PE image,
/// and the hash is its Authenticode hash.
pub fn digest(flags: u64, data: []const u8, out: *[32]u8) error{Unsupported}!void {
    if (flags & flag_pe_coff_image == 0) return Sha256.hash(data, out, .{});
    authenticode.hash(data, out) catch return error.Unsupported;
}

const testing = std.testing;

fn build(buf: []u8, size: u32, hsize: u32, version: u16) void {
    std.mem.writeInt(u32, buf[0..4], size, .little);
    std.mem.writeInt(u32, buf[4..8], hsize, .little);
    std.mem.writeInt(u16, buf[8..10], version, .little);
    std.mem.writeInt(u32, buf[10..14], 7, .little);
    std.mem.writeInt(u32, buf[14..18], 0x0d, .little);
    @memcpy(buf[18..22], "abcd");
}

test "a good event gives its index, type, data and bytes to hash" {
    var buf: [22]u8 = undefined;
    build(&buf, 22, 14, 1);
    const data = "payload";
    const p = try parse(@intFromPtr(&buf), @intFromPtr(data), data.len);
    try testing.expectEqual(@as(u32, 7), p.index);
    try testing.expectEqual(@as(u32, 0x0d), p.event_type);
    try testing.expectEqualSlices(u8, "abcd", p.event);
    try testing.expectEqualSlices(u8, "payload", p.data);
}

test "a size below the header is refused" {
    var buf: [22]u8 = undefined;
    build(&buf, 17, 14, 1);
    try testing.expectError(error.InvalidParameter, parse(@intFromPtr(&buf), @intFromPtr(&buf), 1));
}

test "a size above the cap is refused" {
    var buf: [22]u8 = undefined;
    build(&buf, max_event_size + 1, 14, 1);
    try testing.expectError(error.InvalidParameter, parse(@intFromPtr(&buf), @intFromPtr(&buf), 1));
}

test "a wrong header size is refused" {
    var buf: [22]u8 = undefined;
    build(&buf, 22, 16, 1);
    try testing.expectError(error.InvalidParameter, parse(@intFromPtr(&buf), @intFromPtr(&buf), 1));
}

test "a wrong header version is unsupported" {
    var buf: [22]u8 = undefined;
    build(&buf, 22, 14, 2);
    try testing.expectError(error.Unsupported, parse(@intFromPtr(&buf), @intFromPtr(&buf), 1));
}

test "a zero event pointer is refused" {
    try testing.expectError(error.InvalidParameter, parse(0, 0, 0));
}

test "a zero data pointer needs a zero length" {
    var buf: [22]u8 = undefined;
    build(&buf, 22, 14, 1);
    try testing.expectError(error.InvalidParameter, parse(@intFromPtr(&buf), 0, 4));
    const p = try parse(@intFromPtr(&buf), 0, 0);
    try testing.expectEqual(@as(usize, 0), p.data.len);
}

test "an event digest is the SHA-256 of the data with no PE flag" {
    var got: [32]u8 = undefined;
    try digest(flag_extend_only, "payload", &got);
    var want: [32]u8 = undefined;
    Sha256.hash("payload", &want, .{});
    try testing.expectEqualSlices(u8, &want, &got);
}

test "the PE flag on bytes that are not a PE image is unsupported" {
    var got: [32]u8 = undefined;
    try testing.expectError(error.Unsupported, digest(flag_pe_coff_image, "not a pe image at all, only some text bytes here ok", &got));
}
