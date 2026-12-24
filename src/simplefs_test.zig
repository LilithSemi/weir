//! Test root for the Simple File System volumes. The module root is src/ so
//! that uefi/simplefs.zig can import the FAT driver.

test {
    _ = @import("uefi/simplefs.zig");
}
