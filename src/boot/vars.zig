//! The EFI global variables of the boot manager. The firmware runs in M-mode,
//! so these calls go to the variable store directly.

const std = @import("std");
const var_store = @import("../var/store.zig");
const console = @import("../console/console.zig");
const load_option = @import("load_option.zig");
const capsule = @import("../capsule/apply.zig");

/// The EFI global variable GUID 8be4df61-93ca-11d2-aa0d-00e098032b8c, in EFI byte order.
pub const global_guid = [16]u8{ 0x61, 0xdf, 0xe4, 0x8b, 0xca, 0x93, 0xd2, 0x11, 0xaa, 0x0d, 0x00, 0xe0, 0x98, 0x03, 0x2b, 0x8c };

/// Boot service and runtime access, in RAM only.
pub const volatile_attributes: u32 = 0x6;
/// Non-volatile, with boot service and runtime access.
pub const stored_attributes: u32 = 0x7;

const boot_to_fw_ui: u64 = 0x1;
const file_capsule_delivery: u64 = 0x4;

pub const Value = struct { data: []u8, attributes: u32 };

pub fn available() bool {
    return var_store.available();
}

pub fn wide(comptime s: []const u8) [*:0]const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(s);
}

/// Reads the global variable `name` into `buf`. Null when it does not exist or does not fit.
pub fn read(name: [*:0]const u16, buf: []u8) ?Value {
    var attributes: u32 = 0;
    var size = buf.len;
    return switch (var_store.get(name, &global_guid, &attributes, &size, buf.ptr)) {
        .success => .{ .data = buf[0..size], .attributes = attributes },
        else => null,
    };
}

/// Writes the global variable `name`. A board with no store writes nothing.
pub fn write(name: [*:0]const u16, attributes: u32, data: []const u8) bool {
    if (!var_store.available()) return false;
    const result = var_store.set(name, &global_guid, attributes, data.len, data.ptr);
    if (result == .success) return true;
    console.err.print("[boot] a boot variable write failed, {s}\n", .{@tagName(result)}) catch {};
    return false;
}

pub fn remove(name: [*:0]const u16) void {
    const result = var_store.set(name, &global_guid, 0, 0, null);
    if (result == .success or result == .not_found) return;
    console.err.print("[boot] a boot variable delete failed, {s}\n", .{@tagName(result)}) catch {};
}

/// Tells the OS that Weir can boot to firmware setup, and that it applies
/// capsules on the ESP when it has a firmware region. Only a board with a store
/// keeps OsIndications over a reboot, so a board without one tells nothing.
pub fn publishOsIndicationsSupported() void {
    if (!var_store.available()) return;
    const bits = boot_to_fw_ui | if (capsule.region != null) file_capsule_delivery else 0;
    const value = std.mem.toBytes(std.mem.nativeToLittle(u64, bits));
    _ = write(wide("OsIndicationsSupported"), volatile_attributes, &value);
}

/// True when OsIndications asks for firmware setup. Weir clears the bit before
/// it acts, as UEFI says, and deletes the variable when no bit is left.
pub fn takeFirmwareSetup() bool {
    return takeIndication(boot_to_fw_ui);
}

/// True when OsIndications asks Weir to apply the capsules on the ESP. Weir
/// clears the bit first, so a capsule that resets the board does not loop.
pub fn takeCapsuleOnDisk() bool {
    return takeIndication(file_capsule_delivery);
}

fn takeIndication(bit: u64) bool {
    const name = wide("OsIndications");
    var buf: [8]u8 = undefined;
    const value = read(name, &buf) orelse return false;
    if (value.data.len != 8) return false;
    const bits = std.mem.readInt(u64, value.data[0..8], .little);
    if (bits & bit == 0) return false;
    const rest = bits & ~bit;
    if (rest == 0) {
        remove(name);
    } else {
        const data = std.mem.toBytes(std.mem.nativeToLittle(u64, rest));
        _ = write(name, value.attributes, &data);
    }
    return true;
}

pub const option_max = 4096;

// One Boot#### at a time. A caller copies what it keeps.
var option_buf: [option_max]u8 = undefined;

/// The data of Boot#### `num`, or null when it does not exist. The bytes stay
/// valid until the next call.
pub fn readOption(num: u16) ?[]const u8 {
    var name: load_option.Name = undefined;
    const value = read(load_option.varName("Boot", num, &name), &option_buf) orelse return null;
    return value.data;
}

/// The seconds that Weir waits for a key at boot. 0 when Timeout is not set.
pub fn timeout() u16 {
    var buf: [2]u8 = undefined;
    const value = read(wide("Timeout"), &buf) orelse return 0;
    if (value.data.len != 2) return 0;
    return std.mem.readInt(u16, value.data[0..2], .little);
}

/// Gives the number in BootNext and deletes it, so its option boots once.
pub fn takeBootNext() ?u16 {
    const name = wide("BootNext");
    var buf: [8]u8 = undefined;
    var attributes: u32 = 0;
    var size = buf.len;
    const result = var_store.get(name, &global_guid, &attributes, &size, buf[0..].ptr);
    if (result == .not_found) return null;
    remove(name);
    if (result != .success or size != 2) {
        console.err.print("[boot] BootNext is not valid, deleted\n", .{}) catch {};
        return null;
    }
    const num = std.mem.readInt(u16, buf[0..2], .little);
    console.out.print("[boot] BootNext is Boot{X:0>4}\n", .{num}) catch {};
    return num;
}

/// The data of BootOrder in `buf`. A BootOrder that does not fit reads as empty.
pub fn readBootOrder(buf: []u8) []const u8 {
    var attributes: u32 = 0;
    var size = buf.len;
    switch (var_store.get(wide("BootOrder"), &global_guid, &attributes, &size, buf.ptr)) {
        .success => return buf[0..size],
        .not_found => {},
        else => |r| console.err.print("[boot] BootOrder is not readable, {s}\n", .{@tagName(r)}) catch {},
    }
    return &.{};
}

pub fn setBootCurrent(num: u16) void {
    const data = std.mem.toBytes(std.mem.nativeToLittle(u16, num));
    _ = write(wide("BootCurrent"), volatile_attributes, &data);
}

pub fn clearBootCurrent() void {
    remove(wide("BootCurrent"));
}

const max_name_units = 256;
const max_option_scan = 0x100;

/// A cap on the names that one step of the walk reads.
const names_max = 4096;

/// Walks the names of the global variables in the store.
pub const Names = struct {
    units: [max_name_units]u16 = undefined,
    guid: [16]u8 = @splat(0),
    started: bool = false,

    /// The next name, or null at the end of the store.
    pub fn next(it: *Names) ?[:0]const u16 {
        if (!it.started) {
            it.units[0] = 0;
            it.started = true;
        }
        for (0..names_max) |_| {
            var size: usize = it.units.len * 2;
            if (var_store.next(&size, @ptrCast(&it.units), &it.guid) != .success) return null;
            if (!std.mem.eql(u8, &it.guid, &global_guid)) continue;
            if (size < 2) return null;
            return it.units[0 .. size / 2 - 1 :0];
        }
        return null;
    }
};

/// The number of the Boot#### option whose FilePathList is `path_list`.
pub fn findOption(path_list: []const u8) ?u16 {
    var names: Names = .{};
    while (names.next()) |name| {
        const num = load_option.varNumber("Boot", name) orelse continue;
        const data = readOption(num) orelse continue;
        const opt = load_option.parse(data) catch continue;
        if (std.mem.eql(u8, opt.file_path_list, path_list)) return num;
    }
    return null;
}

/// The lowest Boot#### number that no variable has.
pub fn freeOption() ?u16 {
    var num: u16 = 0;
    while (num < max_option_scan) : (num += 1) {
        var name: load_option.Name = undefined;
        var size: usize = 0;
        if (var_store.get(load_option.varName("Boot", num, &name), &global_guid, null, &size, null) == .not_found) return num;
    }
    return null;
}

/// True when Boot#### `num` holds `data` and is stored with runtime access.
pub fn optionEquals(num: u16, data: []const u8) bool {
    var name: load_option.Name = undefined;
    const value = read(load_option.varName("Boot", num, &name), &option_buf) orelse return false;
    return value.attributes == stored_attributes and std.mem.eql(u8, value.data, data);
}
