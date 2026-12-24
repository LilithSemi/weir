const std = @import("std");
const uefi = @import("uefi");

pub const std_options = uefi.std_options;
pub const panic = uefi.panic;

pub fn main() std.os.uefi.Status {
    const out = uefi.init();
    out.writeAll("Weir Shell\n") catch return .aborted;
    return .success;
}
