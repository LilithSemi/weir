//! The M-mode gate in front of reports 0 and 1 of the Albion enclave. After
//! the first failure it refuses all calls, so a wrong report cannot look good.

const std = @import("std");
const asp_mailbox = @import("conduit").driver.asp_mailbox;

pub const State = enum { open, failed, locked };

pub const Answer = enum { ok, refused, bad_report, failed };

/// `Port` has `extend(*Port, u8, *const [32]u8) asp_mailbox.ReportResult` and
/// `lockReports(*Port) ?asp_mailbox.Failure`.
pub fn Gate(comptime Port: type) type {
    return struct {
        const Self = @This();

        port: Port,
        state: State = .open,

        pub fn extend(self: *Self, report: u8, hash: *const [32]u8) Answer {
            if (report > 1) return .bad_report;
            if (self.state != .open) return .refused;
            switch (self.port.extend(report, hash)) {
                .ok => return .ok,
                .failed => {
                    // The report misses a hash, so no hash can go after it.
                    _ = self.port.lockReports(); // zippy:ignore discarded_error
                    self.state = .failed;
                    return .failed;
                },
            }
        }

        pub fn lock(self: *Self) Answer {
            if (self.state != .open) return .refused;
            if (self.port.lockReports() != null) {
                self.state = .failed;
                return .failed;
            }
            self.state = .locked;
            return .ok;
        }
    };
}

const testing = std.testing;
const Sha256 = std.crypto.hash.sha2.Sha256;
const log_format = @import("log.zig");
const map = @import("map.zig");

// Plays the enclave: new report = SHA-256(old report, hash).
const FakePort = struct {
    reports: [2][32]u8 = .{ @splat(0), @splat(0) },
    fail_extend: bool = false,
    fail_lock: bool = false,
    extends: u32 = 0,
    locks: u32 = 0,

    pub fn extend(self: *FakePort, register: u8, hash: *const [32]u8) asp_mailbox.ReportResult {
        self.extends += 1;
        if (self.fail_extend) return .{ .failed = .timeout };
        var h = Sha256.init(.{});
        h.update(&self.reports[register]);
        h.update(hash);
        h.final(&self.reports[register]);
        return .{ .ok = self.reports[register] };
    }

    pub fn lockReports(self: *FakePort) ?asp_mailbox.Failure {
        self.locks += 1;
        if (self.fail_lock) return .timeout;
        return null;
    }
};

const hash_a: [32]u8 = @splat(0xa5);

test "gate extends and then locks" {
    var g: Gate(FakePort) = .{ .port = .{} };
    try testing.expectEqual(Answer.ok, g.extend(0, &hash_a));
    try testing.expectEqual(Answer.ok, g.lock());
    try testing.expectEqual(@as(u32, 1), g.port.locks);
    try testing.expectEqual(Answer.refused, g.extend(1, &hash_a));
    try testing.expectEqual(Answer.refused, g.lock());
    try testing.expectEqual(@as(u32, 1), g.port.extends);
    try testing.expectEqual(@as(u32, 1), g.port.locks);
}

test "gate sends one lock after a failed extend and then refuses" {
    var g: Gate(FakePort) = .{ .port = .{ .fail_extend = true } };
    try testing.expectEqual(Answer.failed, g.extend(1, &hash_a));
    try testing.expectEqual(@as(u32, 1), g.port.locks);
    try testing.expectEqual(Answer.refused, g.extend(1, &hash_a));
    try testing.expectEqual(Answer.refused, g.lock());
    try testing.expectEqual(@as(u32, 1), g.port.extends);
    try testing.expectEqual(@as(u32, 1), g.port.locks);
}

test "gate refuses all after a failed lock" {
    var g: Gate(FakePort) = .{ .port = .{ .fail_lock = true } };
    try testing.expectEqual(Answer.failed, g.lock());
    try testing.expectEqual(Answer.refused, g.extend(0, &hash_a));
    try testing.expectEqual(Answer.refused, g.lock());
    try testing.expectEqual(@as(u32, 0), g.port.extends);
    try testing.expectEqual(@as(u32, 1), g.port.locks);
}

test "gate refuses reports 2 and 3" {
    var g: Gate(FakePort) = .{ .port = .{} };
    try testing.expectEqual(Answer.bad_report, g.extend(2, &hash_a));
    try testing.expectEqual(Answer.bad_report, g.extend(3, &hash_a));
    try testing.expectEqual(@as(u32, 0), g.port.extends);
    try testing.expectEqual(State.open, g.state);
}

test "replay of the log gives the values of the reports" {
    var g: Gate(FakePort) = .{ .port = .{} };
    var buf: [1024]u8 = undefined;
    var log = log_format.Log.init(&buf);
    for ([_]u32{ 0, 4, 1, 9, 7, 12 }, 0..) |pcr, i| {
        const digest: [32]u8 = @splat(@intCast(i + 1));
        const mr = map.mrIndex(pcr).?;
        log.append(mr, log_format.EV_POST_CODE, &digest, "event");
        try testing.expectEqual(Answer.ok, g.extend(map.report(mr).?, &digest));
    }
    try testing.expectEqualSlices(u8, &g.port.reports[1], &log_format.replay(log.bytes(), 1).?);
    try testing.expectEqualSlices(u8, &g.port.reports[0], &log_format.replay(log.bytes(), 2).?);
}
