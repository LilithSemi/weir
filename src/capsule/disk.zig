//! Capsules on the ESP. When OsIndications asks for them, Weir applies each
//! file in \EFI\UpdateCapsule, deletes it, then resets the board.

const std = @import("std");
const storage = @import("../block/storage.zig");
const block = @import("../block/block.zig");
const gpt = @import("../block/gpt.zig");
const fat = @import("../fs/fat.zig");
const console = @import("../console/console.zig");
const mem = @import("../mem.zig");
const vars = @import("../boot/vars.zig");
const reset = @import("../sbi/reset.zig");
const apply = @import("apply.zig");

const dir_path = "\\EFI\\UpdateCapsule";
const max_files = 8;

const Name = struct { bytes: [255]u8 = undefined, len: usize = 0 };

// The partition keeps a pointer to the device, so the device must stay.
var dev: block.Device = undefined; // zippy:ignore unsafe_undefined
var names: [max_files]Name = @splat(.{});

pub fn run() void {
    if (apply.region == null) return;
    if (!vars.takeCapsuleOnDisk()) return;
    console.out.writeAll("[capsule] OsIndications asks for the capsules on the ESP\n") catch {};
    if (!storage.init()) {
        console.out.writeAll("[capsule] no block device\n") catch {};
        return;
    }
    var tried: usize = 0;
    for (storage.devices()) |sd| {
        dev = sd.dev;
        const part = gpt.findEsp(&dev) orelse continue;
        _ = fat.mount(part) orelse continue;
        tried += runVolume();
    }
    if (tried == 0) {
        console.out.writeAll("[capsule] no capsule on the ESP\n") catch {};
        return;
    }
    console.out.print("[capsule] {d} capsules done, reset\n", .{tried}) catch {};
    reset.reboot(.cold);
}

/// Applies and deletes the capsules of the mounted volume in name order.
/// Gives the number of files it applied.
fn runVolume() usize {
    var ent: fat.DirEnt = .{};
    var parts = std.mem.tokenizeScalar(u8, dir_path, '\\');
    var loc = fat.rootLoc();
    while (parts.next()) |part| {
        if (!fat.lookupComponent(loc, part, &ent) or !ent.is_dir) return 0;
        loc = .{ .root16 = false, .cluster = ent.cluster };
    }

    var count: usize = 0;
    var index: usize = 0;
    while (fat.enumerate(loc, index, &ent)) : (index += 1) {
        if (ent.is_dir) continue;
        if (count == max_files) {
            console.out.print("[capsule] more than {d} files, the others wait\n", .{max_files}) catch {};
            break;
        }
        const units = ent.name_units - 1;
        if (units > names[count].bytes.len) continue;
        for (ent.name[0..units], names[count].bytes[0..units]) |u, *b| b.* = if (u < 0x80) @intCast(u) else '?';
        names[count].len = units;
        count += 1;
    }
    std.mem.sort(Name, names[0..count], {}, lessThan);

    const end = mem.usable_end;
    const room = if (mem.kernel_read_base < end) @min(mem.kernel_read_size, end - mem.kernel_read_base) else 0;
    const staging = @as([*]u8, @ptrFromInt(mem.kernel_read_base))[0..room];
    var tried: usize = 0;
    for (names[0..count]) |*name| {
        var path_buf: [dir_path.len + 1 + 255]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}\\{s}", .{ dir_path, name.bytes[0..name.len] }) catch continue;
        const size = fat.fileSize(path) orelse continue;
        if (size > staging.len) {
            console.out.print("[capsule] {s} is larger than {d} bytes, skipped\n", .{ path, staging.len }) catch {};
            continue;
        }
        const got = fat.readFile(path, staging) orelse 0;
        if (got != size) {
            console.out.print("[capsule] cannot read {s}\n", .{path}) catch {};
            continue;
        }
        console.out.print("[capsule] apply {s}\n", .{path}) catch {};
        _ = apply.apply(staging[0..size], .disk);
        // A failed capsule stays in WeirCapsuleResult. It must not come back.
        if (!fat.deleteFile(path)) console.out.print("[capsule] cannot delete {s}\n", .{path}) catch {};
        tried += 1;
    }
    return tried;
}

fn lessThan(_: void, a: Name, b: Name) bool {
    return std.ascii.lessThanIgnoreCase(a.bytes[0..a.len], b.bytes[0..b.len]);
}
