const std = @import("std");
const efi = std.os.uefi;
const Shell = @import("../shell.zig").Shell;

/// `reset [-s|-w|-c]`: shut down, warm reset, or cold reset. A cold reset is
/// the default.
pub fn run(sh: *Shell, args: []const []const u16) anyerror!void {
    if (args.len > 1) return error.InvalidParameter;
    const kind: efi.tables.ResetType = if (args.len == 0) .cold else if (flag(args[0], 's'))
        .shutdown
    else if (flag(args[0], 'w'))
        .warm
    else if (flag(args[0], 'c'))
        .cold
    else
        return error.InvalidParameter;
    try sh.out.print("reset: {t}\n", .{kind});
    efi.system_table.runtime_services.resetSystem(kind, .success, null);
}

fn flag(word: []const u16, c: u8) bool {
    return word.len == 2 and word[0] == '-' and word[1] == c;
}
