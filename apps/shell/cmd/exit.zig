const Shell = @import("../shell.zig").Shell;

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len != 0) return error.InvalidParameter;
    sh.stop = true;
}
