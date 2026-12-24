//! ICMP echo for IPv4.

const std = @import("std");
const ipv4 = @import("ipv4.zig");

pub const header_len = 8;
pub const echo_reply = 0;
pub const echo_request = 8;

/// The header of the reply to `message`. The reply data is `message[header_len..]`.
/// Null when the message is not an echo request or its checksum is bad.
pub fn echoReply(message: []const u8) ?[header_len]u8 {
    if (message.len < header_len) return null;
    if (message[0] != echo_request or message[1] != 0) return null;
    if (ipv4.checksum(&.{message}, 0) != 0) return null;
    var header = message[0..header_len].*;
    header[0] = echo_reply;
    header[2..4].* = .{ 0, 0 };
    const sum = ipv4.checksum(&.{ &header, message[header_len..] }, 0);
    std.mem.writeInt(u16, header[2..4], sum, .big);
    return header;
}

const testing = std.testing;

test "an echo reply keeps the id and seq and has a good checksum" {
    var request = [_]u8{ echo_request, 0, 0, 0, 0x12, 0x34, 0x00, 0x07, 'a', 'b', 'c' };
    std.mem.writeInt(u16, request[2..4], ipv4.checksum(&.{&request}, 0), .big);
    const header = echoReply(&request).?;
    try testing.expectEqual(@as(u8, echo_reply), header[0]);
    try testing.expectEqualSlices(u8, request[4..8], header[4..8]);
    try testing.expectEqual(@as(u16, 0), ipv4.checksum(&.{ &header, request[header_len..] }, 0));
}

test "an echo request with a bad checksum gets no reply" {
    const request = [_]u8{ echo_request, 0, 0xde, 0xad, 0x12, 0x34, 0x00, 0x07 };
    try testing.expectEqual(null, echoReply(&request));
}
