//! The list of the Weir Boot Manager and what a key does to it. It uses no
//! UEFI call.

const std = @import("std");

pub const max_items = 16;
const label_max = 64;

const scan_up: u16 = 0x01;
const scan_down: u16 = 0x02;
const scan_esc: u16 = 0x17;

pub const Kind = union(enum) {
    /// A Boot#### option.
    option: u16,
    /// The removable-media file of a file system, by its index in the list of the app.
    removable: usize,
    shell,
};

pub const Item = struct {
    kind: Kind,
    label: [label_max]u8 = undefined,
    label_len: usize = 0,

    pub fn text(i: *const Item) []const u8 {
        return i.label[0..i.label_len];
    }
};

pub const Action = union(enum) { none, redraw, boot: usize, leave };

pub const Menu = struct {
    items: [max_items]Item = undefined,
    count: usize = 0,
    selected: usize = 0,

    /// Adds an item with `label` cut to 64 bytes. Control bytes become `?`.
    /// False when the menu is full.
    pub fn add(m: *Menu, kind: Kind, label: []const u8) bool {
        if (m.count == max_items) return false;
        const len = @min(label.len, label_max);
        m.items[m.count] = .{ .kind = kind, .label_len = len };
        for (m.items[m.count].label[0..len], label[0..len]) |*d, c| d.* = if (c < 0x20 or c == 0x7f) '?' else c;
        m.count += 1;
        return true;
    }

    /// The up and down keys move the selection and wrap. Enter boots the
    /// selected item. ESC leaves.
    pub fn press(m: *Menu, scan: u16, char: u16) Action {
        if (scan == scan_esc) return .leave;
        if (m.count == 0) return .none;
        switch (scan) {
            scan_up => m.selected = if (m.selected == 0) m.count - 1 else m.selected - 1,
            scan_down => m.selected = (m.selected + 1) % m.count,
            else => return if (char == '\r') .{ .boot = m.selected } else .none,
        }
        return .redraw;
    }
};

const testing = std.testing;

fn three() Menu {
    var m: Menu = .{};
    _ = m.add(.{ .option = 1 }, "One");
    _ = m.add(.{ .option = 2 }, "Two");
    _ = m.add(.shell, "Weir Shell");
    return m;
}

test "the arrows move the selection and wrap" {
    var m = three();
    try testing.expectEqual(Action.redraw, m.press(scan_down, 0));
    try testing.expectEqual(Action.redraw, m.press(scan_down, 0));
    try testing.expectEqual(@as(usize, 2), m.selected);
    _ = m.press(scan_down, 0);
    try testing.expectEqual(@as(usize, 0), m.selected);
    _ = m.press(scan_up, 0);
    try testing.expectEqual(@as(usize, 2), m.selected);
}

test "enter boots the selected item and ESC leaves" {
    var m = three();
    _ = m.press(scan_down, 0);
    try testing.expectEqual(Action{ .boot = 1 }, m.press(0, '\r'));
    try testing.expectEqual(Action.leave, m.press(scan_esc, 0));
    try testing.expectEqual(Action.none, m.press(0, 'x'));
    try testing.expectEqual(Action.none, m.press(0x16, 0));
}

test "a full menu takes no more items and a long label is cut" {
    var m: Menu = .{};
    for (0..max_items) |_| try testing.expect(m.add(.shell, "x"));
    try testing.expect(!m.add(.shell, "x"));
    var one: Menu = .{};
    const long: [80]u8 = @splat('c');
    _ = one.add(.shell, &long);
    try testing.expectEqual(@as(usize, 64), one.items[0].text().len);
}

test "an empty menu only leaves" {
    var m: Menu = .{};
    try testing.expectEqual(Action.none, m.press(0, '\r'));
    try testing.expectEqual(Action.leave, m.press(scan_esc, 0));
}

test "control bytes in a label become question marks" {
    var m: Menu = .{};
    _ = m.add(.shell, "a\x1b[2Jb\nc\x7f");
    try testing.expectEqualStrings("a?[2Jb?c?", m.items[0].text());
}
