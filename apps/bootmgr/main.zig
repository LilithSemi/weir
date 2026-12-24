//! The Weir Boot Manager. It lists the boot options and boots the one that
//! the user selects, in place. When the image returns, the list shows again.
//! ESC goes back to the firmware, which goes on with its boot order.

const std = @import("std");
const uefi = @import("uefi");
const start = @import("start");
const load_option = @import("load_option");
const devpath = start.devpath;
const menu_mod = @import("menu.zig");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

const efi = std.os.uefi;
const Status = efi.Status;
const BootServices = efi.tables.BootServices;
const RuntimeServices = efi.tables.RuntimeServices;
const Menu = menu_mod.Menu;
const global = &efi.tables.global_variable;

const removable_path = std.unicode.utf8ToUtf16LeStringLiteral("\\EFI\\BOOT\\BOOTRISCV64.EFI");
const shell_path = std.unicode.utf8ToUtf16LeStringLiteral("\\EFI\\apps\\shell.efi");
const boot_current = std.unicode.utf8ToUtf16LeStringLiteral("BootCurrent");
const max_fs = 16;

const ready_to_boot = efi.Guid{
    .time_low = 0x7ce88fb3,
    .time_mid = 0x4bd7,
    .time_high_and_version = 0x4679,
    .clock_seq_high_and_reserved = 0x87,
    .clock_seq_low = 0xa8,
    .node = .{ 0xa8, 0xd8, 0xde, 0xe5, 0x0d, 0x2b },
};

var menu: Menu = .{};
var option_buf: [4096]u8 align(8) = undefined;
var order_buf: [4096]u8 align(8) = undefined;
// The image reads its load options while it runs. The copy is aligned for UCS-2.
var options_copy: [4096]u8 align(8) = undefined;
var path_buf: [1024]u8 align(8) = undefined;
var fs_handles: [max_fs]efi.Handle = undefined;
// The BootCurrent of this app, given back when an entry returns. With none,
// the app deletes BootCurrent.
var own_current: ?[2]u8 = null;

pub fn main() Status {
    const out = uefi.init();
    const st = efi.system_table;
    const bs = st.boot_services orelse return .aborted;
    const rs = st.runtime_services;
    const con_in = st.con_in orelse return .aborted;
    const li = (bs.handleProtocol(efi.protocol.LoadedImage, efi.handle) catch null) orelse return .aborted;
    const home = li.device_handle orelse return .aborted;
    var current: [2]u8 = undefined;
    if (rs.getVariable(boot_current, global, &current) catch null) |v| {
        if (v[0].len == 2) own_current = current;
    }
    while (true) {
        build(bs, rs);
        draw(out);
        switch (waitAction(bs, con_in, out)) {
            .leave => return .success,
            .boot => |i| boot(out, bs, rs, home, menu.items[i].kind),
            .none, .redraw => unreachable,
        }
    }
}

fn build(bs: *BootServices, rs: *RuntimeServices) void {
    menu = .{};
    const boot_order = std.unicode.utf8ToUtf16LeStringLiteral("BootOrder");
    if (rs.getVariable(boot_order, global, &order_buf) catch null) |v| {
        var i: usize = 0;
        while (v[0].len - i >= 2 and menu.count < menu_mod.max_items - 1) : (i += 2) {
            const num = std.mem.readInt(u16, v[0][i..][0..2], .little);
            const opt = readOption(rs, num) orelse continue;
            if (!opt.isActive() or opt.isHidden()) continue;
            var text: [64]u8 = undefined;
            _ = menu.add(.{ .option = num }, opt.descriptionAscii(&text));
        }
    }
    const handles = bs.locateHandleBuffer(.{ .by_protocol = &efi.protocol.SimpleFileSystem.guid }) catch null;
    defer if (handles) |h| bs.freePool(@ptrCast(@alignCast(h.ptr))) catch {};
    var count: usize = 0;
    for (handles orelse &.{}, 0..) |h, n| {
        if (count == max_fs or menu.count == menu_mod.max_items - 1 or !hasFile(bs, h, removable_path)) continue;
        fs_handles[count] = h;
        var label: [64]u8 = undefined;
        _ = menu.add(.{ .removable = count }, std.fmt.bufPrint(&label, "fs{d}: \\EFI\\BOOT\\BOOTRISCV64.EFI", .{n}) catch "removable media");
        count += 1;
    }
    _ = menu.add(.shell, "Weir Shell");
}

fn draw(out: *std.Io.Writer) void {
    out.writeAll("Weir Boot Manager\n") catch {};
    for (menu.items[0..menu.count], 0..) |*item, i| {
        out.print("{s} {s}\n", .{ if (i == menu.selected) ">" else " ", item.text() }) catch {};
    }
    out.writeAll("Up and down select, Enter boots, ESC leaves\n") catch {};
}

/// Draws the list again over the old one, with ANSI cursor movement.
fn redraw(out: *std.Io.Writer) void {
    out.print("\x1b[{d}A\x1b[J", .{menu.count + 2}) catch {};
    draw(out);
}

fn waitAction(bs: *BootServices, con_in: *efi.protocol.SimpleTextInput, out: *std.Io.Writer) menu_mod.Action {
    const wait = [_]efi.Event{con_in.wait_for_key};
    while (true) {
        _ = bs.waitForEvent(&wait) catch return .leave;
        const key = con_in.readKeyStroke() catch continue;
        switch (menu.press(key.scan_code, key.unicode_char)) {
            .none => {},
            .redraw => redraw(out),
            else => |action| return action,
        }
    }
}

fn readOption(rs: *RuntimeServices, num: u16) ?load_option.Option {
    var name: load_option.Name = undefined;
    const v = (rs.getVariable(load_option.varName("Boot", num, &name), global, &option_buf) catch null) orelse return null;
    return load_option.parse(v[0]) catch null;
}

fn hasFile(bs: *BootServices, h: efi.Handle, path: [*:0]const u16) bool {
    const fs = (bs.handleProtocol(efi.protocol.SimpleFileSystem, h) catch null) orelse return false;
    const root = fs.openVolume() catch return false;
    defer root.close() catch {};
    const f = root.open(path, .read, .{}) catch return false;
    f.close() catch {};
    return true;
}

fn boot(out: *std.Io.Writer, bs: *BootServices, rs: *RuntimeServices, home: efi.Handle, kind: menu_mod.Kind) void {
    switch (kind) {
        .option => |num| bootOption(out, bs, rs, num),
        .removable => |i| bootFile(out, bs, fs_handles[i], removable_path),
        .shell => bootFile(out, bs, home, shell_path),
    }
}

fn bootFile(out: *std.Io.Writer, bs: *BootServices, volume: efi.Handle, path: [:0]const u16) void {
    const dp = start.filePath(bs, volume, path) catch |err| {
        out.print("bootmgr: no device path for the file, {t}\n", .{err}) catch {};
        return;
    };
    startEntry(out, bs, dp, &.{});
}

fn bootOption(out: *std.Io.Writer, bs: *BootServices, rs: *RuntimeServices, num: u16) void {
    const opt = readOption(rs, num) orelse {
        out.print("bootmgr: Boot{X:0>4} cannot be read\n", .{num}) catch {};
        return;
    };
    const dp = optionPath(bs, opt.file_path_list) orelse {
        out.print("bootmgr: no volume has the device of Boot{X:0>4}\n", .{num}) catch {};
        return;
    };
    const extra = opt.optional_data;
    @memcpy(options_copy[0..extra.len], extra);
    const value = std.mem.toBytes(std.mem.nativeToLittle(u16, num));
    setCurrent(rs, &value);
    startEntry(out, bs, dp, options_copy[0..extra.len]);
    setCurrent(rs, if (own_current) |*c| c else &.{});
}

/// Writes BootCurrent. An empty value deletes it.
fn setCurrent(rs: *RuntimeServices, value: []const u8) void {
    rs.setVariable(boot_current, global, .{ .bootservice_access = true, .runtime_access = true }, value) catch {};
}

/// The full device path of an option. A short Hard Drive path, as efibootmgr
/// writes it, gets the path of the volume that has the partition.
fn optionPath(bs: *BootServices, list: []const u8) ?*const efi.protocol.DevicePath {
    const sig = devpath.shortHardDrive(list) orelse {
        _ = devpath.join(list, &.{}, &path_buf) orelse return null;
        return @ptrCast(&path_buf);
    };
    const handles = bs.locateHandleBuffer(.{ .by_protocol = &efi.protocol.SimpleFileSystem.guid }) catch null;
    defer if (handles) |h| bs.freePool(@ptrCast(@alignCast(h.ptr))) catch {};
    for (handles orelse &.{}) |h| {
        const dp = (bs.handleProtocol(efi.protocol.DevicePath, h) catch null) orelse continue;
        const nodes = devpath.instance(@ptrCast(dp), path_buf.len) orelse continue;
        if (!devpath.hasHardDrive(nodes, &sig)) continue;
        _ = devpath.join(nodes, list[42..], &path_buf) orelse return null;
        return @ptrCast(&path_buf);
    }
    return null;
}

fn readyNotify(_: efi.Event, _: *anyopaque) callconv(efi.cc) void {}

/// Signals the ReadyToBoot event group, as EDK2 does before it boots an option.
fn signalReadyToBoot(bs: *BootServices) void {
    var ctx: u8 = 0;
    var event: efi.Event = undefined;
    if (bs._createEventEx(0x200, 8, &readyNotify, &ctx, &ready_to_boot, &event) != .success) return;
    bs.signalEvent(event) catch {};
    bs.closeEvent(event) catch {};
}

fn startEntry(out: *std.Io.Writer, bs: *BootServices, dp: *const efi.protocol.DevicePath, load_options: []const u8) void {
    signalReadyToBoot(bs);
    const status = start.run(bs, dp, .{ .load_options = load_options }) catch |err| {
        out.print("bootmgr: the image did not start, {t}\n", .{err}) catch {};
        return;
    };
    out.print("bootmgr: the image returned {s}\n", .{std.enums.tagName(Status, status) orelse "unknown"}) catch {};
}
