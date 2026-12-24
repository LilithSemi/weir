const std = @import("std");
const Shell = @import("../shell.zig").Shell;

const dash_d = std.unicode.utf8ToUtf16LeStringLiteral("-d");

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len == 0) {
        for (0..sh.env.count) |i| {
            try sh.writeWide(sh.env.nameAt(i));
            try sh.out.writeAll("=");
            try sh.writeWide(sh.env.valueAt(i));
            try sh.out.writeAll("\n");
        }
        return;
    }
    if (std.mem.eql(u16, args[0], dash_d)) {
        if (args.len != 2) return error.InvalidParameter;
        if (!sh.env.unset(args[1])) return error.NotFound;
        return;
    }
    if (args.len < 2) return error.InvalidParameter;
    var value: [128]u16 = undefined;
    var len: usize = 0;
    for (args[1..], 0..) |arg, i| {
        const sep: usize = if (i == 0) 0 else 1;
        if (len + sep + arg.len > value.len) return error.InvalidParameter;
        if (sep == 1) value[len] = ' ';
        @memcpy(value[len + sep ..][0..arg.len], arg);
        len += sep + arg.len;
    }
    try sh.env.set(args[0], value[0..len]);
}
