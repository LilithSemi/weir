const std = @import("std");
const efi = std.os.uefi;
const Guid = efi.Guid;
const Shell = @import("../shell.zig").Shell;

const Known = struct { name: []const u8, guid: Guid };

/// The protocols that Weir installs, and the ones that an app often adds.
const known = [_]Known{
    .{ .name = "LoadedImage", .guid = efi.protocol.LoadedImage.guid },
    .{ .name = "LoadedImageDevicePath", .guid = efi.protocol.LoadedImage.device_path_guid },
    .{ .name = "DevicePath", .guid = efi.protocol.DevicePath.guid },
    .{ .name = "SimpleFileSystem", .guid = efi.protocol.SimpleFileSystem.guid },
    .{ .name = "BlockIo", .guid = efi.protocol.BlockIo.guid },
    .{ .name = "GraphicsOutput", .guid = efi.protocol.GraphicsOutput.guid },
    .{ .name = "SimpleTextIn", .guid = efi.protocol.SimpleTextInput.guid },
    .{ .name = "SimpleTextInEx", .guid = efi.protocol.SimpleTextInputEx.guid },
    .{ .name = "SimpleTextOut", .guid = efi.protocol.SimpleTextOutput.guid },
    .{ .name = "ShellParameters", .guid = efi.protocol.ShellParameters.guid },
    .{ .name = "SimpleNetwork", .guid = efi.protocol.SimpleNetwork.guid },
    .{ .name = "LoadFile2", .guid = .{
        .time_low = 0x4006c0c1,
        .time_mid = 0xfcb3,
        .time_high_and_version = 0x403e,
        .clock_seq_high_and_reserved = 0x99,
        .clock_seq_low = 0x6d,
        .node = .{ 0x4a, 0x6c, 0x87, 0x24, 0xe0, 0x6d },
    } },
    .{ .name = "RiscvBoot", .guid = .{
        .time_low = 0xccd15fec,
        .time_mid = 0x6f73,
        .time_high_and_version = 0x4eec,
        .clock_seq_high_and_reserved = 0x83,
        .clock_seq_low = 0x95,
        .node = .{ 0x3e, 0x69, 0xe4, 0xb9, 0x40, 0xbf },
    } },
    .{ .name = "Tcg2", .guid = .{
        .time_low = 0x607f766c,
        .time_mid = 0x7455,
        .time_high_and_version = 0x42be,
        .clock_seq_high_and_reserved = 0x93,
        .clock_seq_low = 0x0b,
        .node = .{ 0xe4, 0xd7, 0x6d, 0xb2, 0x72, 0x0f },
    } },
};

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len != 0) return error.InvalidParameter;
    const handles = (try sh.bs.locateHandleBuffer(.all_handles)) orelse return;
    defer sh.bs.freePool(@ptrCast(@alignCast(handles.ptr))) catch {};
    for (handles, 1..) |h, n| {
        if (sh.ctrlC()) {
            try sh.out.writeAll("^C\n");
            return error.Aborted;
        }
        try sh.out.print("{d:>3}:", .{n});
        const guids = sh.bs.protocolsPerHandle(h) catch {
            try sh.out.writeAll(" ?\n");
            continue;
        };
        defer sh.bs.freePool(@ptrCast(@alignCast(guids.ptr))) catch {};
        for (guids) |g| {
            const name = for (&known) |*k| {
                if (k.guid.eql(g.*)) break k.name;
            } else null;
            if (name) |s| try sh.out.print(" {s}", .{s}) else try sh.out.print(" {f}", .{g.*});
        }
        try sh.out.writeAll("\n");
    }
}
