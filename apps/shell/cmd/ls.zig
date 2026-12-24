const std = @import("std");
const Shell = @import("../shell.zig").Shell;
const info = @import("../info.zig");

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len > 1) return error.InvalidParameter;
    const t = try sh.target(if (args.len == 1) args[0] else &.{'.'});
    const f = try sh.open(&t, .read);
    defer f.close() catch {};
    var buf: info.Buffer align(8) = undefined;
    const self = try f.getInfo(.file, &buf);
    if (!self.attribute.directory) {
        try print(sh, self);
        return;
    }
    while (true) {
        if (sh.ctrlC()) {
            try sh.out.writeAll("^C\n");
            return error.Aborted;
        }
        const n = try f.read(&buf);
        if (n == 0) break;
        try print(sh, @ptrCast(&buf));
    }
}

fn print(sh: *Shell, entry: *const std.os.uefi.protocol.File.Info.File) !void {
    if (entry.attribute.directory) {
        try sh.out.writeAll("       <DIR> ");
    } else {
        try sh.out.print("{d:>12} ", .{entry.file_size});
    }
    try sh.writeWide(std.mem.span(entry.getFileName()));
    try sh.out.writeAll("\n");
}
