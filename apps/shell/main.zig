const std = @import("std");
const uefi = @import("uefi");

const Line = @import("line.zig").Line;
const run = @import("run.zig");
const Shell = @import("shell.zig").Shell;

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

var shell: Shell = .{};
var line: Line = .{};

pub fn main() std.os.uefi.Status {
    const st = std.os.uefi.system_table;
    const con = st.con_out orelse return .aborted;
    shell.out = uefi.init();
    shell.echo = .{ .con = con };
    shell.con_in = st.con_in orelse return .aborted;
    shell.bs = st.boot_services orelse return .aborted;
    if (shell.bs.handleProtocol(std.os.uefi.protocol.LoadedImage, std.os.uefi.handle) catch null) |li| {
        shell.home = li.device_handle;
    }
    shell.buildMaps();
    shell.out.writeAll("Weir Shell\n") catch return .aborted;
    // A shell that a parent shell started does not run the startup scripts.
    const nested = (shell.bs.handleProtocol(run.ShellParameters, std.os.uefi.handle) catch null) != null;
    if (!nested) run.startupScripts(&shell);
    shell.loop(&line);
    shell.bs.exit(std.os.uefi.handle, shell.lasterror, null) catch {};
    return shell.lasterror;
}
