const Shell = @import("../shell.zig").Shell;
const cmds = @import("../cmds.zig");

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len != 0) return error.InvalidParameter;
    for (&cmds.table) |*c| try sh.out.print("{s:<6} {s}\n", .{ c.name, c.help });
}
