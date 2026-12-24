//! The EFI global variables of the boot manager. The firmware runs in M-mode,
//! so these calls go to the variable store directly.

const std = @import("std");
const var_store = @import("../var/store.zig");
const console = @import("../console/console.zig");

/// The EFI global variable GUID 8be4df61-93ca-11d2-aa0d-00e098032b8c, in EFI byte order.
pub const global_guid = [16]u8{ 0x61, 0xdf, 0xe4, 0x8b, 0xca, 0x93, 0xd2, 0x11, 0xaa, 0x0d, 0x00, 0xe0, 0x98, 0x03, 0x2b, 0x8c };

/// Boot service and runtime access, in RAM only.
pub const volatile_attributes: u32 = 0x6;
/// Non-volatile, with boot service and runtime access.
pub const stored_attributes: u32 = 0x7;

const boot_to_fw_ui: u64 = 0x1;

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

/// Tells the OS that Weir can boot to firmware setup. Only a board with a store
/// keeps OsIndications over a reboot, so a board without one tells nothing.
pub fn publishOsIndicationsSupported() void {
    if (!var_store.available()) return;
    const value = std.mem.toBytes(std.mem.nativeToLittle(u64, boot_to_fw_ui));
    _ = write(wide("OsIndicationsSupported"), volatile_attributes, &value);
}

/// True when OsIndications asks for firmware setup. Weir clears the bit before
/// it acts, as UEFI says, and deletes the variable when no bit is left.
pub fn takeFirmwareSetup() bool {
    const name = wide("OsIndications");
    var buf: [8]u8 = undefined;
    const value = read(name, &buf) orelse return false;
    if (value.data.len != 8) return false;
    const bits = std.mem.readInt(u64, value.data[0..8], .little);
    if (bits & boot_to_fw_ui == 0) return false;
    const rest = bits & ~boot_to_fw_ui;
    if (rest == 0) {
        remove(name);
    } else {
        const data = std.mem.toBytes(std.mem.nativeToLittle(u64, rest));
        _ = write(name, value.attributes, &data);
    }
    return true;
}
