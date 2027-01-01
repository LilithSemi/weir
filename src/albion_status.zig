//! The result of the Albion check of this firmware. Weir reads the port each
//! time and keeps no copy, because only the port is trusted.

const soc = @import("soc");
const albion = @import("albion");
const console = @import("console/console.zig");

fn read(offset: usize) u32 {
    const a = soc.albion.?;
    return @as(*const volatile u32, @ptrFromInt(a.boot + offset)).*;
}

/// Prints the result of the check. "not verified" is never shown as verified.
pub fn report() void {
    if (soc.albion == null) return;
    const result: albion.Result = @fromBackingInt(@intCast(read(albion.port.result)));
    const integrity = if (albion.integrityError(read(albion.port.security))) ", integrity error" else "";
    console.out.print("[weir] albion: {s} (0x{X:0>2}), status 0x{X:0>2}{s}\n", .{
        albion.resultText(result), @backingInt(result), read(albion.port.status), integrity,
    }) catch {};
}
