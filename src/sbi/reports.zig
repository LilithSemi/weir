//! The SBI side of the report gate. Only M-mode can use channel 0 of the
//! Albion mailbox, so all hashes for reports 0 and 1 come through here.

const std = @import("std");
const conduit = @import("conduit");
const asp_mailbox = conduit.driver.asp_mailbox;
const soc = @import("soc");
const console = @import("../console/console.zig");
const clint = @import("../arch/riscv/clint.zig");
const gate = @import("../measure/gate.zig");
const measure = @import("../measure/measure.zig");

pub const enabled = soc.albion != null;

const wait_us = 1_000_000;

const MailboxPort = struct {
    host: ?asp_mailbox.Host = null,
    buf: [asp_mailbox.buffer_len]u8 = undefined, // zippy:ignore unsafe_undefined

    fn limit() asp_mailbox.Limit {
        return .{ .time = .{ .now_us = clint.nowUs, .us = wait_us } };
    }

    fn bound(self: *MailboxPort) ?*asp_mailbox.Host {
        const albion = soc.albion orelse return null;
        if (self.host == null) self.host = asp_mailbox.Host.bind(conduit.Mmio.direct(albion.mailbox), 0);
        return if (self.host) |*h| h else null;
    }

    pub fn extend(self: *MailboxPort, register: u8, hash: *const [32]u8) asp_mailbox.ReportResult {
        const host = self.bound() orelse return .{ .failed = .closed };
        return host.extend(&self.buf, register, hash, limit());
    }

    pub fn lockReports(self: *MailboxPort) ?asp_mailbox.Failure {
        const host = self.bound() orelse return .closed;
        return host.lockReports(&self.buf, limit());
    }
};

var reports: gate.Gate(MailboxPort) = .{ .port = .{} };
// One hart at a time uses the gate and the mailbox buffer.
var busy: u8 = 0;

fn take() void {
    while (@cmpxchgWeak(u8, &busy, 0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}

fn release() void {
    @atomicStore(u8, &busy, 0, .release);
}

pub fn extend(report: usize, hash: *const [32]u8) gate.Answer {
    const register = std.math.cast(u8, report) orelse return .bad_report;
    take();
    const answer = reports.extend(register, hash);
    release();
    if (answer == .failed) console.err.writeAll("[measure] extend failed, reports not usable\n") catch {};
    return answer;
}

/// Locks reports 0 and 1 before a program runs with no boot services. A
/// second call does nothing.
pub fn lock() void {
    if (!enabled) return;
    take();
    const answer = reports.lock();
    release();
    switch (answer) {
        .ok => console.out.print("[measure] {d} events, locked\n", .{measure.eventCount()}) catch {},
        .failed => console.err.writeAll("[measure] lock failed, reports not usable\n") catch {},
        .refused, .bad_report => {},
    }
}
