//! Test root for the apps volume. The module root is src/ so that
//! uefi/appvol.zig can import apps/format.zig.

test {
    _ = @import("uefi/appvol.zig");
}
