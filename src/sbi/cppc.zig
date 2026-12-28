//! The SBI CPPC extension with fixed values. The perf values are in kHz and
//! the frequencies in MHz. A write to the desired perf has no effect, because
//! the clock does not change.

const std = @import("std");

pub const eid: usize = 0x43505043;

pub const Values = struct {
    /// The CPU clock in kHz. The highest, nominal, lowest nonlinear, lowest
    /// and desired perf all read this value.
    perf: u32,
    /// The timebase in kHz, the perf at which the reference counter counts.
    reference_perf: u32,
    /// The CPU clock in MHz.
    freq_mhz: u32,
};

/// The values for a clock and a timebase in Hz. Null for a clock under 1 MHz
/// or a timebase under 1 kHz, because Linux refuses a `_CPC` with a value of 0.
pub fn fromClock(clock_hz: u64, timebase_hz: u64) ?Values {
    if (clock_hz < 1_000_000 or timebase_hz < 1000) return null;
    return .{
        .perf = clamp(clock_hz / 1000),
        .reference_perf = clamp(timebase_hz / 1000),
        .freq_mhz = clamp(clock_hz / 1_000_000),
    };
}

fn clamp(v: u64) u32 {
    return @intCast(@min(v, std.math.maxInt(u32)));
}

pub const Error = enum { invalid_param, not_supported, denied };

pub const Result = struct {
    err: ?Error = null,
    val: u64 = 0,
};

const Reg = enum(u32) {
    highest_perf = 0x00,
    nominal_perf = 0x01,
    lowest_nonlinear_perf = 0x02,
    lowest_perf = 0x03,
    desired_perf = 0x05,
    reference_counter = 0x0b,
    delivered_counter = 0x0c,
    reference_perf = 0x12,
    lowest_freq = 0x13,
    nominal_freq = 0x14,
    _,
};

// The SBI spec defines the ids up to 0x14 and the transition latency. It
// reserves all other ids.
const last_defined: u32 = 0x14;
const transition_latency: u32 = 0x8000_0000;

/// Runs function `fid` on the register `reg_id`. `Counters` gives `time()`
/// and `cycle()` of the calling hart.
pub fn call(comptime Counters: type, v: Values, fid: usize, reg_id: usize) Result {
    if (fid > 3) return .{ .err = .not_supported };
    const id: u32 = @truncate(reg_id);
    if (id > last_defined and id != transition_latency) return .{ .err = .invalid_param };
    const reg: Reg = @fromBackingInt(@intCast(id));
    const implemented = std.enums.tagName(Reg, reg) != null;
    if (fid == 0) return .{ .val = if (!implemented) 0 else if (isCounter(reg)) 64 else 32 };
    if (!implemented) return .{ .err = .not_supported };
    return switch (fid) {
        1 => .{ .val = value(Counters, v, reg) },
        2 => .{},
        else => if (reg == .desired_perf) .{} else .{ .err = .denied },
    };
}

fn isCounter(reg: Reg) bool {
    return reg == .reference_counter or reg == .delivered_counter;
}

fn value(comptime Counters: type, v: Values, reg: Reg) u64 {
    return switch (reg) {
        .highest_perf, .nominal_perf, .lowest_nonlinear_perf, .lowest_perf, .desired_perf => v.perf,
        .reference_counter => Counters.time(),
        .delivered_counter => Counters.cycle(),
        .reference_perf => v.reference_perf,
        .lowest_freq, .nominal_freq => v.freq_mhz,
        _ => 0,
    };
}

const Fake = struct {
    pub fn time() u64 {
        return 1234;
    }
    pub fn cycle() u64 {
        return 5678;
    }
};

const kc705 = fromClock(100_000_000, 10_000_000).?;

fn read(reg: usize) Result {
    return call(Fake, kc705, 1, reg);
}

test "the values come from the clock and the timebase" {
    try std.testing.expectEqual(@as(u32, 100_000), kc705.perf);
    try std.testing.expectEqual(@as(u32, 10_000), kc705.reference_perf);
    try std.testing.expectEqual(@as(u32, 100), kc705.freq_mhz);
}

test "a clock under 1 MHz or a timebase under 1 kHz gives no values" {
    try std.testing.expectEqual(@as(?Values, null), fromClock(0, 10_000_000));
    try std.testing.expectEqual(@as(?Values, null), fromClock(999_999, 10_000_000));
    try std.testing.expectEqual(@as(?Values, null), fromClock(100_000_000, 999));
}

test "the fixed registers read the values" {
    for ([_]usize{ 0x00, 0x01, 0x02, 0x03, 0x05 }) |reg| {
        try std.testing.expectEqual(Result{ .val = 100_000 }, read(reg));
    }
    try std.testing.expectEqual(Result{ .val = 10_000 }, read(0x12));
    try std.testing.expectEqual(Result{ .val = 100 }, read(0x13));
    try std.testing.expectEqual(Result{ .val = 100 }, read(0x14));
}

test "the counters read the counters of the hart" {
    try std.testing.expectEqual(Result{ .val = 1234 }, read(0x0b));
    try std.testing.expectEqual(Result{ .val = 5678 }, read(0x0c));
}

test "probe gives the width of an implemented register and 0 for the others" {
    try std.testing.expectEqual(Result{ .val = 32 }, call(Fake, kc705, 0, 0x00));
    try std.testing.expectEqual(Result{ .val = 64 }, call(Fake, kc705, 0, 0x0b));
    try std.testing.expectEqual(Result{ .val = 64 }, call(Fake, kc705, 0, 0x0c));
    try std.testing.expectEqual(Result{ .val = 0 }, call(Fake, kc705, 0, 0x04));
    try std.testing.expectEqual(Result{ .val = 0 }, call(Fake, kc705, 0, 0x8000_0000));
}

test "a register that is not implemented gives not supported" {
    try std.testing.expectEqual(Result{ .err = .not_supported }, read(0x04));
    try std.testing.expectEqual(Result{ .err = .not_supported }, read(0x8000_0000));
    try std.testing.expectEqual(Result{ .err = .not_supported }, call(Fake, kc705, 2, 0x06));
    try std.testing.expectEqual(Result{ .err = .not_supported }, call(Fake, kc705, 3, 0x0e));
}

test "a reserved register gives invalid param" {
    for ([_]usize{ 0, 1, 2, 3 }) |fid| {
        try std.testing.expectEqual(Result{ .err = .invalid_param }, call(Fake, kc705, fid, 0x15));
        try std.testing.expectEqual(Result{ .err = .invalid_param }, call(Fake, kc705, fid, 0x8000_0001));
    }
}

test "a write to the desired perf has no effect" {
    try std.testing.expectEqual(Result{}, call(Fake, kc705, 3, 0x05));
    try std.testing.expectEqual(Result{ .val = 100_000 }, read(0x05));
}

test "a write to a read-only register is denied" {
    try std.testing.expectEqual(Result{ .err = .denied }, call(Fake, kc705, 3, 0x00));
    try std.testing.expectEqual(Result{ .err = .denied }, call(Fake, kc705, 3, 0x0c));
}

test "read_hi gives 0" {
    try std.testing.expectEqual(Result{}, call(Fake, kc705, 2, 0x0c));
}

test "an unknown function is not supported" {
    try std.testing.expectEqual(Result{ .err = .not_supported }, call(Fake, kc705, 4, 0x00));
}
