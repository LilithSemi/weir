//! The map from a PCR to a register of the CC measurement protocol, and from
//! a register to a report of the Albion enclave. MR 0 is the hash of main Weir
//! that the enclave made, and nothing extends it.

pub fn mrIndex(pcr: u32) ?u32 {
    return switch (pcr) {
        0, 1, 7 => 1,
        2...6, 8...15 => 2,
        else => null,
    };
}

/// MR 1 holds the settings in report 1. MR 2 holds the code in report 0.
pub fn report(mr: u32) ?u8 {
    return switch (mr) {
        1 => 1,
        2 => 0,
        else => null,
    };
}

const testing = @import("std").testing;

test "map gives each pcr from 0 to 15 a register" {
    const want = [16]u32{ 1, 1, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 2, 2 };
    for (want, 0..) |mr, pcr| try testing.expectEqual(@as(?u32, mr), mrIndex(@intCast(pcr)));
    try testing.expectEqual(@as(?u32, null), mrIndex(16));
}

test "map gives no report for mr 0 and mr 3" {
    try testing.expectEqual(@as(?u8, null), report(0));
    try testing.expectEqual(@as(?u8, 1), report(1));
    try testing.expectEqual(@as(?u8, 0), report(2));
    try testing.expectEqual(@as(?u8, null), report(3));
}
