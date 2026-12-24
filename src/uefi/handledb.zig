//! UEFI handle / protocol database.
//!
//! A UEFI handle is an opaque token carrying GUID-keyed protocol interfaces, the
//! core of the driver model: Weir installs Block IO + Device Path on disk
//! handles, consumers find interfaces via HandleProtocol / LocateProtocol /
//! LocateHandle.

const std = @import("std");
const uefi = std.os.uefi;

const MAX_HANDLES = 32;
pub const max_handles = MAX_HANDLES;
const MAX_PROTOCOLS = 8;

pub const ProtocolEntry = struct {
    guid: [16]u8,
    interface: *anyopaque,
};

pub const Handle = struct {
    used: bool = false,
    // Only protocols[0..count] ever gets read, so the tail can start undefined.
    protocols: [MAX_PROTOCOLS]ProtocolEntry = undefined, // zippy:ignore unsafe_undefined
    count: usize = 0,
};

var handles: [MAX_HANDLES]Handle = undefined;
var inited = false;

fn ensureInit() void {
    if (inited) return;
    for (&handles) |*h| h.used = false;
    inited = true;
}

/// Allocate a fresh handle.
pub fn create() ?*Handle {
    ensureInit();
    for (&handles) |*h| {
        if (!h.used) {
            h.used = true;
            h.count = 0;
            return h;
        }
    }
    return null;
}

/// Free every handle.
pub fn reset() void {
    for (&handles) |*h| h.used = false;
    inited = true;
}

/// Free a handle that `create` gave out, with all its protocols.
pub fn destroy(h: *Handle) void {
    std.debug.assert(isValid(h));
    h.used = false;
    h.count = 0;
}

fn guidBytes(g: *const uefi.Guid) *const [16]u8 {
    return @ptrCast(g);
}

/// Install `interface` for `guid` on `handle` (creating a handle if null).
/// Returns the handle the interface landed on, or null if full.
pub fn install(handle: ?*Handle, guid: *const uefi.Guid, interface: *anyopaque) ?*Handle {
    const h = handle orelse (create() orelse return null);
    if (h.count >= MAX_PROTOCOLS) return null;
    h.protocols[h.count] = .{ .guid = guidBytes(guid).*, .interface = interface };
    h.count += 1;
    return h;
}

/// Is `h` one of our handles? Validates before dereferencing, since a caller may
/// pass a stale or bogus EFI_HANDLE.
pub fn isValid(h: ?*Handle) bool {
    const p = @intFromPtr(h orelse return false);
    const base = @intFromPtr(&handles[0]);
    const span = @sizeOf(Handle) * MAX_HANDLES;
    if (p < base or p >= base + span) return false;
    if ((p - base) % @sizeOf(Handle) != 0) return false;
    return h.?.used;
}

/// Look up a protocol interface on a specific handle.
pub fn handleProtocol(handle: *Handle, guid: *const uefi.Guid) ?*anyopaque {
    if (!isValid(handle)) return null;
    const want = guidBytes(guid);
    for (handle.protocols[0..handle.count]) |p| {
        if (std.mem.eql(u8, &p.guid, want)) return p.interface;
    }
    return null;
}

/// Find the first handle carrying `guid` and return its interface.
pub fn locateProtocol(guid: *const uefi.Guid) ?*anyopaque {
    ensureInit();
    const want = guidBytes(guid);
    for (&handles) |*h| {
        if (!h.used) continue;
        for (h.protocols[0..h.count]) |p| {
            if (std.mem.eql(u8, &p.guid, want)) return p.interface;
        }
    }
    return null;
}

/// Fill `buf` with the handles carrying `guid`. Returns the count (which may
/// exceed buf.len, in which case buf is filled up to its length).
pub fn locateHandles(guid: *const uefi.Guid, buf: []*Handle) usize {
    ensureInit();
    const want = guidBytes(guid);
    var n: usize = 0;
    for (&handles) |*h| {
        if (!h.used) continue;
        for (h.protocols[0..h.count]) |p| {
            if (std.mem.eql(u8, &p.guid, want)) {
                if (n < buf.len) buf[n] = h;
                n += 1;
                break;
            }
        }
    }
    return n;
}

/// Fill `buf` with every handle. Returns the count, as locateHandles does.
pub fn allHandles(buf: []*Handle) usize {
    ensureInit();
    var n: usize = 0;
    for (&handles) |*h| {
        if (!h.used) continue;
        if (n < buf.len) buf[n] = h;
        n += 1;
    }
    return n;
}

pub const max_protocols = MAX_PROTOCOLS;

/// True when `h` carries `interface` for `guid`.
pub fn has(h: *Handle, guid: *const uefi.Guid, interface: *anyopaque) bool {
    if (!isValid(h)) return false;
    for (h.protocols[0..h.count]) |p| {
        if (std.mem.eql(u8, &p.guid, guidBytes(guid)) and p.interface == interface) return true;
    }
    return false;
}

/// Remove `interface` for `guid` from `h`. False when `h` does not carry it.
pub fn uninstall(h: *Handle, guid: *const uefi.Guid, interface: *anyopaque) bool {
    if (!isValid(h)) return false;
    for (h.protocols[0..h.count], 0..) |p, i| {
        if (!std.mem.eql(u8, &p.guid, guidBytes(guid)) or p.interface != interface) continue;
        std.mem.copyForwards(ProtocolEntry, h.protocols[i .. h.count - 1], h.protocols[i + 1 .. h.count]);
        h.count -= 1;
        return true;
    }
    return false;
}

/// The protocols on `handle`, or null for a handle that is not valid.
pub fn protocols(handle: *Handle) ?[]const ProtocolEntry {
    if (!isValid(handle)) return null;
    return handle.protocols[0..handle.count];
}

/// The handle at `addr`, or null when `addr` is not one of our handles. It
/// checks the address before the cast, so a bad pointer from an app is safe.
pub fn fromAddress(addr: usize) ?*Handle {
    const base = @intFromPtr(&handles[0]);
    if (addr < base or addr >= base + @sizeOf(Handle) * MAX_HANDLES) return null;
    if ((addr - base) % @sizeOf(Handle) != 0) return null;
    const h: *Handle = @ptrFromInt(addr);
    return if (h.used) h else null;
}

const testing = std.testing;
const guid_a = uefi.Guid{ .time_low = 1, .time_mid = 0, .time_high_and_version = 0, .clock_seq_high_and_reserved = 0, .clock_seq_low = 0, .node = @splat(0) };
const guid_b = uefi.Guid{ .time_low = 2, .time_mid = 0, .time_high_and_version = 0, .clock_seq_high_and_reserved = 0, .clock_seq_low = 0, .node = @splat(0) };

test "an uninstalled protocol is gone and the others stay" {
    reset();
    var a: u32 = 1;
    var b: u32 = 2;
    const h = install(null, &guid_a, &a).?;
    _ = install(h, &guid_b, &b).?;
    try testing.expect(uninstall(h, &guid_a, &a));
    try testing.expectEqual(@as(?*anyopaque, null), handleProtocol(h, &guid_a));
    try testing.expectEqual(@as(?*anyopaque, &b), handleProtocol(h, &guid_b));
    try testing.expectEqual(@as(usize, 1), protocols(h).?.len);
}

test "an uninstall with another interface fails" {
    reset();
    var a: u32 = 1;
    var b: u32 = 2;
    const h = install(null, &guid_a, &a).?;
    try testing.expect(!uninstall(h, &guid_a, &b));
    try testing.expect(has(h, &guid_a, &a));
    try testing.expect(!has(h, &guid_b, &a));
}
