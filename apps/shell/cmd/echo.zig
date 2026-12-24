const Shell = @import("../shell.zig").Shell;

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    for (args, 0..) |arg, i| {
        if (i != 0) try sh.out.writeAll(" ");
        try sh.writeWide(arg);
    }
    try sh.out.writeAll("\n");
}
