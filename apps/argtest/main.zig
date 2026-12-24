const std = @import("std");
const uefi = @import("uefi");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

// Ends through Exit with status 7, so a test sees Exit come back to StartImage.
pub fn main() std.os.uefi.Status {
    const out = uefi.init();
    out.writeAll("argtest: exit 7\n") catch {};
    const bs = std.os.uefi.system_table.boot_services orelse return .aborted;
    bs.exit(std.os.uefi.handle, @enumFromInt(7), null) catch {};
    out.writeAll("argtest: exit returned\n") catch {};
    return .aborted;
}
