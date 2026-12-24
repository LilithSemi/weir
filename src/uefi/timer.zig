//! The due logic of an EFI timer event. Times are in CLINT ticks.

pub const Timer = struct {
    armed: bool = false,
    periodic: bool = false,
    period: u64 = 0,
    deadline: u64 = 0,

    pub fn cancel(t: *Timer) void {
        t.armed = false;
        t.periodic = false;
    }

    /// A period of 0 fires on each poll, as the spec permits. It counts as one
    /// tick, so a poll that is late gives one due time for each tick.
    pub fn armPeriodic(t: *Timer, now: u64, period: u64) void {
        t.armed = true;
        t.periodic = true;
        t.period = @max(period, 1);
        t.deadline = now +| t.period;
    }

    pub fn armRelative(t: *Timer, now: u64, delay: u64) void {
        t.armed = true;
        t.periodic = false;
        t.deadline = now +| delay;
    }

    /// True once for each due time at or before `now`. A periodic timer moves
    /// to its next due time, a one-shot timer disarms.
    pub fn take(t: *Timer, now: u64) bool {
        if (!t.armed or now < t.deadline) return false;
        if (t.periodic) t.deadline +|= t.period else t.armed = false;
        return true;
    }

    /// Moves a periodic timer that is still due at `now` to one period after
    /// `now`, so a late poll or a slow notify does not give a backlog of due
    /// times.
    pub fn catchUp(t: *Timer, now: u64) void {
        if (t.armed and t.periodic and t.deadline <= now) t.deadline = now +| t.period;
    }
};

const std = @import("std");
const testing = std.testing;

test "a one-shot timer is due once at its deadline" {
    var t: Timer = .{};
    t.armRelative(100, 50);
    try testing.expect(!t.take(149));
    try testing.expect(t.take(150));
    try testing.expect(!t.take(1000));
    try testing.expect(!t.armed);
}

test "a periodic timer is due once for each period that passed" {
    var t: Timer = .{};
    t.armPeriodic(0, 10);
    try testing.expect(!t.take(9));
    try testing.expect(t.take(10));
    try testing.expect(!t.take(19));
    // A poll that is three periods late gives three due times, then none.
    var n: usize = 0;
    while (t.take(45)) n += 1;
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqual(@as(u64, 50), t.deadline);
}

test "a cancelled timer is never due" {
    var t: Timer = .{};
    t.armPeriodic(0, 10);
    t.cancel();
    try testing.expect(!t.take(100));
}

test "a periodic timer with period 0 counts one tick" {
    var t: Timer = .{};
    t.armPeriodic(5, 0);
    try testing.expectEqual(@as(u64, 1), t.period);
    try testing.expect(t.take(6));
    try testing.expect(!t.take(6));
}

test "a deadline near the top of the counter saturates" {
    var t: Timer = .{};
    t.armRelative(std.math.maxInt(u64) - 1, 10);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), t.deadline);
}

test "a periodic timer more than one period behind moves to one period after now" {
    var t: Timer = .{};
    t.armPeriodic(0, 10);
    try testing.expect(t.take(45));
    t.catchUp(45);
    try testing.expectEqual(@as(u64, 55), t.deadline);
    try testing.expect(!t.take(54));
    try testing.expect(t.take(55));
}

test "catchUp leaves a timer that is on time" {
    var t: Timer = .{};
    t.armPeriodic(0, 10);
    try testing.expect(t.take(12));
    t.catchUp(12);
    try testing.expectEqual(@as(u64, 20), t.deadline);
}
