//! The TCG crypto agile event log in the SHA-256 bank. The TPM2 table and the
//! CCEL table both point at a log of this format.

const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const digest_len = 32;
const alg_sha256: u16 = 0x000b;

pub const EV_POST_CODE: u32 = 0x00000001;
pub const EV_NO_ACTION: u32 = 0x00000003;
pub const EV_SEPARATOR: u32 = 0x00000004;
pub const EV_EVENT_TAG: u32 = 0x00000006;
pub const EV_PLATFORM_CONFIG_FLAGS: u32 = 0x0000000a;
pub const EV_TABLE_OF_DEVICES: u32 = 0x0000000b;
pub const EV_IPL: u32 = 0x0000000d;
pub const EV_EFI_BOOT_SERVICES_APPLICATION: u32 = 0x80000003;
pub const EV_EFI_BOOT_SERVICES_DRIVER: u32 = 0x80000004;
pub const EV_EFI_RUNTIME_SERVICES_DRIVER: u32 = 0x80000005;

// The Spec ID event data: signature, class, version, algorithm count, one
// algorithm and the vendor size.
const spec_id_len: u32 = 16 + 4 + 4 + 4 + 4 + 1;
const spec_header_len = 32;
// Index, type, digest count, algorithm, digest and event size.
const event_header_len = 4 + 4 + 4 + 2 + digest_len + 4;

pub const Log = struct {
    buf: []u8,
    len: usize = 0,
    last_entry: usize = 0,
    /// An event did not fit. Its register got the hash, so the log does not
    /// give the full value.
    truncated: bool = false,
    events: u32 = 0,

    /// A log that starts with the Spec ID event.
    pub fn init(buf: []u8) Log {
        var log: Log = .{ .buf = buf };
        log.word(0);
        log.word(EV_NO_ACTION);
        log.put(&@as([20]u8, @splat(0)));
        log.word(spec_id_len);
        log.put("Spec ID Event03\x00");
        log.word(0); // platform class
        log.put(&.{ 0, 2, 0, 2 }); // version 2.0, errata 0, 64 bit UINTN
        log.word(1);
        log.half(alg_sha256);
        log.half(digest_len);
        log.put(&.{0}); // no vendor data
        return log;
    }

    /// A log with no Spec ID event, for the final events table.
    pub fn bare(buf: []u8) Log {
        return .{ .buf = buf };
    }

    pub fn append(self: *Log, index: u32, event_type: u32, digest: *const [digest_len]u8, event: []const u8) void {
        if (self.len + event_header_len + event.len > self.buf.len) {
            self.truncated = true;
            return;
        }
        self.last_entry = self.len;
        self.word(index);
        self.word(event_type);
        self.word(1);
        self.half(alg_sha256);
        self.put(digest);
        self.word(@intCast(event.len));
        self.put(event);
        self.events += 1;
    }

    pub fn bytes(self: *const Log) []const u8 {
        return self.buf[0..self.len];
    }

    fn word(self: *Log, v: u32) void {
        std.mem.writeInt(u32, self.buf[self.len..][0..4], v, .little);
        self.len += 4;
    }

    fn half(self: *Log, v: u16) void {
        std.mem.writeInt(u16, self.buf[self.len..][0..2], v, .little);
        self.len += 2;
    }

    fn put(self: *Log, b: []const u8) void {
        @memcpy(self.buf[self.len..][0..b.len], b);
        self.len += b.len;
    }
};

/// The final events table: a u64 version and a u64 event count, then events
/// in the log format with no Spec ID event.
pub const FinalEvents = struct {
    area: []u8,
    log: Log,

    pub fn init(area: []u8) FinalEvents {
        std.mem.writeInt(u64, area[0..8], 1, .little);
        std.mem.writeInt(u64, area[8..16], 0, .little);
        return .{ .area = area, .log = .bare(area[16..]) };
    }

    pub fn append(self: *FinalEvents, index: u32, event_type: u32, digest: *const [digest_len]u8, event: []const u8) void {
        self.log.append(index, event_type, digest, event);
        std.mem.writeInt(u64, self.area[8..16], self.log.events, .little);
    }
};

/// Folds the events of `index` in a log that starts with the Spec ID event,
/// as a register that starts at zeros and takes SHA-256(old, digest) for each
/// event. Gives null for a log that this file did not write.
pub fn replay(log: []const u8, index: u32) ?[digest_len]u8 {
    if (log.len < spec_header_len) return null;
    var at = spec_header_len + std.mem.readInt(u32, log[28..32], .little);
    var value: [digest_len]u8 = @splat(0);
    while (at < log.len) {
        if (at + event_header_len > log.len) return null;
        const e = log[at..];
        if (std.mem.readInt(u32, e[8..12], .little) != 1) return null;
        if (std.mem.readInt(u16, e[12..14], .little) != alg_sha256) return null;
        const size = std.mem.readInt(u32, e[46..50], .little);
        if (std.mem.readInt(u32, e[0..4], .little) == index and std.mem.readInt(u32, e[4..8], .little) != EV_NO_ACTION) {
            var h = Sha256.init(.{});
            h.update(&value);
            h.update(e[14..46]);
            h.final(&value);
        }
        at += event_header_len + size;
    }
    if (at != log.len) return null;
    return value;
}

const testing = std.testing;

test "log starts with the Spec ID event" {
    var buf: [256]u8 = undefined;
    const log = Log.init(&buf);
    const b = log.bytes();
    try testing.expectEqual(@as(usize, 65), b.len);
    try testing.expectEqual(EV_NO_ACTION, std.mem.readInt(u32, b[4..8], .little));
    try testing.expectEqual(spec_id_len, std.mem.readInt(u32, b[28..32], .little));
    try testing.expectEqualSlices(u8, "Spec ID Event03\x00", b[32..48]);
    try testing.expectEqualSlices(u8, &.{ 0, 2, 0, 2 }, b[52..56]);
    try testing.expectEqualSlices(u8, &.{ 0x0b, 0x00, 32, 0, 0 }, b[60..65]);
}

test "log appends an event and keeps where it starts" {
    var buf: [256]u8 = undefined;
    var log = Log.init(&buf);
    const digest: [digest_len]u8 = @splat(0xaa);
    log.append(4, EV_EFI_BOOT_SERVICES_APPLICATION, &digest, "boot loader");
    const e = log.bytes()[log.last_entry..];
    try testing.expectEqual(@as(usize, 65), log.last_entry);
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, e[0..4], .little));
    try testing.expectEqualSlices(u8, &digest, e[14..46]);
    try testing.expectEqualSlices(u8, "boot loader", e[50..]);
    try testing.expectEqual(@as(u32, 1), log.events);
}

test "log marks an event that does not fit" {
    var buf: [100]u8 = undefined;
    var log = Log.init(&buf);
    const digest: [digest_len]u8 = @splat(1);
    log.append(0, EV_POST_CODE, &digest, "x");
    try testing.expect(log.truncated);
    try testing.expectEqual(@as(u32, 0), log.events);
}

test "final events start at version 1 with no events" {
    var area: [64]u8 = @splat(0xff);
    _ = FinalEvents.init(&area);
    try testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, area[0..8], .little));
    try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, area[8..16], .little));
}

test "final events take an event after the start and count it" {
    var buf: [256]u8 = undefined;
    var area: [256]u8 = undefined;
    var log = Log.init(&buf);
    var final = FinalEvents.init(&area);
    const digest: [digest_len]u8 = @splat(3);
    log.append(1, EV_POST_CODE, &digest, "x");
    final.append(1, EV_POST_CODE, &digest, "x");
    try testing.expectEqual(@as(u32, 1), log.events);
    try testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, area[8..16], .little));
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, area[16..20], .little));
    try testing.expectEqualSlices(u8, &digest, area[16 + 14 ..][0..digest_len]);
}

test "a full final area truncates and does not count the event" {
    var area: [16 + event_header_len]u8 = undefined;
    var final = FinalEvents.init(&area);
    const digest: [digest_len]u8 = @splat(4);
    final.append(1, EV_POST_CODE, &digest, "x");
    try testing.expect(final.log.truncated);
    try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, area[8..16], .little));
}

test "replay folds only the events of one index" {
    var buf: [512]u8 = undefined;
    var log = Log.init(&buf);
    const a: [digest_len]u8 = @splat(1);
    const b: [digest_len]u8 = @splat(2);
    log.append(1, EV_POST_CODE, &a, "a");
    log.append(2, EV_POST_CODE, &b, "b");
    var want: [digest_len]u8 = @splat(0);
    var h = Sha256.init(.{});
    h.update(&want);
    h.update(&a);
    h.final(&want);
    try testing.expectEqualSlices(u8, &want, &replay(log.bytes(), 1).?);
    try testing.expect(replay(log.bytes()[0 .. log.len - 1], 1) == null);
}
