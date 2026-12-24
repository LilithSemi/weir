//! The shell of the return test firmware. It makes an image returned call of
//! its own, which M-mode denies. Then it starts `argtest 7` from its own volume,
//! prints the status, and ends through Exit.

const std = @import("std");
const uefi = @import("uefi");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

const efi = std.os.uefi;
const argtest_path = std.unicode.utf8ToUtf16LeStringLiteral("\\EFI\\apps\\argtest.efi");
const argv = [_][*:0]const u16{
    std.unicode.utf8ToUtf16LeStringLiteral("argtest"),
    std.unicode.utf8ToUtf16LeStringLiteral("7"),
};

const ShellParameters = extern struct {
    argv: [*]const [*:0]const u16,
    argc: usize,
    stdin: ?efi.FileHandle,
    stdout: ?efi.FileHandle,
    stderr: ?efi.FileHandle,

    pub const guid align(8) = efi.protocol.ShellParameters.guid;
};

pub fn main() efi.Status {
    const out = uefi.init();
    // Only the ecall of the firmware may make the image returned call.
    const sbi_err = asm volatile ("ecall"
        : [err] "={x10}" (-> isize),
        : [status] "{x10}" (@as(usize, 9)),
          [fid] "{x16}" (@as(usize, 1)),
          [eid] "{x17}" (@as(usize, 0x0A575249)),
        : .{ .x11 = true, .memory = true });
    out.print("return test: direct image returned call gave {d}\n", .{sbi_err}) catch {};
    out.writeAll("return test: start argtest\n") catch {};
    const status = runArgtest() catch |err| {
        out.print("return test: argtest failed, {t}\n", .{err}) catch {};
        return .aborted;
    };
    out.print("return test: argtest gave {d}\n", .{@backingInt(status)}) catch {};
    const bs = efi.system_table.boot_services orelse return .aborted;
    bs.exit(efi.handle, .success, null) catch {};
    out.writeAll("return test: exit returned\n") catch {};
    return .aborted;
}

fn runArgtest() !efi.Status {
    const bs = efi.system_table.boot_services orelse return error.NoBootServices;
    const image = (try bs.handleProtocol(efi.protocol.LoadedImage, efi.handle)) orelse return error.NoLoadedImage;
    const volume = (try bs.handleProtocol(efi.protocol.DevicePath, image.device_handle orelse return error.NoDevice)) orelse
        return error.NoDevicePath;

    // The volume path without its end node, a file path node, and an end node.
    var path: [512]u8 align(2) = undefined;
    const src: [*]const u8 = @ptrCast(volume);
    var len: usize = 0;
    while (src[len] != 0x7f) {
        const node_len = std.mem.readInt(u16, src[len + 2 ..][0..2], .little);
        if (node_len < 4 or len + node_len > path.len / 2) return error.BadDevicePath;
        len += node_len;
    }
    @memcpy(path[0..len], src[0..len]);
    const file_len: u16 = 4 + (argtest_path.len + 1) * 2;
    path[len] = 0x04;
    path[len + 1] = 0x04;
    std.mem.writeInt(u16, path[len + 2 ..][0..2], file_len, .little);
    for (argtest_path, 0..) |unit, i| std.mem.writeInt(u16, path[len + 4 + 2 * i ..][0..2], unit, .little);
    std.mem.writeInt(u16, path[len + 4 + 2 * argtest_path.len ..][0..2], 0, .little);
    len += file_len;
    @memcpy(path[len..][0..4], &[_]u8{ 0x7f, 0xff, 0x04, 0x00 });

    const child = try bs.loadImage(false, efi.handle, .{ .device_path = @ptrCast(&path) });
    var params: ShellParameters = .{ .argv = &argv, .argc = argv.len, .stdin = null, .stdout = null, .stderr = null };
    _ = try bs.installProtocolInterface(child, &params);
    const exit_data = try bs.startImage(child);
    return exit_data.code;
}
