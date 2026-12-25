//! The graphics test app of gpu.script. It draws two squares on the GOP
//! framebuffer, one with Blt and one with direct writes, then waits for a key.

const std = @import("std");
const uefi = @import("uefi");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

const efi = std.os.uefi;
const Gop = efi.protocol.GraphicsOutput;

const square = 64;

pub fn main() efi.Status {
    const out = uefi.init();
    const st = efi.system_table;
    const bs = st.boot_services orelse return .aborted;
    const gop = (bs.locateProtocol(Gop, null) catch null) orelse {
        out.writeAll("goptest: no gop\n") catch {};
        return .not_found;
    };
    const info = gop.mode.info;
    out.print("goptest: {d}x{d}\n", .{ info.horizontal_resolution, info.vertical_resolution }) catch {};

    var red: Gop.BltPixel = .{ .blue = 0, .green = 0, .red = 0xff };
    gop.blt(@ptrCast(&red), .blt_video_fill, 0, 0, 16, 16, square, square, 0) catch |err| {
        out.print("goptest: blt failed, {t}\n", .{err}) catch {};
        return .device_error;
    };
    out.writeAll("goptest: blt\n") catch {};

    const base: [*]volatile u32 = @ptrFromInt(gop.mode.frame_buffer_base);
    for (16..16 + square) |y| {
        for (96..96 + square) |x| base[y * info.pixels_per_scan_line + x] = 0x0000ff00;
    }
    bs.stall(200_000) catch {};
    out.writeAll("goptest: direct\n") catch {};

    const con_in = st.con_in orelse return .success;
    _ = bs.waitForEvent(&.{con_in.wait_for_key}) catch {};
    _ = con_in.readKeyStroke() catch {};
    return .success;
}
