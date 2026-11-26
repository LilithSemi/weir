//! The spd_info block of the Harbor DDR3 controller. It gives the size that
//! the controller runs with. The size comes from the SPD of the module when
//! the read is good, else from the preset of the build.

const std = @import("std");

pub const SpdStatus = enum(u3) {
    ok,
    no_ack,
    bad_crc,
    unsupported,
    busy,
    _,

    pub fn name(self: SpdStatus) []const u8 {
        return std.enums.tagName(SpdStatus, self) orelse "unknown";
    }
};

pub const Status = packed struct(u32) {
    spd: SpdStatus,
    done: bool,
    reserved: u28,
};

const Reg = enum(usize) {
    status = 0x00,
    size_mb = 0x08,
};

/// Status reads before the FSBL stops the wait for the SPD read.
pub const poll_max: u32 = 1 << 24;

pub fn Info(comptime Bus: type) type {
    return struct {
        bus: Bus,
        base: usize,
        polls: u32 = poll_max,

        const Self = @This();

        /// Waits for the SPD read to end. Null when it does not end.
        pub fn waitDone(self: Self) ?Status {
            for (0..self.polls) |_| {
                const s: Status = @bitCast(self.bus.read32(self.base + @backingInt(Reg.status)));
                if (s.done) return s;
            }
            return null;
        }

        /// The size in MiB that the controller runs with.
        pub fn sizeMb(self: Self) u16 {
            return @truncate(self.bus.read32(self.base + @backingInt(Reg.size_mb)));
        }
    };
}

/// The RAM that the boot can use. It is never more than the tree gives,
/// because the tree size leaves out the training window at the top.
pub fn usableSize(tree_size: u64, size_mb: u16) u64 {
    if (size_mb == 0) return tree_size;
    return @min(tree_size, @as(u64, size_mb) << 20);
}

const Fake = struct {
    status: u32,
    size_mb: u32,

    pub fn read32(self: *Fake, addr: usize) u32 {
        return switch (@as(Reg, @fromBackingInt(addr))) {
            .status => self.status,
            .size_mb => self.size_mb,
        };
    }
};

test "a smaller module cuts the size" {
    try std.testing.expectEqual(@as(u64, 512 << 20), usableSize((1 << 30) - 4096, 512));
}

test "a module as large as the array keeps the tree size" {
    try std.testing.expectEqual(@as(u64, (1 << 30) - 4096), usableSize((1 << 30) - 4096, 1024));
    try std.testing.expectEqual(@as(u64, (1 << 30) - 4096), usableSize((1 << 30) - 4096, 4096));
}

test "a size of 0 keeps the tree size" {
    try std.testing.expectEqual(@as(u64, 256 << 20), usableSize(256 << 20, 0));
}

test "the wait gives the status of a done read" {
    var fake: Fake = .{ .status = 0x0b, .size_mb = 0x1_0200 };
    const info: Info(*Fake) = .{ .bus = &fake, .base = 0, .polls = 10 };
    const s = info.waitDone().?;
    try std.testing.expectEqual(SpdStatus.unsupported, s.spd);
    try std.testing.expectEqual(@as(u16, 0x200), info.sizeMb());
}

test "a read that does not end gives null" {
    var fake: Fake = .{ .status = 0x04, .size_mb = 0 };
    const info: Info(*Fake) = .{ .bus = &fake, .base = 0, .polls = 10 };
    try std.testing.expectEqual(@as(?Status, null), info.waitDone());
}
