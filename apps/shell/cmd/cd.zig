const Shell = @import("../shell.zig").Shell;
const info = @import("../info.zig");

pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len == 0) {
        try sh.writeWide(sh.cwdText(sh.cur));
        try sh.out.writeAll("\n");
        return;
    }
    if (args.len != 1) return error.InvalidParameter;
    const t = try sh.target(args[0]);
    const f = try sh.open(&t, .read);
    defer f.close() catch {};
    if (!try info.isDir(f)) return error.InvalidParameter;
    sh.setCwd(&t);
}
