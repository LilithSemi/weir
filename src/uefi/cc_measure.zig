//! EFI_CC_MEASUREMENT_PROTOCOL on a board with an Albion enclave. A boot
//! loader measures what it loads into MR 1 and MR 2, reports 1 and 0.

const std = @import("std");
const uefi = std.os.uefi;
const measure = @import("../measure/measure.zig");
const map = @import("../measure/map.zig");
const event_header = @import("../measure/event.zig");
const handledb = @import("handledb.zig");

const Status = uefi.Status;
const ok = @backingInt(Status.success);
const invalid_parameter = @backingInt(Status.invalid_parameter);

// 96751a3d-72f4-41a6-a794-ed5d0e67ae6b
pub const GUID = uefi.Guid{
    .time_low = 0x96751a3d,
    .time_mid = 0x72f4,
    .time_high_and_version = 0x41a6,
    .clock_seq_high_and_reserved = 0xa7,
    .clock_seq_low = 0x94,
    .node = .{ 0xed, 0x5d, 0x0e, 0x67, 0xae, 0x6b },
};

// dd4a4648-2de7-4665-964d-21d9ef5fb446
pub const FINAL_EVENTS_GUID = uefi.Guid{
    .time_low = 0xdd4a4648,
    .time_mid = 0x2de7,
    .time_high_and_version = 0x4665,
    .clock_seq_high_and_reserved = 0x96,
    .clock_seq_low = 0x4d,
    .node = .{ 0x21, 0xd9, 0xef, 0x5f, 0xb4, 0x46 },
};

const HASH_ALG_SHA256: u32 = 0x00000002;
const EVENT_LOG_FORMAT_TCG_2: u32 = 0x00000002;

const Version = extern struct { major: u8, minor: u8 };
const CcType = extern struct { type: u8, sub_type: u8 };

// Not packed, so the u32 fields sit at 8 and 12.
const Capability = extern struct {
    size: u8,
    structure_version: Version,
    protocol_version: Version,
    hash_algorithm_bitmap: u32,
    supported_event_logs: u32,
    cc_type: CcType,
};

comptime {
    std.debug.assert(@sizeOf(Capability) == 20);
    std.debug.assert(@offsetOf(Capability, "supported_event_logs") == 12);
    std.debug.assert(@offsetOf(Capability, "cc_type") == 16);
}

const Protocol = extern struct {
    getCapability: *const anyopaque,
    getEventLog: *const anyopaque,
    hashLogExtendEvent: *const anyopaque,
    mapPcrToMrIndex: *const anyopaque,
};

// install() writes every field before a call reads proto.
var proto: Protocol = undefined; // zippy:ignore unsafe_undefined

fn getCapability(_: *Protocol, cap: *Capability) callconv(.c) usize {
    cap.* = .{
        .size = @sizeOf(Capability),
        .structure_version = .{ .major = 1, .minor = 0 },
        .protocol_version = .{ .major = 1, .minor = 0 },
        .hash_algorithm_bitmap = HASH_ALG_SHA256,
        .supported_event_logs = EVENT_LOG_FORMAT_TCG_2,
        .cc_type = .{ .type = 0, .sub_type = 0 },
    };
    return ok;
}

fn getEventLog(_: *Protocol, format: u32, log_loc: *u64, last_entry: *u64, truncated: *bool) callconv(.c) usize {
    if (format != EVENT_LOG_FORMAT_TCG_2) return invalid_parameter;
    log_loc.* = measure.eventLogStart();
    last_entry.* = measure.eventLogLastEntry();
    truncated.* = measure.logTruncated();
    measure.startFinalEvents();
    return ok;
}

fn hashLogExtendEvent(_: *Protocol, flags: u64, data: u64, data_len: u64, event: ?[*]const u8) callconv(.c) usize {
    if (!measure.isAvailable()) return @backingInt(Status.device_error);
    const parsed = event_header.parse(@intFromPtr(event), @intCast(data), @intCast(data_len)) catch |err| return switch (err) {
        error.InvalidParameter => invalid_parameter,
        error.Unsupported => @backingInt(Status.unsupported),
    };
    if (map.report(parsed.index) == null) return invalid_parameter;
    var digest: [32]u8 = undefined;
    event_header.digest(flags, parsed.data, &digest) catch return @backingInt(Status.unsupported);
    const done = if (flags & event_header.flag_extend_only != 0)
        measure.extendOnly(parsed.index, &digest)
    else
        measure.logExtendIndex(parsed.index, parsed.event_type, &digest, parsed.event);
    return if (done) ok else @backingInt(Status.device_error);
}

fn mapPcrToMrIndex(_: *Protocol, pcr: u32, mr: *u32) callconv(.c) usize {
    mr.* = map.mrIndex(pcr) orelse return invalid_parameter;
    return ok;
}

pub fn install() void {
    proto = .{
        .getCapability = @ptrFromInt(@intFromPtr(&getCapability)),
        .getEventLog = @ptrFromInt(@intFromPtr(&getEventLog)),
        .hashLogExtendEvent = @ptrFromInt(@intFromPtr(&hashLogExtendEvent)),
        .mapPcrToMrIndex = @ptrFromInt(@intFromPtr(&mapPcrToMrIndex)),
    };
    // The handle table has space while prepare builds the tables.
    _ = handledb.install(null, &GUID, @ptrCast(&proto)); // zippy:ignore discarded_error
}
