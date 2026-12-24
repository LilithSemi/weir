const std = @import("std");
const uefi = @import("uefi");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

const efi = std.os.uefi;

/// The layout of `efi.protocol.ShellParameters`, with file handles that can
/// be null.
const ShellParameters = extern struct {
    argv: [*]const [*:0]const u16,
    argc: usize,
    stdin: ?efi.FileHandle,
    stdout: ?efi.FileHandle,
    stderr: ?efi.FileHandle,

    pub const guid align(8) = efi.protocol.ShellParameters.guid;
};

// Prints argc and each argv, and ends through Exit with the number in
// argv[1], or 0. `argtest locate` finds the volume of its own path with
// LocateDevicePath. It leaves two timer events open for the firmware to close
// at unload, so a test that runs it many times finds a leak.
pub fn main() efi.Status {
    const out = uefi.init();
    const bs = efi.system_table.boot_services orelse return .aborted;
    for (0..2) |_| _ = bs.createEvent(.{ .timer = true }, .{}) catch {
        out.writeAll("argtest: no free event\n") catch {};
        return .out_of_resources;
    };
    printBootCurrent(out);
    const params = (bs.handleProtocol(ShellParameters, efi.handle) catch null) orelse {
        printLoadOptions(out, bs);
        return .success;
    };
    out.print("argc={d}\n", .{params.argc}) catch {};
    for (params.argv[0..params.argc]) |arg| {
        out.print("{f}\n", .{std.unicode.fmtUtf16Le(std.mem.span(arg))}) catch {};
    }
    const code: efi.Status = if (params.argc > 1) mode(out, bs, std.mem.span(params.argv[1])) else .success;
    bs.exit(efi.handle, code, null) catch {};
    out.writeAll("argtest: exit returned\n") catch {};
    return .aborted;
}

fn number(arg: []const u16) usize {
    var buf: [24]u8 = undefined;
    if (arg.len > buf.len) return 0;
    for (arg, 0..) |c, i| buf[i] = std.math.cast(u8, c) orelse return 0;
    return std.fmt.parseInt(usize, buf[0..arg.len], 0) catch 0;
}

fn mode(out: *std.Io.Writer, bs: *efi.tables.BootServices, arg: []const u16) efi.Status {
    if (eqlAscii(arg, "locate")) return locate(out, bs);
    if (eqlAscii(arg, "uninstall")) return uninstall(out, bs);
    if (eqlAscii(arg, "ready")) return ready(out, bs);
    return @fromBackingInt(@intCast(number(arg)));
}

fn eqlAscii(arg: []const u16, comptime s: []const u8) bool {
    return std.mem.eql(u16, arg, std.unicode.utf8ToUtf16LeStringLiteral(s));
}

/// LocateDevicePath with the path of this image finds the volume of the image.
fn locate(out: *std.Io.Writer, bs: *efi.tables.BootServices) efi.Status {
    const li = (bs.handleProtocol(efi.protocol.LoadedImage, efi.handle) catch null) orelse return .aborted;
    const volume = li.device_handle orelse return .aborted;
    const volume_path = (bs.handleProtocol(efi.protocol.DevicePath, volume) catch null) orelse return .aborted;
    var path: [512]u8 align(8) = undefined;
    const head = pathNodes(@ptrCast(volume_path), path.len) orelse return .aborted;
    const tail = pathNodes(@ptrCast(li.file_path), path.len) orelse return .aborted;
    const tail_len = tail.len + 4;
    if (head.len + tail_len > path.len) return .aborted;
    @memcpy(path[0..head.len], head);
    @memcpy(path[head.len..][0..tail_len], tail.ptr[0..tail_len]);
    const found = (bs.locateDevicePath(@ptrCast(&path), efi.protocol.SimpleFileSystem) catch null) orelse {
        out.writeAll("argtest: locate found no handle\n") catch {};
        return .not_found;
    };
    const rest: [*]const u8 = @ptrCast(found[0]);
    out.print("argtest: locate {s} rest {x:0>2}/{x:0>2}\n", .{
        if (found[1] == volume) "same volume" else "another volume", rest[0], rest[1],
    }) catch {};
    return .success;
}

/// The nodes of a device path before its end node.
fn pathNodes(p: [*]const u8, max: usize) ?[]const u8 {
    var len: usize = 0;
    while (p[len] != 0x7f) {
        const node_len = std.mem.readInt(u16, p[len + 2 ..][0..2], .little);
        if (node_len < 4 or len + node_len > max) return null;
        len += node_len;
    }
    return p[0..len];
}

/// The load options of an image that the firmware boots name its boot option.
fn printLoadOptions(out: *std.Io.Writer, bs: *efi.tables.BootServices) void {
    const li = (bs.handleProtocol(efi.protocol.LoadedImage, efi.handle) catch null) orelse return;
    const options = li.load_options orelse {
        out.writeAll("argtest: no load options\n") catch {};
        return;
    };
    const units: [*]const u16 = @ptrCast(@alignCast(options));
    const text = std.mem.sliceTo(units[0 .. li.load_options_size / 2], 0);
    out.print("argtest: load options {f}\n", .{std.unicode.fmtUtf16Le(text)}) catch {};
}

fn printBootCurrent(out: *std.Io.Writer) void {
    const rt = efi.system_table.runtime_services;
    var buf: [2]u8 = undefined;
    const found = rt.getVariable(std.unicode.utf8ToUtf16LeStringLiteral("BootCurrent"), &efi.tables.global_variable, &buf) catch null;
    const value = found orelse {
        out.writeAll("argtest: BootCurrent none\n") catch {};
        return;
    };
    if (value[0].len != 2) {
        out.writeAll("argtest: BootCurrent none\n") catch {};
        return;
    }
    out.print("argtest: BootCurrent {x:0>4}\n", .{std.mem.readInt(u16, &buf, .little)}) catch {};
}

const TestProtocol = extern struct {
    value: u32,

    pub const guid align(8) = efi.Guid{
        .time_low = 0x57495254,
        .time_mid = 0x4152,
        .time_high_and_version = 0x4754,
        .clock_seq_high_and_reserved = 0x45,
        .clock_seq_low = 0x53,
        .node = .{ 0x54, 0x00, 0x00, 0x00, 0x00, 0x01 },
    };
};

/// A protocol that the app installs and uninstalls leaves no handle.
fn uninstall(out: *std.Io.Writer, bs: *efi.tables.BootServices) efi.Status {
    var proto: TestProtocol = .{ .value = 1 };
    const h = bs.installProtocolInterface(null, &proto) catch return .aborted;
    bs.uninstallProtocolInterface(h, &proto) catch |err| {
        out.print("argtest: uninstall failed, {t}\n", .{err}) catch {};
        return .aborted;
    };
    const left = bs.locateHandleBuffer(.{ .by_protocol = &TestProtocol.guid }) catch null;
    out.print("argtest: uninstall left {d} handles\n", .{if (left) |l| l.len else 0}) catch {};
    if (left) |l| bs.freePool(@ptrCast(@alignCast(l.ptr))) catch {};
    return .success;
}

const ready_to_boot = efi.Guid{
    .time_low = 0x7ce88fb3,
    .time_mid = 0x4bd7,
    .time_high_and_version = 0x4679,
    .clock_seq_high_and_reserved = 0x87,
    .clock_seq_low = 0xa8,
    .node = .{ 0xa8, 0xd8, 0xde, 0xe5, 0x0d, 0x2b },
};

var notified: usize = 0;

fn countNotify(_: efi.Event, _: *anyopaque) callconv(efi.cc) void {
    notified += 1;
}

/// A signal of one event of the ReadyToBoot group notifies each event of it.
fn ready(out: *std.Io.Writer, bs: *efi.tables.BootServices) efi.Status {
    var ctx: u8 = 0;
    var events: [2]efi.Event = undefined;
    for (&events) |*e| {
        if (bs._createEventEx(0x200, 8, &countNotify, &ctx, &ready_to_boot, e) != .success) return .aborted;
    }
    defer for (events) |e| bs.closeEvent(e) catch {};
    bs.signalEvent(events[0]) catch return .aborted;
    out.print("argtest: ready to boot notified {d}\n", .{notified}) catch {};
    return .success;
}
