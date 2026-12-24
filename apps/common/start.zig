//! Starts an EFI image from an app: the device path of a file, LoadImage,
//! the load options, StartImage and UnloadImage. The Weir Shell and the Weir
//! Boot Manager use it.

const std = @import("std");
const efi = std.os.uefi;
pub const devpath = @import("devpath.zig");

const BootServices = efi.tables.BootServices;

/// The layout of `efi.protocol.ShellParameters`. The std type cannot hold
/// null file handles.
pub const ShellParameters = extern struct {
    argv: [*]const [*:0]const u16,
    argc: usize,
    stdin: ?efi.FileHandle,
    stdout: ?efi.FileHandle,
    stderr: ?efi.FileHandle,

    pub const guid align(8) = efi.protocol.ShellParameters.guid;
};

// One image starts at a time, so one path buffer is enough.
var path_buf: [1024]u8 align(8) = undefined;

/// The device path of `name` on the volume `volume`.
pub fn filePath(bs: *BootServices, volume: efi.Handle, name: []const u16) error{ NotFound, BufferTooSmall }!*const efi.protocol.DevicePath {
    const dp = (bs.handleProtocol(efi.protocol.DevicePath, volume) catch null) orelse return error.NotFound;
    const nodes = devpath.instance(@ptrCast(dp), path_buf.len) orelse return error.BufferTooSmall;
    _ = devpath.appendFile(nodes, name, &path_buf) orelse return error.BufferTooSmall;
    return @ptrCast(&path_buf);
}

pub const Options = struct {
    /// The load options as bytes. They must stay valid until `run` returns.
    load_options: []const u8 = &.{},
    params: ?*ShellParameters = null,
};

/// Loads the image at `dp`, starts it and unloads it. Gives its exit status.
pub fn run(bs: *BootServices, dp: *const efi.protocol.DevicePath, options: Options) !efi.Status {
    const child = try bs.loadImage(false, efi.handle, .{ .device_path = dp });
    defer _ = bs.unloadImage(child) catch .success;
    const li = (try bs.handleProtocol(efi.protocol.LoadedImage, child)) orelse return error.LoadError;
    if (options.load_options.len != 0) {
        li.load_options = @ptrCast(@constCast(options.load_options.ptr));
        li.load_options_size = @intCast(options.load_options.len);
    }
    if (options.params) |p| _ = try bs.installProtocolInterface(child, p);
    defer if (options.params) |p| bs.uninstallProtocolInterface(child, p) catch {};
    var data_size: usize = 0;
    var data: ?[*]u16 = null;
    const status = bs._startImage(child, &data_size, @ptrCast(&data));
    if (data_size != 0) if (data) |d| bs.freePool(@ptrCast(@alignCast(d))) catch {};
    return status;
}
