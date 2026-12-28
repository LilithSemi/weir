//! Weir Setup. It shows the system facts and edits the boot options and the
//! timeout. The text view is on the console at all times. With a GOP, the app
//! also draws the menu with Phantom.

const std = @import("std");
const uefi = @import("uefi");
const load_option = @import("load_option");
const model = @import("model.zig");
const text = @import("text.zig");
const smbios = model.smbios;
const fdt = model.fdt;
const disks = model.disks;
const devpath = @import("devpath");
const phantom = @import("phantom");
const ui = @import("ui.zig");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;
// The firmware gives no threads and no files.
pub const std_options_debug_threaded_io: ?*std.Io.Threaded = null;
pub const std_options_debug_io: std.Io = std.Io.failing;

const efi = std.os.uefi;
const Status = efi.Status;
const RuntimeServices = efi.tables.RuntimeServices;
const global = &efi.tables.global_variable;
const nv_bs_rt: efi.tables.RuntimeServices.VariableAttributes = .{ .non_volatile = true, .bootservice_access = true, .runtime_access = true };

const smbios3_guid = efi.Guid{
    .time_low = 0xf2fd1544,
    .time_mid = 0x9794,
    .time_high_and_version = 0x4a2c,
    .clock_seq_high_and_reserved = 0x99,
    .clock_seq_low = 0x2e,
    .node = .{ 0xe5, 0xbb, 0xcf, 0x20, 0xe3, 0x94 },
};

var state: model.Model = .{};
var option_buf: [4096]u8 align(8) = undefined;
var order_bytes: [4096]u8 align(8) = undefined;

pub fn main() Status {
    const out = uefi.init();
    const st = efi.system_table;
    const bs = st.boot_services orelse return .aborted;
    const con_in = st.con_in orelse return .aborted;
    systemInfo(&state, bs);
    state.load(store(st.runtime_services));
    text.draw(out, &state);
    key_ctx = .{ .out = out, .rs = st.runtime_services };
    phantom.Uefi.run(efi.pool_allocator, ui.root(&state), .{
        .title = "Weir Setup",
        .app_id = "fwsetup",
        .on_key = onKey,
        .on_key_ctx = &key_ctx,
    }) catch |err| {
        if (err != error.NoGraphicsOutput) out.print("fwsetup: no graphics, {t}\n", .{err}) catch {};
        return runText(out, bs, con_in, st.runtime_services);
    };
    return .success;
}

const KeyCtx = struct { out: *std.Io.Writer, rs: *RuntimeServices };
var key_ctx: KeyCtx = undefined;

/// Takes every key, so the model holds the only cursor and the widgets get none.
fn onKey(ctx: ?*anyopaque, event: phantom.input.KeyEvent) phantom.uefi.KeyVerdict {
    const c: *KeyCtx = @ptrCast(@alignCast(ctx.?));
    if (event.action != .press) return .handled;
    const key = keyFromEvent(event) orelse return .handled;
    if (apply(c.out, c.rs, key)) return .quit;
    ui.follow(&state);
    return .handled;
}

fn keyFromEvent(event: phantom.input.KeyEvent) ?model.Key {
    return switch (event.keysym) {
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        .enter => .enter,
        .escape => .escape,
        .tab => .tab,
        .backspace => .backspace,
        else => {
            const t = event.text orelse return null;
            if (t.len != 1 or t[0] < 0x20 or t[0] > 0x7e) return null;
            return .{ .char = t[0] };
        },
    };
}

/// Reads keys from the console until the user leaves or saves.
pub fn runText(out: *std.Io.Writer, bs: *efi.tables.BootServices, con_in: *efi.protocol.SimpleTextInput, rs: *RuntimeServices) Status {
    const wait = [_]efi.Event{con_in.wait_for_key};
    while (true) {
        _ = bs.waitForEvent(&wait) catch return .aborted;
        const k = con_in.readKeyStroke() catch continue;
        const key = keyFromScan(k.scan_code, k.unicode_char) orelse continue;
        if (apply(out, rs, key)) return .success;
    }
}

/// Runs one key on the model and draws the text view. True when the app must leave.
pub fn apply(out: *std.Io.Writer, rs: *RuntimeServices, key: model.Key) bool {
    switch (state.press(key)) {
        .none, .scroll => return false,
        .redraw => {},
        .leave => return true,
        .discard => state.load(store(rs)),
        .save => {
            if (state.save(store(rs))) |_| {
                out.writeAll("fwsetup: saved, reset\n") catch {};
                rs.resetSystem(.cold, .success, null);
            } else |err| {
                text.draw(out, &state);
                out.print("fwsetup: cannot write {t}\n", .{err}) catch {};
                return false;
            }
        },
    }
    text.draw(out, &state);
    return false;
}

pub fn keyFromScan(scan: u16, char: u16) ?model.Key {
    return switch (scan) {
        0x01 => .up,
        0x02 => .down,
        0x03 => .right,
        0x04 => .left,
        0x17 => .escape,
        0 => model.keyFromChar(char),
        else => null,
    };
}

fn systemInfo(m: *model.Model, bs: *efi.tables.BootServices) void {
    const st = efi.system_table;
    for (st.configuration_table[0..st.number_of_table_entries]) |entry| {
        const ptr: [*]const u8 = @ptrCast(entry.vendor_table);
        if (entry.vendor_guid.eql(smbios3_guid)) {
            const t = smbios.entryTable(ptr[0..0x18]) orelse continue;
            if (t.address == 0) continue;
            const table: [*]const u8 = @ptrFromInt(t.address);
            m.info = smbios.read(table[0..t.len]);
        } else if (entry.vendor_guid.eql(device_tree_guid)) {
            const total = std.mem.readInt(u32, ptr[4..8], .big);
            m.facts = fdt.read(ptr[0..@min(total, fdt_max)], &isa_buf);
        }
    }
    listDisks(m, bs);
}

const device_tree_guid = efi.Guid{
    .time_low = 0xb1b621d5,
    .time_mid = 0xf19c,
    .time_high_and_version = 0x41a5,
    .clock_seq_high_and_reserved = 0x83,
    .clock_seq_low = 0x0b,
    .node = .{ 0xd9, 0x15, 0x2c, 0x69, 0xaa, 0xe0 },
};
const fdt_max = 1 << 20;
const path_max = 4096;
var isa_buf: [512]u8 = undefined;

/// Lists the whole disks. A disk has an ESP when a volume path starts with
/// the disk path.
fn listDisks(m: *model.Model, bs: *efi.tables.BootServices) void {
    var volumes: [16][]const u8 = undefined;
    var volume_count: usize = 0;
    const fs_handles = bs.locateHandleBuffer(.{ .by_protocol = &efi.protocol.SimpleFileSystem.guid }) catch null;
    defer if (fs_handles) |h| bs.freePool(@ptrCast(@alignCast(h.ptr))) catch {};
    for (fs_handles orelse &.{}) |h| {
        if (volume_count == volumes.len) break;
        const dp = (bs.handleProtocol(efi.protocol.DevicePath, h) catch null) orelse continue;
        volumes[volume_count] = devpath.instance(@ptrCast(dp), path_max) orelse continue;
        volume_count += 1;
    }
    const bio_handles = bs.locateHandleBuffer(.{ .by_protocol = &efi.protocol.BlockIo.guid }) catch null;
    defer if (bio_handles) |h| bs.freePool(@ptrCast(@alignCast(h.ptr))) catch {};
    var paths: [32][]const u8 = undefined;
    var medias: [32]*efi.protocol.BlockIo.BlockMedia = undefined;
    var count: usize = 0;
    for (bio_handles orelse &.{}) |h| {
        if (count == paths.len) break;
        const bio = (bs.handleProtocol(efi.protocol.BlockIo, h) catch null) orelse continue;
        if (bio.media.logical_partition or !bio.media.media_present) continue;
        const dp = bs.handleProtocol(efi.protocol.DevicePath, h) catch null;
        paths[count] = if (dp) |p| devpath.instance(@ptrCast(p), path_max) orelse &.{} else &.{};
        medias[count] = bio.media;
        count += 1;
    }
    for (paths[0..count], medias[0..count], 0..) |nodes, media, i| {
        if (m.disk_count == m.disks.len) break;
        if (!disks.isWhole(paths[0..count], i)) continue;
        var esp = false;
        for (volumes[0..volume_count]) |v| esp = esp or disks.onDisk(nodes, v);
        m.disks[m.disk_count] = .{
            .blocks = media.last_block +| 1,
            .block_size = media.block_size,
            .removable = media.removable_media,
            .esp = esp,
        };
        m.disk_count += 1;
    }
}

fn store(rs: *RuntimeServices) model.Store {
    return .{
        .ctx = rs,
        .readOrder = readOrder,
        .readTimeout = readTimeout,
        .readOption = readOption,
        .writeOrder = writeOrder,
        .writeTimeout = writeTimeout,
        .writeBootNext = writeBootNext,
        .writeActive = writeActive,
    };
}

fn services(ctx: *anyopaque) *RuntimeServices {
    return @ptrCast(@alignCast(ctx));
}

const boot_order_name = std.unicode.utf8ToUtf16LeStringLiteral("BootOrder");
const timeout_name = std.unicode.utf8ToUtf16LeStringLiteral("Timeout");
const boot_next_name = std.unicode.utf8ToUtf16LeStringLiteral("BootNext");

/// Reads BootOrder into `out`. `total` is the count in the variable, which
/// can be more than `out` holds.
fn readOrder(ctx: *anyopaque, out: []u16) ?model.Order {
    const v = (services(ctx).getVariable(boot_order_name, global, &order_bytes) catch null) orelse return null;
    const total = v[0].len / 2;
    const n = @min(total, out.len);
    for (out[0..n], 0..) |*num, i| num.* = std.mem.readInt(u16, v[0][i * 2 ..][0..2], .little);
    return .{ .items = out[0..n], .total = total };
}

fn readTimeout(ctx: *anyopaque) ?u16 {
    var buf: [2]u8 = undefined;
    const v = (services(ctx).getVariable(timeout_name, global, &buf) catch null) orelse return null;
    if (v[0].len != 2) return null;
    return std.mem.readInt(u16, &buf, .little);
}

fn readOption(ctx: *anyopaque, num: u16, label: []u8) ?model.OptionInfo {
    var name: load_option.Name = undefined;
    const v = (services(ctx).getVariable(load_option.varName("Boot", num, &name), global, &option_buf) catch null) orelse return null;
    const opt = load_option.parse(v[0]) catch return null;
    return .{ .attributes = opt.attributes, .label = opt.descriptionAscii(label) };
}

fn writeOrder(ctx: *anyopaque, order: []const u16) bool {
    var bytes: [128]u8 = undefined;
    for (order, 0..) |num, i| std.mem.writeInt(u16, bytes[i * 2 ..][0..2], num, .little);
    services(ctx).setVariable(boot_order_name, global, nv_bs_rt, bytes[0 .. order.len * 2]) catch return false;
    return true;
}

fn writeTimeout(ctx: *anyopaque, seconds: u16) bool {
    const bytes = std.mem.toBytes(std.mem.nativeToLittle(u16, seconds));
    services(ctx).setVariable(timeout_name, global, nv_bs_rt, &bytes) catch return false;
    return true;
}

fn writeBootNext(ctx: *anyopaque, num: u16) bool {
    const bytes = std.mem.toBytes(std.mem.nativeToLittle(u16, num));
    services(ctx).setVariable(boot_next_name, global, nv_bs_rt, &bytes) catch return false;
    return true;
}

/// Reads the option again, changes its Active bit and writes it back.
fn writeActive(ctx: *anyopaque, num: u16, on: bool) bool {
    var name: load_option.Name = undefined;
    const var_name = load_option.varName("Boot", num, &name);
    const v = (services(ctx).getVariable(var_name, global, &option_buf) catch null) orelse return false;
    if (v[0].len < 4) return false;
    var attrs = std.mem.readInt(u32, v[0][0..4], .little);
    attrs = if (on) attrs | load_option.active else attrs & ~load_option.active;
    std.mem.writeInt(u32, v[0][0..4], attrs, .little);
    services(ctx).setVariable(var_name, global, nv_bs_rt, v[0]) catch return false;
    return true;
}
