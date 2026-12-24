const std = @import("std");
const uefi = @import("uefi");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

const efi = std.os.uefi;

/// The layout of `efi.protocol.ShellParameters`, with file handles that can
/// be null.
const ShellParameters = extern struct {
    argv: [*]const [*:0]const u16,
    argc: usize,
    stdin: ?efi.FileHandle,
    stdout: ?efi.FileHandle,
    stderr: ?efi.FileHandle,

    pub const guid align(8) = efi.protocol.ShellParameters.guid;
};

// Prints argc and each argv, and ends through Exit with the number in
// argv[1], or 0. It leaves two timer events open for the firmware to close at
// unload, so a test that runs it many times finds a leak.
pub fn main() efi.Status {
    const out = uefi.init();
    const bs = efi.system_table.boot_services orelse return .aborted;
    for (0..2) |_| _ = bs.createEvent(.{ .timer = true }, .{}) catch {
        out.writeAll("argtest: no free event\n") catch {};
        return .out_of_resources;
    };
    const params = (bs.handleProtocol(ShellParameters, efi.handle) catch null) orelse {
        out.writeAll("argtest: no shell parameters\n") catch {};
        return .invalid_parameter;
    };
    out.print("argc={d}\n", .{params.argc}) catch {};
    for (params.argv[0..params.argc]) |arg| {
        out.print("{f}\n", .{std.unicode.fmtUtf16Le(std.mem.span(arg))}) catch {};
    }
    const code = if (params.argc > 1) number(std.mem.span(params.argv[1])) else 0;
    bs.exit(efi.handle, @fromBackingInt(@intCast(code)), null) catch {};
    out.writeAll("argtest: exit returned\n") catch {};
    return .aborted;
}

fn number(arg: []const u16) usize {
    var buf: [24]u8 = undefined;
    if (arg.len > buf.len) return 0;
    for (arg, 0..) |c, i| buf[i] = std.math.cast(u8, c) orelse return 0;
    return std.fmt.parseInt(usize, buf[0..arg.len], 0) catch 0;
}
