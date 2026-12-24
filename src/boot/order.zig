//! The order of the boot options: BootNext once, then each BootOrder option
//! that may boot. It reads no variable, so it runs on the host.

const std = @import("std");
const load_option = @import("load_option.zig");

pub const Skip = enum { missing, inactive, app };
pub const Skipped = struct { num: u16, why: Skip };
pub const Step = union(enum) { boot: u16, skip: Skipped };

pub const Walk = struct {
    boot_next: ?u16 = null,
    at: usize = 0,

    /// The next step. `options.attributes(num)` gives the attributes of
    /// Boot####, or null when the option does not exist or does not parse.
    /// BootNext boots with no check. A BootOrder option must be active and in
    /// the boot category. The other categories start only from a key,
    /// BootNext or firmware setup.
    pub fn next(w: *Walk, boot_order: []const u8, options: anytype) ?Step {
        if (w.boot_next) |num| {
            w.boot_next = null;
            return .{ .boot = num };
        }
        if (boot_order.len - @min(w.at, boot_order.len) < 2) return null;
        const num = std.mem.readInt(u16, boot_order[w.at..][0..2], .little);
        w.at += 2;
        const attributes = options.attributes(num) orelse return .{ .skip = .{ .num = num, .why = .missing } };
        if (attributes & load_option.active == 0) return .{ .skip = .{ .num = num, .why = .inactive } };
        if (attributes & load_option.category_mask != load_option.category_boot) return .{ .skip = .{ .num = num, .why = .app } };
        return .{ .boot = num };
    }
};

const testing = std.testing;

const Fake = struct {
    pub fn attributes(_: Fake, num: u16) ?u32 {
        return switch (num) {
            1, 2, 5 => load_option.active,
            3 => 0,
            4 => load_option.active | load_option.category_app,
            else => null,
        };
    }
};

fn expectBoot(step: ?Step, num: u16) !void {
    try testing.expectEqual(@as(u16, num), step.?.boot);
}

fn expectSkip(step: ?Step, num: u16, why: Skip) !void {
    try testing.expectEqual(Skipped{ .num = num, .why = why }, step.?.skip);
}

test "BootNext comes once, before BootOrder" {
    const order = [_]u8{ 1, 0, 2, 0 };
    var first: Walk = .{ .boot_next = 5 };
    try expectBoot(first.next(&order, Fake{}), 5);
    try expectBoot(first.next(&order, Fake{}), 1);
    try expectBoot(first.next(&order, Fake{}), 2);
    try testing.expectEqual(@as(?Step, null), first.next(&order, Fake{}));
    // The firmware deleted BootNext, so the next boot starts with BootOrder.
    var again: Walk = .{};
    try expectBoot(again.next(&order, Fake{}), 1);
}

test "an inactive option and an app option are skipped with the reason" {
    const order = [_]u8{ 3, 0, 4, 0, 2, 0 };
    var w: Walk = .{};
    try expectSkip(w.next(&order, Fake{}), 3, .inactive);
    try expectSkip(w.next(&order, Fake{}), 4, .app);
    try expectBoot(w.next(&order, Fake{}), 2);
    try testing.expectEqual(@as(?Step, null), w.next(&order, Fake{}));
}

test "a missing option is skipped and an odd last byte is ignored" {
    const order = [_]u8{ 7, 0, 1 };
    var w: Walk = .{};
    try expectSkip(w.next(&order, Fake{}), 7, .missing);
    try testing.expectEqual(@as(?Step, null), w.next(&order, Fake{}));
}

test "BootNext boots an inactive or app option" {
    var w: Walk = .{ .boot_next = 3 };
    try expectBoot(w.next(&.{}, Fake{}), 3);
    var app: Walk = .{ .boot_next = 4 };
    try expectBoot(app.next(&.{}, Fake{}), 4);
}

test "an empty or one byte BootOrder ends at once" {
    var empty: Walk = .{};
    try testing.expectEqual(@as(?Step, null), empty.next(&.{}, Fake{}));
    var one: Walk = .{};
    try testing.expectEqual(@as(?Step, null), one.next(&[_]u8{1}, Fake{}));
}

test "a long BootOrder with repeated entries ends after one step per entry" {
    var order: [2 * 4096]u8 = undefined;
    for (0..4096) |i| {
        order[2 * i] = if (i % 2 == 0) 1 else 3;
        order[2 * i + 1] = 0;
    }
    var w: Walk = .{};
    var steps: usize = 0;
    while (w.next(&order, Fake{})) |_| : (steps += 1) {
        try testing.expect(steps < 4096);
    }
    try testing.expectEqual(@as(usize, 4096), steps);
}

test "the largest Boot#### number 0xffff still reads" {
    const order = [_]u8{ 0xff, 0xff };
    var w: Walk = .{};
    try expectSkip(w.next(&order, Fake{}), 0xffff, .missing);
}
