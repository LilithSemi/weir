//! The images that LoadImage loads. Each slot keeps the state of one image from
//! LoadImage to UnloadImage. The running images make a chain: each one started
//! the next with StartImage, and only the last one can call Exit.

const std = @import("std");
const uefi = std.os.uefi;
const handledb = @import("handledb.zig");
const image_ctx = @import("image_ctx.zig");

pub const max_slots = 4;
/// Room for one file path node of 256 UCS-2 units and the end node.
pub const file_path_max = 520;

pub const Slot = struct {
    used: bool = false,
    handle: ?*handledb.Handle = null,
    entry: usize = 0,
    block_start: usize = 0,
    block_end: usize = 0,
    started: bool = false,
    running: bool = false,
    /// The image that called StartImage for this one.
    caller: ?*Slot = null,
    ctx: image_ctx.Context = undefined, // zippy:ignore unsafe_undefined
    exit_data_size: usize = 0,
    exit_data: ?*const anyopaque = null,
    file_path: [file_path_max]u8 align(8) = undefined, // zippy:ignore unsafe_undefined
    li: uefi.protocol.LoadedImage = undefined, // zippy:ignore unsafe_undefined

    /// True when `addr` is in the block of the image.
    pub fn holds(s: *const Slot, addr: usize) bool {
        return addr >= s.block_start and addr < s.block_end;
    }

    /// True when an event closes on the unload of `s`: `s` made the event, or
    /// its notify function is in the block of `s`.
    pub fn ownsEvent(s: *const Slot, owner: ?*const Slot, notify: ?usize) bool {
        if (owner == s) return true;
        return if (notify) |f| s.holds(f) else false;
    }
};

pub const Unload = enum { free, running, resident };

const subsystem_boot_driver = 11;
const subsystem_runtime_driver = 12;

/// What UnloadImage does with an image. A started driver can have left
/// protocols that point into its image, so its block stays.
pub fn unloadRule(running: bool, started: bool, subsystem: ?u16) Unload {
    if (running) return .running;
    const driver = subsystem == subsystem_boot_driver or subsystem == subsystem_runtime_driver;
    return if (started and driver) .resident else .free;
}

/// The Subsystem field of the PE headers at the start of a loaded image, or
/// null when the headers are not in `image`.
pub fn peSubsystem(image: []const u8) ?u16 {
    if (image.len < 0x40 or image[0] != 'M' or image[1] != 'Z') return null;
    const pe_at = std.mem.readInt(u32, image[0x3c..0x40], .little);
    // The signature, the 20 byte file header, then Subsystem at 68 in the
    // optional header.
    const at = std.math.add(usize, pe_at, 4 + 20 + 68) catch return null;
    if (at + 2 > image.len or !std.mem.eql(u8, image[pe_at..][0..4], "PE\x00\x00")) return null;
    return std.mem.readInt(u16, image[at..][0..2], .little);
}

pub const Table = struct {
    slots: [max_slots]Slot = @splat(.{}),
    /// The last image in the running chain, or null when no loaded image runs.
    current: ?*Slot = null,

    pub fn reset(t: *Table) void {
        for (&t.slots) |*s| s.used = false;
        t.current = null;
    }

    /// Takes a free slot and a new handle for it.
    pub fn claim(t: *Table) ?*Slot {
        for (&t.slots) |*s| {
            if (s.used) continue;
            const h = handledb.create() orelse return null;
            s.* = .{ .used = true, .handle = h };
            return s;
        }
        return null;
    }

    pub fn find(t: *Table, h: *handledb.Handle) ?*Slot {
        for (&t.slots) |*s| {
            if (s.used and s.handle == h) return s;
        }
        return null;
    }

    /// The slot of the handle at `addr`. An address from an app that is not a
    /// handle gives null, before any cast.
    pub fn findAddress(t: *Table, addr: usize) ?*Slot {
        return t.find(handledb.fromAddress(addr) orelse return null);
    }

    /// Frees the slot and its handle. The slot must not run.
    pub fn release(t: *Table, s: *Slot) void {
        std.debug.assert(s.used and !s.running and t.current != s);
        if (s.handle) |h| handledb.destroy(h);
        s.used = false;
        s.handle = null;
    }

    /// Adds `s` to the end of the running chain.
    pub fn enter(t: *Table, s: *Slot) void {
        std.debug.assert(s.used and !s.started);
        s.started = true;
        s.running = true;
        s.caller = t.current;
        t.current = s;
    }

    /// Removes `s` from the end of the running chain.
    pub fn leave(t: *Table, s: *Slot) void {
        std.debug.assert(t.current == s and s.running);
        s.running = false;
        t.current = s.caller;
        s.caller = null;
    }

    /// The slot that Exit for `h` returns from: the last running image, if it
    /// has the handle `h`.
    pub fn exiting(t: *Table, h: *handledb.Handle) ?*Slot {
        const s = t.current orelse return null;
        return if (s.handle == h) s else null;
    }
};

const testing = std.testing;

test "one app that runs ten times does not use up the slots" {
    var t: Table = .{};
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const s = t.claim() orelse return error.TestUnexpectedResult;
        t.enter(s);
        t.leave(s);
        t.release(s);
    }
    var used: usize = 0;
    for (t.slots) |s| used += @intFromBool(s.used);
    try testing.expectEqual(@as(usize, 0), used);
}

test "the slots run out at max_slots and a release frees one" {
    var t: Table = .{};
    var held: [max_slots]*Slot = undefined;
    for (&held) |*h| h.* = t.claim() orelse return error.TestUnexpectedResult;
    try testing.expect(t.claim() == null);
    t.release(held[1]);
    const again = t.claim() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(held[1], again);
    for (held) |s| t.release(s);
}

test "only the last running image can exit" {
    var t: Table = .{};
    const shell = t.claim().?;
    const app = t.claim().?;
    defer {
        t.release(app);
        t.release(shell);
    }
    try testing.expect(t.exiting(shell.handle.?) == null);
    t.enter(shell);
    try testing.expectEqual(shell, t.exiting(shell.handle.?).?);
    t.enter(app);
    try testing.expect(t.exiting(shell.handle.?) == null);
    try testing.expectEqual(app, t.exiting(app.handle.?).?);
    t.leave(app);
    try testing.expectEqual(shell, t.current.?);
    try testing.expectEqual(shell, t.exiting(shell.handle.?).?);
    t.leave(shell);
    try testing.expect(t.current == null);
}

test "find gives the slot of a handle and nothing after release" {
    var t: Table = .{};
    const s = t.claim().?;
    const h = s.handle.?;
    try testing.expectEqual(s, t.find(h).?);
    t.release(s);
    try testing.expect(t.find(h) == null);
}

test "a bad handle address finds no slot" {
    var t: Table = .{};
    const s = t.claim().?;
    const addr = @intFromPtr(s.handle.?);
    try testing.expectEqual(s, t.findAddress(addr).?);
    try testing.expect(t.findAddress(addr + 1) == null);
    try testing.expect(t.findAddress(0) == null);
    try testing.expect(t.findAddress(@intFromPtr(&t)) == null);
    t.release(s);
    try testing.expect(t.findAddress(addr) == null);
}

test "a started driver stays and an app or an unstarted driver is freed" {
    try testing.expectEqual(Unload.running, unloadRule(true, true, 10));
    try testing.expectEqual(Unload.free, unloadRule(false, true, 10));
    try testing.expectEqual(Unload.resident, unloadRule(false, true, 11));
    try testing.expectEqual(Unload.resident, unloadRule(false, true, 12));
    try testing.expectEqual(Unload.free, unloadRule(false, false, 11));
    try testing.expectEqual(Unload.free, unloadRule(false, true, null));
}

fn peImage(subsystem: u16) [0x200]u8 {
    var image: [0x200]u8 = @splat(0);
    image[0] = 'M';
    image[1] = 'Z';
    std.mem.writeInt(u32, image[0x3c..0x40], 0x80, .little);
    @memcpy(image[0x80..0x84], "PE\x00\x00");
    std.mem.writeInt(u16, image[0x80 + 4 + 20 + 68 ..][0..2], subsystem, .little);
    return image;
}

test "the subsystem comes from the optional header" {
    const image = peImage(11);
    try testing.expectEqual(@as(?u16, 11), peSubsystem(&image));
}

test "bad pe headers give no subsystem" {
    var image = peImage(10);
    image[0x80] = 'X';
    try testing.expectEqual(@as(?u16, null), peSubsystem(&image));
    image = peImage(10);
    std.mem.writeInt(u32, image[0x3c..0x40], 0x1f0, .little);
    try testing.expectEqual(@as(?u16, null), peSubsystem(&image));
    try testing.expectEqual(@as(?u16, null), peSubsystem(image[0..0x20]));
}

test "a slot holds the addresses of its block only" {
    const s: Slot = .{ .block_start = 0x1000, .block_end = 0x3000 };
    try testing.expect(s.holds(0x1000));
    try testing.expect(s.holds(0x2fff));
    try testing.expect(!s.holds(0x3000));
    try testing.expect(!s.holds(0xfff));
}

test "an unload closes the events of its image and no others" {
    var t: Table = .{};
    const shell = t.claim().?;
    const app = t.claim().?;
    defer {
        t.release(app);
        t.release(shell);
    }
    app.block_start = 0x1000;
    app.block_end = 0x3000;
    // A plain timer event of the app has no notify function.
    try testing.expect(app.ownsEvent(app, null));
    try testing.expect(app.ownsEvent(shell, 0x2000));
    try testing.expect(!app.ownsEvent(shell, null));
    try testing.expect(!app.ownsEvent(null, 0x4000));
    try testing.expect(!shell.ownsEvent(app, null));
}
