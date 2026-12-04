//! The status words of a Harbor DDR3 controller that calibrates in hardware.
//! Word 0 bit 0 is cal_done and bit 1 is cal_failed. The other bits are only
//! for diagnosis, so the FSBL prints all words as raw hex and does not decode them.

const std = @import("std");

pub const Outcome = enum { done, failed, timeout };

const done_bit: u64 = 1 << 0;
const failed_bit: u64 = 1 << 1;

/// The most words that the FSBL prints.
pub const words_max = 16;

pub fn Status(comptime Bus: type) type {
    return struct {
        bus: Bus,
        base: usize,
        /// Size of the block in bytes, from `reg`.
        size: usize,

        const Self = @This();

        pub fn count(self: Self) usize {
            return @min(self.size / 8, words_max);
        }

        pub fn word(self: Self, index: usize) u64 {
            return self.bus.read64(self.base + index * 8);
        }

        /// Waits for the end of calibration. The bits come from the DDR clock
        /// with no synchroniser, so a result counts only when two reads in a
        /// row agree. `clock.now()` gives ticks, and the wait stops `ticks` after the start.
        pub fn wait(self: Self, clock: anytype, ticks: u64) Outcome {
            const start = clock.now();
            var last: u64 = 0;
            while (clock.now() -% start < ticks) {
                const bits = self.word(0) & (done_bit | failed_bit);
                if (bits != 0 and bits == last) return if (bits & failed_bit != 0) .failed else .done;
                last = bits;
            }
            return .timeout;
        }
    };
}

pub const Mmio = struct {
    pub fn read64(_: Mmio, addr: usize) u64 {
        return @as(*volatile u64, @ptrFromInt(addr)).*;
    }
};

const Fake = struct {
    /// The word 0 values of each read. The last one repeats.
    reads: []const u64,
    index: usize = 0,

    pub fn read64(self: *Fake, addr: usize) u64 {
        if (addr != 0) return addr;
        const v = self.reads[@min(self.index, self.reads.len - 1)];
        self.index += 1;
        return v;
    }
};

const FakeClock = struct {
    t: u64 = 0,

    pub fn now(self: *FakeClock) u64 {
        self.t += 1;
        return self.t;
    }
};

fn fakeStatus(fake: *Fake) Status(*Fake) {
    return .{ .bus = fake, .base = 0, .size = 0x18 };
}

test "a done bit that two reads agree on ends the wait" {
    var fake: Fake = .{ .reads = &.{ 0, 0x9171, 0x9171 } };
    var clock: FakeClock = .{};
    try std.testing.expectEqual(Outcome.done, fakeStatus(&fake).wait(&clock, 100));
    try std.testing.expectEqual(@as(usize, 3), fake.index);
}

test "a done bit seen once does not count" {
    var fake: Fake = .{ .reads = &.{ 1, 0, 2, 2 } };
    var clock: FakeClock = .{};
    try std.testing.expectEqual(Outcome.failed, fakeStatus(&fake).wait(&clock, 100));
}

test "no result before the deadline times out" {
    var fake: Fake = .{ .reads = &.{0} };
    var clock: FakeClock = .{};
    try std.testing.expectEqual(Outcome.timeout, fakeStatus(&fake).wait(&clock, 50));
}

test "the word count comes from the size" {
    var fake: Fake = .{ .reads = &.{0} };
    const s = fakeStatus(&fake);
    try std.testing.expectEqual(@as(usize, 3), s.count());
    try std.testing.expectEqual(@as(u64, 0x10), s.word(2));
    const big: Status(*Fake) = .{ .bus = &fake, .base = 0, .size = 0x1000 };
    try std.testing.expectEqual(@as(usize, words_max), big.count());
}
