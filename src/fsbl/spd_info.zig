//! The spd_info block of the Harbor DDR3 controller. It gives the size that
//! the controller runs with and the identity of the module. The size comes
//! from the SPD of the module when the read is good, else from the preset of
//! the build.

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
    /// SPD byte 3 bits 3:0, or 0 when no module answers. Not checked by the CRC.
    module_type: u4,
    reserved: u24,
};

const Reg = enum(usize) {
    status = 0x00,
    geometry = 0x04,
    size_mb = 0x08,
    /// SPD byte 117 in bits 7:0, byte 118 in bits 15:8.
    mfg_id = 0x0c,
    serial = 0x10,
    part0 = 0x14,
    part1 = 0x18,
    part2 = 0x1c,
    part3 = 0x20,
    part4 = 0x24,
};

/// The module identity from the SPD, with the bytes in SPD order.
pub const Identity = struct {
    status: Status,
    /// 0 on an unsupported read, because the controller then takes the
    /// geometry from the build preset.
    ranks: u4,
    /// The module size in MiB. 0 on an unsupported read, the same as `ranks`.
    size_mb: u16,
    mfg: [2]u8,
    serial: [4]u8,
    part: [18]u8,

    /// The controller fills the identity words only on a read that ended ok
    /// or unsupported.
    pub fn valid(self: Identity) bool {
        return self.status.done and (self.status.spd == .ok or self.status.spd == .unsupported);
    }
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
                const s: Status = @bitCast(self.read(.status));
                if (s.done) return s;
            }
            return null;
        }

        /// The size in MiB that the controller runs with.
        pub fn sizeMb(self: Self) u16 {
            return @truncate(self.read(.size_mb));
        }

        pub fn identity(self: Self) Identity {
            const parts = [_]Reg{ .part0, .part1, .part2, .part3, .part4 };
            var part: [20]u8 = undefined;
            for (parts, 0..) |reg, i| {
                std.mem.writeInt(u32, part[i * 4 ..][0..4], self.read(reg), .little);
            }
            const status: Status = @bitCast(self.read(.status));
            var id: Identity = .{
                .status = status,
                .ranks = if (status.spd == .ok) @truncate(self.read(.geometry) >> 16) else 0,
                .size_mb = if (status.spd == .ok) @truncate(self.read(.size_mb)) else 0,
                .mfg = undefined,
                .serial = undefined,
                .part = part[0..18].*,
            };
            std.mem.writeInt(u16, &id.mfg, @truncate(self.read(.mfg_id)), .little);
            std.mem.writeInt(u32, &id.serial, self.read(.serial), .little);
            return id;
        }

        fn read(self: Self, reg: Reg) u32 {
            return self.bus.read32(self.base + @backingInt(reg));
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
    geometry: u32 = 0,
    mfg_id: u32 = 0,
    serial: u32 = 0,
    part: [5]u32 = @splat(0),

    pub fn read32(self: *Fake, addr: usize) u32 {
        return switch (@as(Reg, @fromBackingInt(addr))) {
            .status => self.status,
            .geometry => self.geometry,
            .size_mb => self.size_mb,
            .mfg_id => self.mfg_id,
            .serial => self.serial,
            .part0 => self.part[0],
            .part1 => self.part[1],
            .part2 => self.part[2],
            .part3 => self.part[3],
            .part4 => self.part[4],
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

fn micron() Fake {
    var fake: Fake = .{ .status = 0x08, .size_mb = 1024 };
    fake.geometry = 0x0831_0e0a;
    fake.mfg_id = 0x2c80;
    fake.serial = 0x7856_3412;
    const part = "MT8JTF12864AZ-1G4F1";
    var bytes: [20]u8 = @splat(' ');
    @memcpy(bytes[0..18], part[0..18]);
    for (&fake.part, 0..) |*w, i| w.* = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
    fake.part[4] &= 0xffff;
    return fake;
}

test "the identity holds the maker, serial, part and ranks of the module" {
    var fake = micron();
    const info: Info(*Fake) = .{ .bus = &fake, .base = 0, .polls = 10 };
    const id = info.identity();
    try std.testing.expect(id.valid());
    try std.testing.expectEqual(@as(u4, 1), id.ranks);
    try std.testing.expectEqual(@as(u16, 1024), id.size_mb);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x2c }, &id.mfg);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56, 0x78 }, &id.serial);
    try std.testing.expectEqualStrings("MT8JTF12864AZ-1G4F", &id.part);
}

test "the identity is valid only after a read that ended ok or unsupported" {
    var fake = micron();
    const info: Info(*Fake) = .{ .bus = &fake, .base = 0, .polls = 10 };
    fake.status = 0x0b;
    try std.testing.expect(info.identity().valid());
    fake.status = 0x09;
    try std.testing.expect(!info.identity().valid());
    fake.status = 0x00;
    try std.testing.expect(!info.identity().valid());
}

test "an unsupported read gives 0 ranks and size but keeps the identity" {
    var fake = micron();
    const info: Info(*Fake) = .{ .bus = &fake, .base = 0, .polls = 10 };
    fake.status = 0x0b;
    const id = info.identity();
    try std.testing.expect(id.valid());
    try std.testing.expectEqual(@as(u4, 0), id.ranks);
    try std.testing.expectEqual(@as(u16, 0), id.size_mb);
    try std.testing.expectEqualStrings("MT8JTF12864AZ-1G4F", &id.part);
}

test "the status gives the module type in bits 7:4" {
    var fake = micron();
    fake.status = 0x38;
    const info: Info(*Fake) = .{ .bus = &fake, .base = 0, .polls = 10 };
    const id = info.identity();
    try std.testing.expect(id.valid());
    try std.testing.expectEqual(@as(u4, 3), id.status.module_type);
}
