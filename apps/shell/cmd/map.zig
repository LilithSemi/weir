const std = @import("std");
const Shell = @import("../shell.zig").Shell;

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len != 0) return error.InvalidParameter;
    for (sh.maps[0..sh.map_count]) |m| {
        if (m.is_block) {
            const media = m.bio.?.media;
            try sh.out.print("blk{d}  {d} blocks of {d} bytes\n", .{ m.index, media.last_block + 1, media.block_size });
        } else {
            try sh.out.print("fs{d}   ", .{m.index});
            try printLabel(sh, m.fs.?);
            try sh.out.writeAll("\n");
        }
    }
}

fn printLabel(sh: *Shell, fs: *std.os.uefi.protocol.SimpleFileSystem) !void {
    const root = fs.openVolume() catch return;
    defer root.close() catch {};
    var buf: [128]u8 align(8) = undefined;
    const label = root.getInfo(.volume_label, &buf) catch return;
    try sh.writeWide(std.mem.span(label.getVolumeLabel()));
}
